package codexactivity

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"syscall"
	"testing"
	"time"
)

const (
	firstID  = "aaaaaaaa-1111-2222-3333-aaaaaaaaaaaa"
	secondID = "bbbbbbbb-1111-2222-3333-bbbbbbbbbbbb"
)

func approvalFixture(t *testing.T, threads ...string) (func(string), map[string]*os.File) {
	t.Helper()
	home := t.TempDir()
	t.Setenv("CODEX_HOME", home)
	dir := filepath.Join(home, "thread-writer-locks")
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	sql := func(query string) {
		t.Helper()
		out, err := exec.Command("/usr/bin/sqlite3", "-init", "/dev/null", filepath.Join(home, "thread_history_1.sqlite"), query).CombinedOutput()
		if err != nil {
			t.Fatal(err, string(out))
		}
	}
	sql("CREATE TABLE thread_turns(thread_id,turn_id,status,rollout_ordinal); CREATE TABLE thread_items(thread_id,turn_id,item_type,started_at_ms,completed_at_ms)")
	files := make(map[string]*os.File)
	for _, id := range threads {
		f, err := os.Create(filepath.Join(dir, id+".lock"))
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { f.Close() })
		if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX); err != nil {
			t.Fatal(err)
		}
		files[id] = f
		sql(fmt.Sprintf("INSERT INTO thread_turns VALUES('%s','t','inProgress',1)", id))
	}
	return sql, files
}

// 已经结束的工具和更早启动的并行工具不应清掉本次授权，当前工具结束后即使整轮仍在执行也要撤下标志且不触发完成通知。
func TestApprovalFollowsToolProgress(t *testing.T) {
	sql, _ := approvalFixture(t, firstID)
	now := int64(100)
	m := testMonitorAt(&fakeScanner{}, &now)
	sql("INSERT INTO thread_items VALUES('" + firstID + "','t','commandExecution',98000,99000)")
	var changes []string
	m.SetOnChange(func() { changes = append(changes, m.Snapshot().ApprovalThreadID) })
	m.ObserveHook(Hook{"PermissionRequest", firstID, "t"})
	if !m.checkApprovals(t.Context()) || m.Snapshot().ApprovalThreadID != "" {
		t.Fatal("短请求不应闪烁")
	}
	now++
	m.checkApprovals(t.Context())
	sql("INSERT INTO thread_items VALUES('" + firstID + "','t','commandExecution',99000,100500)")
	m.checkApprovals(t.Context())
	if len(changes) != 1 || changes[0] != firstID {
		t.Fatal(changes)
	}
	sql("INSERT INTO thread_items VALUES('" + firstID + "','t','commandExecution',100001,101000)")
	if m.checkApprovals(t.Context()) || len(changes) != 2 || changes[1] != "" || m.Snapshot().CompletionEvent != nil {
		t.Fatal(m.Snapshot())
	}
}

// 两个会话都在等授权时先显示最早的一个，旧轮次的停止信号不能清掉它，中断后转到第二个，退出后不再显示。
func TestConcurrentApprovals(t *testing.T) {
	approvalFixture(t, firstID, secondID)
	now := int64(100)
	m := testMonitorAt(&fakeScanner{}, &now)
	m.ObserveHook(Hook{"PermissionRequest", secondID, "t"})
	now++
	m.ObserveHook(Hook{"PermissionRequest", firstID, "t"})
	now++
	m.checkApprovals(t.Context())
	m.ObserveHook(Hook{"Stop", secondID, "old"})
	if m.Snapshot().ApprovalThreadID != secondID {
		t.Fatal(m.Snapshot())
	}
	m.ObserveHook(Hook{"Interrupt", secondID, "t"})
	if m.Snapshot().ApprovalThreadID != firstID {
		t.Fatal(m.Snapshot())
	}
	m.SetIdle()
	if m.checkApprovals(t.Context()) || m.Snapshot().ApprovalThreadID != "" {
		t.Fatal(m.Snapshot())
	}
}

// 自动处理、任务被停止、同会话开始新轮、进程退出或漏掉结束回调时，都不能留下等待授权的标志。
func TestApprovalNeverOutlivesItsTurn(t *testing.T) {
	for _, event := range []string{"fast", "Stop", "UserPromptSubmit", "exit", "completed", "interrupted", "failed"} {
		t.Run(event, func(t *testing.T) {
			sql, locks := approvalFixture(t, firstID)
			now := int64(100)
			m := testMonitorAt(&fakeScanner{}, &now)
			m.ObserveHook(Hook{"PermissionRequest", firstID, "t"})
			now++
			if event != "fast" {
				m.checkApprovals(t.Context())
				if m.Snapshot().ApprovalThreadID != firstID {
					t.Fatal(m.Snapshot())
				}
			}
			switch event {
			case "fast":
				sql("INSERT INTO thread_items VALUES('" + firstID + "','t','fileChange',100001,100002)")
			case "Stop":
				m.ObserveHook(Hook{"Stop", firstID, "t"})
			case "UserPromptSubmit":
				m.ObserveHook(Hook{"UserPromptSubmit", firstID, "next"})
			case "exit":
				locks[firstID].Close()
			default:
				sql("UPDATE thread_turns SET status='" + event + "'")
			}
			if m.checkApprovals(t.Context()) || m.Snapshot().ApprovalThreadID != "" {
				t.Fatal(m.Snapshot())
			}
		})
	}
}

// 桌面端回答普通问题不影响授权，唯一授权的答复应立即清除标志，多会话并发时没有会话编号的答复不能误清。
func TestDesktopApprovalReply(t *testing.T) {
	approvalFixture(t, firstID, secondID)
	home := t.TempDir()
	pid := strconv.Itoa(os.Getpid())
	lock := filepath.Join(home, "Library", "Application Support", "Codex", "SingletonLock")
	if err := os.MkdirAll(filepath.Dir(lock), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("test-"+pid, lock); err != nil {
		t.Fatal(err)
	}
	now := time.Now().UTC()
	dir := filepath.Join(home, "Library", "Logs", "com.openai.codex", now.Format("2006/01/02"))
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	f, err := os.Create(filepath.Join(dir, "codex-desktop-test-"+pid+"-t0-1.log"))
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	m := NewMonitor(&Client{desktopWork: &workRoutes{home: home}})
	m.now = func() time.Time { return now }
	reply := func(method string) {
		now = now.Add(time.Second)
		fmt.Fprintf(f, "%s info [host-app-server-manager] Sending server response id=13 method=%s response={}\n", now.Format(time.RFC3339Nano), method)
		m.checkApprovals(t.Context())
	}
	m.ObserveHook(Hook{"PermissionRequest", firstID, "t"})
	reply("item/tool/requestUserInput")
	if m.Snapshot().ApprovalThreadID != firstID {
		t.Fatal(m.Snapshot())
	}
	reply("item/commandExecution/requestApproval")
	if m.Snapshot().ApprovalThreadID != "" {
		t.Fatal(m.Snapshot())
	}
	m.ObserveHook(Hook{"PermissionRequest", firstID, "t"})
	m.ObserveHook(Hook{"PermissionRequest", secondID, "t"})
	reply("item/fileChange/requestApproval")
	m.ObserveHook(Hook{"Stop", firstID, "t"})
	m.checkApprovals(t.Context())
	if m.Snapshot().ApprovalThreadID != secondID {
		t.Fatal(m.Snapshot())
	}
}
