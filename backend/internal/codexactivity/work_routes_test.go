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

// 同一窗口的两个 Work 会话换号后，只有对应对话刷新为空闲或对应执行线程完成时，才应分别停转。
func TestReassignedWorkRoutes(t *testing.T) {
	now := time.Now()
	w := workRoutes{routes: make(map[string]workRouteState)}
	event := func(seconds int, text string) {
		w.observe([]byte(now.Add(time.Duration(seconds)*time.Second).Format(time.RFC3339Nano)+" info "+text), now)
	}
	const registry = "[browser-session-registry] IAB_LIFECYCLE "
	const owner = "[electron-message-handler] IAB_LIFECYCLE received browser sidebar owner sync "
	const refresh = "[electron-message-handler] chatgpt_conversation_refetch_completed reason=explicit_update rendererWindowId=1 "
	const complete = "[electron-message-handler] [desktop-notifications] received turn-complete conversationId="
	for _, id := range []string{"a", "b"} {
		event(0, registry+"prepared local Work session route conversationId=local-chatgpt:"+id+" windowId=1")
		event(1, registry+"reassigned browser use route sourceConversationId=local-chatgpt:"+id+" sourceWindowId=1 targetConversationId=client-new-thread:"+id+" targetWindowId=1")
		event(2, owner+"conversationId=client-new-thread:"+id+" ownerRoutePath=/c/local-chatgpt%3A"+id+" windowId=1")
		event(3, owner+"conversationId=client-new-thread:"+id+" ownerRoutePath=/c/chat-"+id+" windowId=1")
		event(4, registry+"bound local Work Codex session route browserConversationId=client-new-thread:"+id+" conversationId=thread-"+id+" windowId=1")
	}
	event(5, refresh+"conversationId=chat-a currentNodeApplied=true statusAfter=active-tpp-turn")
	event(6, refresh+"conversationId=chat-a currentNodeApplied=false statusAfter=idle")
	event(7, refresh+"conversationId=other currentNodeApplied=true statusAfter=idle")
	event(2, refresh+"conversationId=chat-a currentNodeApplied=true statusAfter=idle")
	if !w.routes["local-chatgpt:a"].active || !w.routes["local-chatgpt:b"].active {
		t.Fatal("进行中、未应用、无关或过期的刷新不能结束 Work 会话")
	}
	event(8, refresh+"conversationId=chat-a currentNodeApplied=true statusAfter=idle")
	if w.routes["local-chatgpt:a"].active || !w.routes["local-chatgpt:b"].active {
		t.Fatal("对话 a 已恢复空闲，只有并行会话 b 应继续转")
	}
	event(9, complete+"thread-b")
	if w.routes["local-chatgpt:b"].active {
		t.Fatal("通过新标识绑定的执行线程完成后仍在转")
	}
}

// Work 跨窗口换号后旧窗口关闭不影响任务，原标识仍可撤销，再次准备时不能沿用上轮的完成信号。
func TestReassignedWorkCancellation(t *testing.T) {
	now := time.Now()
	w := workRoutes{routes: make(map[string]workRouteState)}
	event := func(text string) {
		w.observe([]byte(now.Format(time.RFC3339Nano)+" info [browser-session-registry] IAB_LIFECYCLE "+text), now)
	}
	const prepare = "prepared local Work session route conversationId=local-chatgpt:a windowId=1"
	event(prepare)
	event("reassigned browser use route sourceConversationId=local-chatgpt:a sourceWindowId=1 targetConversationId=client-new-thread:a targetWindowId=2")
	event("removed browser session window windowId=1")
	if !w.routes["local-chatgpt:a"].active {
		t.Fatal("旧窗口关闭误停了已迁移的会话")
	}
	event("canceled local Work session route conversationId=local-chatgpt:a windowId=1")
	if w.routes["local-chatgpt:a"].active {
		t.Fatal("原标识撤销未生效")
	}
	event(prepare)
	event("bound local Work Codex session route browserConversationId=client-new-thread:a conversationId=old windowId=2")
	w.observe([]byte(now.Format(time.RFC3339Nano)+" info [electron-message-handler] [desktop-notifications] received turn-complete conversationId=old"), now)
	if !w.routes["local-chatgpt:a"].active {
		t.Fatal("上一轮完成误停了新任务")
	}
}
