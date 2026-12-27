package codexactivity

import (
	"bufio"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

// Work 的本地执行会话不进入 Codex 的 thread_turns 表。桌面端为它准备和撤销
// 本机路由时会写一对日志；这只能用于显示活动，不能当作成功完成事件。
type workRoutes struct {
	home          string
	mu            sync.Mutex
	owner         string
	offsets       map[string]int64
	routes        map[string]workRouteState
	approvalReply time.Time
}

type workRouteState struct {
	observed  time.Time
	active    bool
	windowID  string
	browserID string // 浏览器重新分配的标识，原标识仍作为 routes 的键接收撤销。
	chatID    string // ChatGPT 对话，与实际执行任务的 Codex 线程不同。
	threadID  string
}

func (w *workRoutes) working(now time.Time) bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	lock := filepath.Join(w.home, "Library", "Application Support", "Codex", "SingletonLock")
	owner, err := os.Readlink(lock)
	index := strings.LastIndexByte(owner, '-')
	pid, parseErr := strconv.Atoi(owner[index+1:])
	if err != nil || index < 0 || parseErr != nil || pid <= 0 {
		w.owner = ""
		return false
	}
	if err := syscall.Kill(pid, 0); err != nil && !errors.Is(err, syscall.EPERM) {
		w.owner = ""
		return false
	}
	lockInfo, err := os.Lstat(lock)
	if err != nil {
		return false
	}
	if owner != w.owner {
		w.owner = owner
		w.approvalReply = time.Time{}
		w.offsets = make(map[string]int64)
		w.routes = make(map[string]workRouteState)
	}
	// 日期目录按 UTC 切换。跨午夜续读上一天，进程重启前的事件不能复活旧会话。
	today := now.UTC().Truncate(24 * time.Hour)
	yesterday := today.AddDate(0, 0, -1)
	first := yesterday
	if lockInfo.ModTime().After(first) {
		first = lockInfo.ModTime().Truncate(time.Millisecond)
	}
	for id, route := range w.routes {
		if route.observed.Before(first) {
			delete(w.routes, id)
		}
	}
	seen := make(map[string]bool)
	for _, day := range []time.Time{yesterday, today} {
		dir := filepath.Join(w.home, "Library", "Logs", "com.openai.codex", day.Format("2006/01/02"))
		paths, _ := filepath.Glob(filepath.Join(dir, "codex-desktop-*-"+strconv.Itoa(pid)+"-t0-*.log"))
		for _, path := range paths {
			seen[path] = true
			w.readLog(path, first)
		}
	}
	for path := range w.offsets {
		if !seen[path] {
			delete(w.offsets, path)
		}
	}
	for _, route := range w.routes {
		if route.active {
			return true
		}
	}
	return false
}

func (w *workRoutes) readLog(path string, first time.Time) {
	info, err := os.Stat(path)
	if err != nil || info.ModTime().Before(first) {
		return
	}
	offset := w.offsets[path]
	if offset == info.Size() {
		return
	}
	if offset > info.Size() {
		offset = 0
	}
	f, err := os.Open(path)
	if err != nil {
		return
	}
	defer f.Close()
	// 只消费本次 stat 已看见的完整行。长日志行逐段跳过，避免任意日志占用大量内存。
	reader := bufio.NewReaderSize(io.NewSectionReader(f, offset, info.Size()-offset), 4096)
	longLine := false
	for {
		line, err := reader.ReadSlice('\n')
		offset += int64(len(line))
		if err == bufio.ErrBufferFull {
			longLine = true
			continue
		}
		if err != nil {
			break
		}
		w.offsets[path] = offset
		if !longLine {
			w.observe(line, first)
		}
		longLine = false
	}
}

