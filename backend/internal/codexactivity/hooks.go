package codexactivity

import (
	"regexp"
	"slices"
	"time"
)

// Hook 只携带路由及轮次身份。命令入口丢弃提示词、回复和 transcript_path。
type Hook struct {
	Event  string `json:"hook_event_name"`
	Thread string `json:"session_id"`
	Turn   string `json:"turn_id"`
}

var hookID = regexp.MustCompile(`^[a-zA-Z0-9_-]{1,128}$`)

func (h Hook) Valid() bool {
	if h.Event == "PermissionRequest" {
		return writerLockName.MatchString(h.Thread+".lock") && hookID.MatchString(h.Turn)
	}
	return (h.Event == "UserPromptSubmit" || h.Event == "Stop" || h.Event == "Interrupt") &&
		hookID.MatchString(h.Thread) && hookID.MatchString(h.Turn)
}

type hookTurn struct {
	thread string
	until  time.Time
}

// 开始信号填补本地状态尚未落盘的空档；结束信号只要求核实，不能直接发成功通知。
func (m *Monitor) ObserveHook(h Hook) {
	if !h.Valid() {
		return
	}
	m.mu.Lock()
	now := m.now()
	if h.Event == "PermissionRequest" {
		_, finished := m.seen[h.Turn]
		_, stopping := m.stops[h.Turn]
		if !finished && !stopping {
			request := approvalRequest{turn: h.Turn, since: now}
			for thread, pending := range m.approvals {
				if thread != h.Thread {
					pending.concurrent, request.concurrent = true, true
					m.approvals[thread] = pending
				}
			}
			m.approvals[h.Thread] = request
			select {
			case m.approvalWake <- struct{}{}:
			default:
			}
		}
		m.mu.Unlock()
		return
	}
	m.hooksSeen = true
	m.pruneHooks(now)
	previous := m.snapshot.IsWorking
	request, waiting := m.approvals[h.Thread]
	if waiting && ((h.Event == "UserPromptSubmit" && request.turn != h.Turn) ||
		(h.Event != "UserPromptSubmit" && request.turn == h.Turn)) {
		delete(m.approvals, h.Thread)
	}
	switch h.Event {
	case "UserPromptSubmit":
		_, finished := m.seen[h.Turn]
		_, stopping := m.stops[h.Turn]
		if !finished && !stopping {
			for id, turn := range m.starts {
				if turn.thread == h.Thread {
					delete(m.starts, id)
				}
			}
			m.starts[h.Turn] = hookTurn{h.Thread, now.Add(reconcileInterval)}
			// 新一轮可能先于历史更新到达，排队中的旧提醒此时就已失效。
			m.pending = slices.DeleteFunc(m.pending, m.superseded)
			m.snapshot.IsWorking = true
		}
	case "Stop":
		delete(m.starts, h.Turn)
		if _, done := m.seen[h.Turn]; !done {
			m.stops[h.Turn] = hookTurn{h.Thread, now.Add(4 * time.Second)}
		}
	case "Interrupt":
		delete(m.starts, h.Turn)
		delete(m.stops, h.Turn)
		m.recheckWorkingUntil = now.Add(time.Second)
		m.seen[h.Turn] = now.Unix()
		for i, event := range m.pending {
			if event.ID == h.Turn {
				m.pending = append(m.pending[:i], m.pending[i+1:]...)
				break
			}
		}
	}
	changed := m.publishApprovalLocked() || previous != m.snapshot.IsWorking
	notify := m.onChange
	m.mu.Unlock()
	if changed && notify != nil {
		notify()
	}
	if h.Event != "UserPromptSubmit" {
		select {
		case m.wake <- struct{}{}:
		default:
		}
	}
}

const reconcileInterval = 8 * time.Second // 在 15 秒通知有效期内仍能找回漏掉的完成信号。

func (m *Monitor) pruneHooks(now time.Time) {
	for id, turn := range m.starts {
		// 绿环保留期结束后，仍给下一轮扫描留出一次核对机会。长时间暂停则直接清理。
		if !now.Before(turn.until.Add(completionFreshnessWindow)) {
			delete(m.starts, id)
		}
	}
	for id, turn := range m.stops {
		if !now.Before(turn.until) {
			delete(m.stops, id)
		}
	}
}

func (m *Monitor) nextScan(fallback time.Duration) time.Duration {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.pruneHooks(m.now())
	switch {
	case len(m.stops) != 0 || len(m.pending) != 0 || m.now().Before(m.recheckWorkingUntil):
		return 350 * time.Millisecond
	case m.hooksSeen && m.snapshot.Status == StatusAvailable:
		return reconcileInterval
	default:
		return fallback
	}
}

func (m *Monitor) superseded(event CompletionEvent) bool {
	for id, turn := range m.starts {
		if turn.thread == event.ThreadID && id != event.ID {
			return true
		}
	}
	return false
}
