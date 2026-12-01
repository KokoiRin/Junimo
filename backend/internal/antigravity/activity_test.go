package antigravity

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"junimo/backend/internal/processwatch"
)

// 桌面开启时，任一主会话运行或留有后台工作就点亮圆环，关闭桌面后遗留的运行记录和已终止的任务都保持静止。
func TestWorkingState(t *testing.T) {
	for _, tc := range []struct {
		rows       []task
		open, want bool
	}{
		{[]task{{Status: idle}, {Status: running}}, true, true},
		{[]task{{Status: idle, Background: 1}}, true, true},
		{[]task{{Status: running}}, false, false},
		{[]task{{Status: running, Killed: 1}}, true, false},
		{[]task{{Status: idle}}, true, false},
	} {
		got := workingState(tc.rows, &tc.open)
		if got == nil || *got != tc.want {
			t.Fatalf("rows=%+v open=%v got=%v", tc.rows, tc.open, got)
		}
	}
	if workingState([]task{{Status: "new-status"}}, nil) != nil {
		t.Fatal("unknown status must stay unknown")
	}
}

// 同一任务先发停止事件再写入空闲状态时只产生一个稳定完成标识，后续输入、启动前的历史和子任务都不能沿用它。
func TestStopAndSummary(t *testing.T) {
	dir := t.TempDir()
	source := Source{db: filepath.Join(dir, "conversation_summaries.db"), events: filepath.Join(dir, "events")}
	sql := func(statement string) {
		t.Helper()
		if out, err := exec.Command("/usr/bin/sqlite3", "-init", "/dev/null", source.db, statement).CombinedOutput(); err != nil {
			t.Fatalf("sqlite: %s %v", out, err)
		}
	}
	m := NewMonitor(source)
	record := func(id string) {
		t.Helper()
		if err := source.RecordStop(strings.NewReader(`{"terminationReason":"NO_TOOL_CALL","conversationId":"` + id + `","fullyIdle":true}`)); err != nil {
			t.Fatal(err)
		}
	}
	record("root")
	record("child")
	sql(`CREATE TABLE conversation_summaries(conversation_id,title,status,not_fully_idle,killed,last_user_input_time,last_user_input_step_index,nesting_depth,parent_conversation_id,last_modified_time);
    INSERT INTO conversation_summaries VALUES('root','Example','CASCADE_RUN_STATUS_IDLE',1,0,'2000-01-01 10:00:00+00:00',5,0,'','2000-01-01 10:00:01+00:00'),
    ('child','Child','CASCADE_RUN_STATUS_IDLE',0,0,'2000-01-01 10:00:00+00:00',3,1,'root','2000-01-01 10:00:01+00:00')`)
	read := func() []Event { m.refresh(context.Background(), time.Now()); return m.Snapshot().Events }
	if len(read()) != 0 {
		t.Fatal("background work still running")
	}
	sql("UPDATE conversation_summaries SET not_fully_idle=0")
	events := read()
	if len(events) != 1 || events[0].Title != "Example" {
		t.Fatalf("eligible events: %+v", events)
	}
	if events[0].NotifyUntil-events[0].StoppedAt != 30 {
		t.Fatalf("完成事件缺少从 Stop 开始的 30 秒有效期：%+v", events)
	}
	record("root")
	if again := read(); len(again) != 1 || again[0].ID != events[0].ID {
		t.Fatal("duplicate stop changed event identity")
	}
	m = NewMonitor(source)
	if len(read()) != 0 {
		t.Fatal("replayed a historical stop")
	}
	m.started = m.started.Add(-time.Minute)
	sql("UPDATE conversation_summaries SET last_user_input_time='2099-01-01 10:00:00+00:00'")
	if len(read()) != 0 {
		t.Fatal("old stop associated with a newer input")
	}
}

