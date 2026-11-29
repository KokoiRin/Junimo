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
	home    string
	mu      sync.Mutex
	owner   string
	offsets map[string]int64
	routes  map[string]workRouteState
}

type workRouteState struct {
	observed time.Time
	active   bool
	windowID string
	threadID string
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
	const registry = " info [browser-session-registry] IAB_LIFECYCLE "
	const completed = " info [electron-message-handler] [desktop-notifications] received turn-complete "
	entry := strings.TrimSpace(string(line))
	ts, message, found := strings.Cut(entry, registry)
	isCompletion := false
	if !found {
		ts, message, isCompletion = strings.Cut(entry, completed)
		if !isCompletion {
			return
		}
	}
	stamp, err := time.Parse(time.RFC3339Nano, ts)
	if err != nil || stamp.Before(first) {
		return
	}
	if isCompletion || strings.HasPrefix(message, "removed browser session window ") {
		thread := logField(message, "conversationId")
		window := logField(message, "windowId")
		for id, route := range w.routes {
			if stamp.Before(route.observed) {
				continue
			}
			if (isCompletion && thread != "" && thread == route.threadID) ||
				(!isCompletion && window != "" && window == route.windowID) {
				w.routes[id] = workRouteState{observed: stamp}
			}
		}
		return
	}
	if strings.HasPrefix(message, "bound local Work Codex session route ") {
		id := logField(message, "browserConversationId")
		route := w.routes[id]
		if route.active && !stamp.Before(route.observed) {
			route.threadID = logField(message, "conversationId")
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

func logField(message, key string) string {
	for _, field := range strings.Fields(message) {
		if value, ok := strings.CutPrefix(field, key+"="); ok {
			return value
		}
	}
	return ""
}
