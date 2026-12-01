package codexactivity

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"

	"junimo/backend/internal/codexappserver"
)

// 两次扫描复用同一 app-server，并且未变化线程直接复用缓存而不重复读取完整历史。
func TestClientScansThreadsThroughOneLongLivedAppServer(t *testing.T) {
	directory := t.TempDir()
	marker := filepath.Join(directory, "calls.log")
	executable := filepath.Join(directory, "codex")
	script := `#!/bin/sh
printf 'start\n' >> "$JUNIMO_TEST_MARKER"
while IFS= read -r line; do
  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
  case "$line" in
    *'"method":"initialize"'*)
      printf '{"id":%s,"result":{"userAgent":"fake"}}\n' "$id"
      ;;
    *'"method":"thread/list"'*)
      printf 'list\n' >> "$JUNIMO_TEST_MARKER"
      printf '{"id":%s,"result":{"data":[{"id":"thread-1","name":"轻量 Junimo","preview":"fallback","updatedAt":20,"turns":[],"status":{"type":"notLoaded"}}]}}\n' "$id"
      ;;
    *'"method":"thread/turns/list"'*)
      printf 'read\n' >> "$JUNIMO_TEST_MARKER"
      printf '{"id":%s,"result":{"data":[{"id":"turn-1","status":"completed","completedAt":20,"items":[]}]}}\n' "$id"
      ;;
  esac
done
`
	if err := os.WriteFile(executable, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("JUNIMO_TEST_MARKER", marker)

	session := codexappserver.NewSession(executable)
	t.Cleanup(session.Close)
	client := NewClient(session)
	first, err := client.Scan(context.Background(), nil)
	if err != nil {
		t.Fatal(err)
	}
	second, err := client.Scan(context.Background(), nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(first) != 1 || len(first[0].Turns) != 1 || first[0].Turns[0].ID != "turn-1" {
		t.Fatalf("first scan = %#v", first)
	}
	if len(second) != 1 || second[0].Name != "轻量 Junimo" {
		t.Fatalf("second scan = %#v", second)
	}

	calls, err := os.ReadFile(marker)
	if err != nil {
		t.Fatal(err)
	}
	log := string(calls)
	if strings.Count(log, "start\n") != 1 || strings.Count(log, "list\n") != 2 || strings.Count(log, "read\n") != 1 {
		t.Fatalf("call log = %q, want one process, two lists, one read", log)
	}
	// 收到 Stop 时，即使列表的更新时间没有前进，也要重读目标轮次；列表外的另一会话仍可按 ID 确认。
	got, err := client.Scan(t.Context(), map[string]bool{"thread-1": true, "older": true})
	if err != nil || len(got) != 2 || got[1].ID != "older" {
		t.Fatalf("回调核对失败 %v %v", got, err)
	}
	calls, err = os.ReadFile(marker)
	if err != nil || strings.Count(string(calls), "read\n") != 3 {
		t.Fatal("同秒或列表外的 Stop 未能重读轮次")
	}

}

// app-server 返回错误响应时扫描应失败，以便 Monitor 隔离状态并在下一轮重连。
func TestClientReturnsAppServerErrors(t *testing.T) {
	directory := t.TempDir()
	executable := filepath.Join(directory, "codex")
	script := `#!/bin/sh
while IFS= read -r line; do
  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
  case "$line" in
    *'"method":"initialize"'*) printf '{"id":%s,"result":{}}\n' "$id" ;;
    *'"method":"thread/list"'*) printf '{"id":%s,"error":{"message":"thread store unavailable"}}\n' "$id" ;;
  esac
done
`
	if err := os.WriteFile(executable, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}

	session := codexappserver.NewSession(executable)
	t.Cleanup(session.Close)
	client := NewClient(session)
	if _, err := client.Scan(context.Background(), nil); err == nil || !strings.Contains(err.Error(), "thread store unavailable") {
		t.Fatalf("error = %v, want app-server message", err)
	}
}

// 当前桌面会话结束时即使列表时戳没变、独立 RPC 仍报中断且没有 Stop，绿环和横幅也应认同同一份落盘结果。
func TestWriterCompletionWithoutStopOrListTimestampChange(t *testing.T) {
	home := t.TempDir()
	t.Setenv("CODEX_HOME", home)
	id := "aaaaaaaa-1111-2222-3333-aaaaaaaaaaaa"
	dir := filepath.Join(home, "thread-writer-locks")
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	lock, err := os.Create(filepath.Join(dir, id+".lock"))
	if err != nil {
		t.Fatal(err)
	}
	defer lock.Close()
	if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX); err != nil {
		t.Fatal(err)
	}
	db := filepath.Join(home, "thread_history_1.sqlite")
	sql := func(q string) {
		t.Helper()
		if out, err := exec.Command("/usr/bin/sqlite3", db, q).CombinedOutput(); err != nil {
			t.Fatalf("%s: %v", out, err)
		}
	}
	sql("CREATE TABLE thread_turns(thread_id TEXT,turn_id TEXT,rollout_ordinal INTEGER,status TEXT,completed_at INTEGER); INSERT INTO thread_turns VALUES ('" + id + "','this-turn',1,'inProgress',NULL)")
	exe := filepath.Join(home, "codex")
	script := `#!/bin/sh
while IFS= read -r line; do
 id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
 case "$line" in
 *'"method":"initialize"'*) result='{}' ;;
 *'"method":"thread/list"'*) result='{"data":[{"id":"aaaaaaaa-1111-2222-3333-aaaaaaaaaaaa","updatedAt":10,"name":"当前对话"}]}' ;;
 *'"method":"thread/turns/list"'*) result='{"data":[{"id":"this-turn","status":"interrupted"}]}' ;;
 *) continue ;;
 esac
 printf '{"id":%s,"result":%s}\n' "$id" "$result"
done
`
	if err := os.WriteFile(exe, []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	session := codexappserver.NewSession(exe)
	defer session.Close()
	client := NewClient(session)
	client.desktopWork = nil
	now := int64(100)
	m := testMonitorAt(client, &now)
	m.Refresh(t.Context())
	if !m.Snapshot().IsWorking || m.Snapshot().CompletionEvent != nil {
		t.Fatal("运行时应只点亮绿环")
	}
	now++
	sql("UPDATE thread_turns SET status='completed',completed_at=101")
	m.Refresh(t.Context())
	s := m.Snapshot()
	if s.IsWorking || s.CompletionEvent == nil || s.CompletionEvent.ID != "this-turn" || s.CompletionEvent.Title != "当前对话" {
		t.Fatalf("完成后快照异常: %#v", s)
	}
}
