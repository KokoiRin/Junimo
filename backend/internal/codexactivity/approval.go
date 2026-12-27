package codexactivity

import (
	"bytes"
	"context"
	"fmt"
	"maps"
	"os/exec"
	"path/filepath"
	"time"
)

// PermissionRequest 早于提示框，也可能被其他回调直接处理。先给短请求一秒钟自行结束。
const approvalInterval = time.Second

type approvalRequest struct {
	turn       string
	since      time.Time
	visible    bool
	concurrent bool
	stamp      workingDBStamp
}

// 复用工作圆环的增量读日志位置。答复日志缺少会话 ID，同时有多个请求时只用各自的持久化进度。
func (client *Client) latestApprovalReply(now time.Time) time.Time {
	w := client.desktopWork
	if w == nil || w.home == "" {
		return time.Time{}
	}
	w.working(now)
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.approvalReply
}

// 不依赖额度或会话列表 RPC，后者可能因超时阻塞数秒。没有请求时只等回调。
func (m *Monitor) watchApprovals(ctx context.Context) {
	var tick <-chan time.Time
	for {
		select {
		case <-ctx.Done():
			return
		case <-m.approvalWake:
			if tick != nil {
				continue
			}
		case <-tick:
			if !m.checkApprovals(ctx) {
				tick = nil
				continue
			}
		}
		tick = time.After(approvalInterval)
	}
}

func (m *Monitor) checkApprovals(ctx context.Context) bool {
	m.mu.RLock()
	requests := maps.Clone(m.approvals)
	m.mu.RUnlock()
	now := m.now()
	var reply time.Time
	if source, ok := m.scanner.(interface{ latestApprovalReply(time.Time) time.Time }); ok && len(requests) == 1 {
		reply = source.latestApprovalReply(now)
	}
	for thread, request := range requests {
		if now.Sub(request.since) < approvalInterval {
			continue
		}
		var stamp workingDBStamp
		var waiting bool
		if request.concurrent || reply.Before(request.since) {
			stamp, waiting = request.stillWaiting(ctx, thread)
		}
		m.mu.Lock()
		// 读库时可能收到中断、下一轮或同一轮的新授权，不能让旧结果覆盖它们。
		if m.approvals[thread] == request {
			if waiting {
				request.visible, request.stamp = true, stamp
				m.approvals[thread] = request
			} else {
				delete(m.approvals, thread)
			}
		}
		m.mu.Unlock()
	}
	m.mu.Lock()
	changed := m.publishApprovalLocked()
	notify := m.onChange
	pending := len(m.approvals) != 0
	m.mu.Unlock()
	if changed && notify != nil {
		notify()
	}
	return pending
}

// 只公开等待最久的会话。处理完一个后，下一个仍可直接打开。
func (m *Monitor) publishApprovalLocked() bool {
	var first string
	for thread, request := range m.approvals {
		if request.visible && (first == "" || request.since.Before(m.approvals[first].since) ||
			(request.since.Equal(m.approvals[first].since) && thread < first)) {
			first = thread
		}
	}
	if m.snapshot.ApprovalThreadID == first {
		return false
	}
	m.snapshot.ApprovalThreadID = first
	return true
}

// 单独启动的 app-server 看不到桌面进程的 waitingOnApproval。只检查有写锁的当前轮次，
// 命令被拒绝也会产生完成记录。数据库未变时不启动 sqlite3，不读取命令、参数或输出。
func (r approvalRequest) stillWaiting(ctx context.Context, thread string) (workingDBStamp, bool) {
	home := codexHome()
	if home == "" || !hasWriter(filepath.Join(home, "thread-writer-locks", thread+".lock")) {
		return workingDBStamp{}, false
	}
	db := filepath.Join(home, "thread_history_1.sqlite")
	stamp, ok := readWorkingDBStamp(db)
	if !ok || (r.visible && stamp == r.stamp) {
		return stamp, ok
	}
	// 两个 ID 经 Hook.Valid 限制为 UUID 或字母数字、横线与下划线。
	query := fmt.Sprintf(`SELECT EXISTS (
		SELECT 1 FROM thread_turns t WHERE t.thread_id='%s' AND t.turn_id='%s'
		AND t.status='inProgress' AND t.rollout_ordinal=(
			SELECT max(rollout_ordinal) FROM thread_turns WHERE thread_id=t.thread_id)
		AND NOT EXISTS (
			SELECT 1 FROM thread_items i WHERE i.thread_id=t.thread_id AND i.turn_id=t.turn_id
			AND i.item_type IN ('commandExecution','fileChange','mcpToolCall','agentMessage')
			AND i.completed_at_ms >= %[3]d
			AND (i.started_at_ms IS NULL OR i.started_at_ms >= %[3]d)
		)
	)`, thread, r.turn, r.since.UnixMilli())
	queryCtx, cancel := context.WithTimeout(ctx, 600*time.Millisecond)
	defer cancel()
	result, err := exec.CommandContext(queryCtx, "/usr/bin/sqlite3", "-init", "/dev/null", "-batch", "-readonly", "-cmd", ".timeout 250", db, query).Output()
	return stamp, err == nil && bytes.Equal(bytes.TrimSpace(result), []byte("1"))
}