func (w *workRoutes) observe(line []byte, first time.Time) {
	const answer = "[host-app-server-manager] Sending server response "
	const registry = "[browser-session-registry] IAB_LIFECYCLE "
	const handler = "[electron-message-handler] "
	const completed = handler + "[desktop-notifications] received turn-complete "
	const owner = handler + "IAB_LIFECYCLE received browser sidebar owner sync "
	const refresh = handler + "chatgpt_conversation_refetch_completed "
	ts, message, found := strings.Cut(strings.TrimSpace(string(line)), " info ")
	if !found || (!strings.HasPrefix(message, registry) && !strings.HasPrefix(message, handler) && !strings.HasPrefix(message, answer)) {
		return
	}
	stamp, err := time.Parse(time.RFC3339Nano, ts)
	if err != nil || stamp.Before(first) {
		return
	}
	switch {
	case strings.HasPrefix(message, answer):
		// 只解析答复前的元数据，不解析或保留授权选择和工具输入。
		fields, _, ok := strings.Cut(message, " response=")
		if ok && stamp.After(w.approvalReply) && logField(fields, "id") != "" {
			switch logField(fields, "method") {
			case "item/commandExecution/requestApproval", "item/fileChange/requestApproval", "item/permissions/requestApproval":
				w.approvalReply = stamp
			}
		}
		return
	case strings.HasPrefix(message, completed):
		thread := logField(message, "conversationId")
		w.finish(stamp, func(r workRouteState) bool { return thread != "" && thread == r.threadID })
		return
	case strings.HasPrefix(message, refresh):
		// 没有 turn-complete 时，只采信已应用到当前对话的空闲状态。
		chat := logField(message, "conversationId")
		if chat != "" && logField(message, "currentNodeApplied") == "true" && logField(message, "statusAfter") == "idle" {
			w.finish(stamp, func(r workRouteState) bool { return chat == r.chatID })
		}
		return
	case strings.HasPrefix(message, owner):
		chat, ok := strings.CutPrefix(logField(message, "ownerRoutePath"), "/c/")
		if !ok || chat == "" || strings.ContainsAny(chat, "%:/?#") {
			return
		}
		id, route, ok := w.browserRoute(logField(message, "conversationId"), logField(message, "windowId"), stamp)
		if ok && route.chatID == "" {
			route.chatID = chat
			route.observed = stamp
			w.routes[id] = route
		}
		return
	}

	message, found = strings.CutPrefix(message, registry)
	if !found {
		return
	}
	switch {
	case strings.HasPrefix(message, "removed browser session window "):
		window := logField(message, "windowId")
		w.finish(stamp, func(r workRouteState) bool { return window != "" && window == r.windowID })
		return
	case strings.HasPrefix(message, "reassigned browser use route "):
		id, route, ok := w.browserRoute(logField(message, "sourceConversationId"), logField(message, "sourceWindowId"), stamp)
		target := logField(message, "targetConversationId")
		window := logField(message, "targetWindowId")
		if ok && target != "" && window != "" {
			route.browserID, route.windowID, route.observed = target, window, stamp
			w.routes[id] = route
		}
		return
	case strings.HasPrefix(message, "bound local Work Codex session route "):
		id, route, ok := w.browserRoute(logField(message, "browserConversationId"), logField(message, "windowId"), stamp)
		if thread := logField(message, "conversationId"); ok && thread != "" {
			route.threadID = thread
			route.observed = stamp
			w.routes[id] = route
		}
		return
	}
	action, _, found := strings.Cut(message, " local Work session route ")
	if !found || (action != "prepared" && action != "canceled") {
		return
	}
	id := logField(message, "conversationId")
	if !strings.HasPrefix(id, "local-chatgpt:") || id == "local-chatgpt:" {
		return
	}
	// 分卷可能按文件名乱序出现，旧记录不能覆盖已经读到的后续动作。
	if !stamp.Before(w.routes[id].observed) {
		w.routes[id] = workRouteState{observed: stamp, active: action == "prepared", windowID: logField(message, "windowId")}
	}
}

func (w *workRoutes) browserRoute(browser, window string, stamp time.Time) (string, workRouteState, bool) {
	for id, route := range w.routes {
		if !route.active || stamp.Before(route.observed) || (window != "" && route.windowID != "" && window != route.windowID) {
			continue
		}
		if browser != "" && (browser == id || browser == route.browserID) {
			return id, route, true
		}
	}
	return "", workRouteState{}, false
}

func (w *workRoutes) finish(stamp time.Time, matches func(workRouteState) bool) {
	for id, route := range w.routes {
		if route.active && !stamp.Before(route.observed) && matches(route) {
			w.routes[id] = workRouteState{observed: stamp}
		}
	}
}

func logField(message, key string) string {
	for _, field := range strings.Fields(message) {
		if value, ok := strings.CutPrefix(field, key+"="); ok {
			return value
		}
	}
	return ""
}