// 桌面应用运行时，摘要从工作切到空闲应产生两次观测，重复读取工作态时保留第一次的观测时间和输入、摘要时间。
func TestWorkingObservationChangesWithState(t *testing.T) {
	source := DesktopSource(t.TempDir())
	if err := os.MkdirAll(filepath.Dir(source.db), 0700); err != nil {
		t.Fatal(err)
	}
	sql := func(query string) {
		t.Helper()
		if out, err := exec.Command("/usr/bin/sqlite3", "-init", "/dev/null", source.db, query).CombinedOutput(); err != nil {
			t.Fatalf("sqlite: %s %v", out, err)
		}
	}
	sql(`CREATE TABLE conversation_summaries(conversation_id,title,status,not_fully_idle,killed,last_user_input_time,last_user_input_step_index,nesting_depth,parent_conversation_id,last_modified_time);
	INSERT INTO conversation_summaries VALUES('root','Task','CASCADE_RUN_STATUS_RUNNING',0,0,'2000-01-01 00:00:00+00:00',5,0,'','2000-01-01 00:00:02+00:00');`)
	monitor := NewMonitor(source)
	monitor.watcher = processwatch.NewFunc("Antigravity", func(context.Context, string) (int, *bool) { return 0, new(true) })
	monitor.refresh(t.Context(), time.Now())
	working := monitor.Snapshot()
	if working.IsWorking == nil || !*working.IsWorking || working.WorkingObservation == nil ||
		working.WorkingObservation.InputAtMillis != 946684800000 ||
		working.WorkingObservation.SummaryUpdatedAtMillis != 946684802000 {
		t.Fatalf("工作态未携带摘要的原始时间：%+v", working.WorkingObservation)
	}
	monitor.refresh(t.Context(), time.Now())
	if monitor.Snapshot().WorkingObservation != working.WorkingObservation {
		t.Fatal("工作态未变时不应生成新的观测")
	}
	sql("UPDATE conversation_summaries SET status='CASCADE_RUN_STATUS_IDLE'")
	monitor.refresh(t.Context(), time.Now())
	done := monitor.Snapshot()
	if done.IsWorking == nil || *done.IsWorking || done.WorkingObservation == nil || done.WorkingObservation == working.WorkingObservation {
		t.Fatal("工作结束应生成新的空闲观测")
	}
}

// 正常结束信号可以登记，而取消、错误、步数耗尽、后台未结束和来自其他客户端的信号都不能产生完成标记。
func TestStopReasons(t *testing.T) {
	for _, tc := range []struct {
		fields string
		want   bool
	}{
		{`"terminationReason":"model_stop","fullyIdle":true`, true},
		{`"terminationReason":"USER_CANCELED","fullyIdle":true`, false},
		{`"terminationReason":"ERROR","fullyIdle":true`, false},
		{`"terminationReason":"max_steps_exceeded","fullyIdle":true`, false},
		{`"terminationReason":"NO_TOOL_CALL","fullyIdle":true,"error":"failed"`, false},
		{`"terminationReason":"model_stop","fullyIdle":false`, false},
		{`"terminationReason":"model_stop","fullyIdle":true,"artifactDirectoryPath":"/tmp/other-client/brain/test"`, false},
	} {
		source := DesktopSource(t.TempDir())
		if err := source.RecordStop(strings.NewReader(`{"conversationId":"test",` + tc.fields + `}`)); err != nil {
			t.Fatal(err)
		}
		files, _ := os.ReadDir(source.events)
		if (len(files) > 0) != tc.want {
			t.Fatalf("%s: %v", tc.fields, files)
		}
	}
}

// 同一会话的新 Stop 先到、摘要仍指向上一轮时应保持安静；新轮次提交后才发一次，重复 Stop 仍复用同一个 ID。
func TestStopWaitsForMatchingInputStep(t *testing.T) {
	s := DesktopSource(t.TempDir())
	dir := filepath.Join(filepath.Dir(s.db), "brain", "root", ".system_generated", "logs")
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	transcript := "{\"type\":\"USER_INPUT\",\"step_index\":2}\n{\"type\":\"USER_INPUT\",\"step_index\":5}\n"
	if err := os.WriteFile(filepath.Join(dir, "transcript.jsonl"), []byte(transcript), 0600); err != nil {
		t.Fatal(err)
	}
	sql := func(query string) {
		t.Helper()
		if out, err := exec.Command("/usr/bin/sqlite3", "-init", "/dev/null", s.db, query).CombinedOutput(); err != nil {
			t.Fatalf("%v: %s", err, out)
		}
	}
	sql("CREATE TABLE conversation_summaries(conversation_id,title,status,not_fully_idle,killed,last_user_input_time,last_user_input_step_index,nesting_depth,parent_conversation_id,last_modified_time); INSERT INTO conversation_summaries VALUES('root','previous','CASCADE_RUN_STATUS_IDLE',0,0,'2000-01-01',2,0,'','2000-01-01')")
	m := NewMonitor(s)
	read := func() []Event { m.refresh(t.Context(), time.Now()); return m.Snapshot().Events }
	stop := func() {
		if err := s.RecordStop(strings.NewReader(`{"conversationId":"root","fullyIdle":true,"terminationReason":"model_stop"}`)); err != nil {
			t.Fatal(err)
		}
	}
	read()
	stop()
	if events := read(); len(events) != 0 {
		t.Fatalf("通知错配了上一轮：%+v", events)
	}
	sql("UPDATE conversation_summaries SET last_user_input_step_index=5,title='current'")
	events := read()
	if len(events) != 1 || events[0].Title != "current" {
		t.Fatalf("新一轮没有收到正确的提醒：%+v", events)
	}
	stop()
	if again := read(); len(again) != 1 || again[0] != events[0] {
		t.Fatal("重复信号改变了完成事件")
	}
	sql("UPDATE conversation_summaries SET last_user_input_step_index=7")
	if more := read(); len(more) != 0 {
		t.Fatal("一个 Stop 被用到了下一轮")
	}
}

