package codexactivity

import (
	"os"
	"path/filepath"
	"strconv"
	"testing"
	"time"
)

// 两个 Work 会话跨日志文件并行，半行和旧进程日志都不应点亮白环；重启监控后只要还有一个会话，白环就应继续转。
func TestDesktopWorkRoutes(t *testing.T) {
	home := t.TempDir()
	pid := strconv.Itoa(os.Getpid())
	lock := filepath.Join(home, "Library", "Application Support", "Codex", "SingletonLock")
	if err := os.MkdirAll(filepath.Dir(lock), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("test-host-"+pid, lock); err != nil {
		t.Fatal(err)
	}
	now := time.Now().UTC()
	dir := filepath.Join(home, "Library", "Logs", "com.openai.codex", now.Format("2006/01/02"))
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(dir, "codex-desktop-test-"+pid+"-t0-i1-010000-0.log")
	write := func(path, data string) {
		t.Helper()
		f, err := os.OpenFile(path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0600)
		if err != nil {
			t.Fatal(err)
		}
		defer f.Close()
		if _, err := f.WriteString(data); err != nil {
			t.Fatal(err)
		}
	}
	line := func(at time.Time, action, id string) string {
		return at.Format(time.RFC3339Nano) + " info [browser-session-registry] IAB_LIFECYCLE " + action + " local Work session route conversationId=local-chatgpt:" + id + " ownerWebContentsId=1"
	}
	w := &workRoutes{home: home}
	write(file, line(now.Add(-time.Hour), "prepared", "old")+"\n"+line(now, "prepared", "a"))
	if w.working(now) {
		t.Fatal("旧进程记录和未完成的日志行不能点亮白环")
	}
	write(file, "\n"+line(now, "prepared", "b")+"\n")
	if !w.working(now) {
		t.Fatal("Work 会话未点亮白环")
	}
	next := filepath.Join(dir, "codex-desktop-test-"+pid+"-t0-i1-010001-0.log")
	write(next, line(now, "canceled", "a")+"\n")
	if !w.working(now) {
		t.Fatal("另一会话仍在执行")
	}
	w = &workRoutes{home: home}
	if !w.working(now) {
		t.Fatal("启动监控时应恢复仍在执行的会话")
	}
	write(next, line(now, "canceled", "b")+"\n")
	if w.working(now) {
		t.Fatal("最后一个会话已结束")
	}
}

// 路由绑定到正式 Work 线程后只响应对应线程的完成通知，关闭另一个窗口只清除该窗口内尚未结束的路由。
func TestBoundWorkCompletionAndWindowClose(t *testing.T) {
	now := time.Now()
	w := workRoutes{routes: make(map[string]workRouteState)}
	event := func(text string) {
		w.observe([]byte(now.Format(time.RFC3339Nano)+" info "+text), now.Add(-time.Minute))
	}
	const registry = "[browser-session-registry] IAB_LIFECYCLE "
	const complete = "[electron-message-handler] [desktop-notifications] received turn-complete "
	event(registry + "prepared local Work session route conversationId=local-chatgpt:a windowId=1")
	event(registry + "bound local Work Codex session route browserConversationId=local-chatgpt:a conversationId=thread-a windowId=1")
	event(registry + "prepared local Work session route conversationId=local-chatgpt:b windowId=2")
	event(complete + "conversationId=other")
	event(registry + "removed browser session window windowId=2")
	if !w.routes["local-chatgpt:a"].active || w.routes["local-chatgpt:b"].active {
		t.Fatal("清除了错误的会话")
	}
	event(complete + "conversationId=thread-a")
	if w.routes["local-chatgpt:a"].active {
		t.Fatal("已经完成的绑定会话还在转")
	}
}