// 当 Stop 已超过 30 秒时，即使重复写入同轮的标记也不能重新开始计时，同一会话的新一轮仍可正常提醒。
func TestRepeatedStopDoesNotExtendNotificationDeadline(t *testing.T) {
	source := DesktopSource(t.TempDir())
	monitor := NewMonitor(source)
	start := time.Now().Add(time.Second).Truncate(time.Second)
	monitor.started = start.Add(-time.Second)
	row := task{Conversation: "root", Title: "任务", Status: idle, InputStep: 5, InputMillis: start.Add(-time.Minute).UnixMilli()}
	marker := filepath.Join(source.events, conversationKey(row.Conversation))
	if err := os.MkdirAll(source.events, 0700); err != nil {
		t.Fatal(err)
	}
	record := func(when time.Time, payload string) {
		t.Helper()
		if err := os.WriteFile(marker, []byte(payload), 0600); err != nil {
			t.Fatal(err)
		}
		if err := os.Chtimes(marker, when, when); err != nil {
			t.Fatal(err)
		}
	}
	monitor.tasks = []task{row}
	monitor.idleTurns[row.Conversation] = idleObservation{id: row.eventID(), since: start}
	record(start, `{"inputStep":5}`)
	first := monitor.recentCompletions(start.Add(time.Second))
	if len(first) != 1 || first[0].StoppedAt != start.Unix() {
		t.Fatalf("首次 Stop 应生成事件：%+v", first)
	}

	later := start.Add(time.Minute)
	if stale := monitor.recentCompletions(later); len(stale) != 0 {
		t.Fatalf("过期 Stop 不应重播：%+v", stale)
	}
	record(later, `{"inputStep":5}`)
	if repeated := monitor.recentCompletions(later); len(repeated) != 0 {
		t.Fatalf("同轮重复 Stop 不应延长提醒有效期：%+v", repeated)
	}

	row.InputStep = 6
	row.InputMillis = later.UnixMilli()
	monitor.tasks = []task{row}
	monitor.idleTurns[row.Conversation] = idleObservation{id: row.eventID(), since: later}
	next := later.Add(time.Second)
	record(next, `{"inputStep":6}`)
	if events := monitor.recentCompletions(next); len(events) != 1 || events[0].ID == first[0].ID || events[0].StoppedAt != next.Unix() {
		t.Fatalf("同一会话的新轮次应创建新的提醒：%+v", events)
	}
}

// 未安装 Antigravity 时两秒后的刷新沿用进程探测冷却期，首次出现摘要文件时则立刻重新确认应用是否已启动。
func TestMissingDatabaseRespectsProcessProbeCooldown(t *testing.T) {
	source := DesktopSource(t.TempDir())
	m := NewMonitor(source)
	probes := 0
	m.watcher = processwatch.NewFunc("test", func(context.Context, string) (int, *bool) {
		probes++
		return 0, new(false)
	})
	start := time.Now()
	m.refresh(t.Context(), start)
	m.refresh(t.Context(), start.Add(2*time.Second))
	if probes != 1 || m.Snapshot().IsWorking != nil {
		t.Fatal("缺少数据库时应保留未知工作态并跳过重复探测")
	}
	if err := os.MkdirAll(filepath.Dir(source.db), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(source.db, nil, 0600); err != nil {
		t.Fatal(err)
	}
	m.refresh(t.Context(), start.Add(3*time.Second))
	if probes != 2 {
		t.Fatal("新摘要出现时应重新检查应用")
	}
}
