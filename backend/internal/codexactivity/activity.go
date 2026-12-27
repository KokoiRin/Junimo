// Package codexactivity 把 Codex 会话历史转换为 Junimo 可消费的任务完成事实。
package codexactivity

import (
	"context"
	"errors"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"
)

// Status 表示 Codex 活动事实源当前是否可读取。
type Status string

const (
	StatusLoading     Status = "loading"
	StatusAvailable   Status = "available"
	StatusUnavailable Status = "unavailable"
)

// TurnStatus 是 app-server 持久化 turn 的终态或运行态。
type TurnStatus string

const (
	TurnStatusInProgress  TurnStatus = "inProgress"
	TurnStatusCompleted   TurnStatus = "completed"
	TurnStatusFailed      TurnStatus = "failed"
	TurnStatusInterrupted TurnStatus = "interrupted"
)

const completionFreshnessWindow = 15 * time.Second

// Turn 是完成检测所需的最小 Codex turn 投影。
type Turn struct {
	ID          string
	Status      TurnStatus
	CompletedAt int64
}

// Thread 是完成检测所需的最小 Codex thread 投影。
type Thread struct {
	ID        string
	Name      string
	Preview   string
	UpdatedAt int64
	Turns     []Turn // thread/turns/list 按轮次从新到旧返回。
}

// CompletionEvent 表示一个可稳定去重的 Codex 任务完成事实。
type CompletionEvent struct {
	ID          string `json:"id"`
	ThreadID    string `json:"threadId"`
	Title       string `json:"title"`
	CompletedAt int64  `json:"completedAt"`
	NotifyUntil int64  `json:"notifyUntil,omitempty"`
}

// Snapshot 是后端组合状态公开的 Codex 活动快照。
type Snapshot struct {
	IsWorking        bool             `json:"isWorking"`
	ApprovalThreadID string           `json:"approvalThreadId,omitempty"`
	Status           Status           `json:"status"`
	CompletionEvent  *CompletionEvent `json:"completionEvent,omitempty"`
	Message          string           `json:"message,omitempty"`
}

type scanner interface {
	Scan(context.Context, map[string]bool) ([]Thread, error)
	IsWorking(context.Context) bool
}

// Monitor 负责启动基线、完成去重与适配器错误隔离。
type Monitor struct {
	mu                  sync.RWMutex
	scanner             scanner
	now                 func() time.Time
	initialized         bool
	completionBaseline  int64
	seen                map[string]int64
	pending             []CompletionEvent
	snapshot            Snapshot
	onChange            func()
	starts, stops       map[string]hookTurn
	hooksSeen           bool
	recheckWorkingUntil time.Time
	wake                chan struct{}
	approvals           map[string]approvalRequest
	approvalWake        chan struct{}
}

// NewMonitor 创建尚未完成首次基线扫描的活动监控器。
func NewMonitor(source scanner) *Monitor {
	return &Monitor{
		scanner:      source,
		starts:       make(map[string]hookTurn),
		stops:        make(map[string]hookTurn),
		wake:         make(chan struct{}, 1),
		approvals:    make(map[string]approvalRequest),
		approvalWake: make(chan struct{}, 1),
		now:          time.Now,
		seen:         make(map[string]int64),
		snapshot:     Snapshot{Status: StatusLoading},
	}
}

// SetOnChange 注册活动快照变化时的回调。
func (monitor *Monitor) SetOnChange(fn func()) {
	monitor.mu.Lock()
	monitor.onChange = fn
	monitor.mu.Unlock()
}

// SetIdle 在目标应用退出并暂停轮询时清除残留的运行态标记。
func (monitor *Monitor) SetIdle() {
	monitor.mu.Lock()
	clear(monitor.starts)
	clear(monitor.stops)
	clear(monitor.approvals)
	monitor.hooksSeen = false
	monitor.recheckWorkingUntil = time.Time{}
	notify := monitor.setWorkingLocked(false)
	if monitor.publishApprovalLocked() {
		notify = monitor.onChange
	}
	monitor.mu.Unlock()
	if notify != nil {
		notify()
	}
}

// 确认哪些会话必须读取本轮记录，再让已到期的开始信号停止点亮绿环。
// 这样在两次采样之间结束的短任务即使缺少 Stop，也有一次按会话核对的机会。
func (monitor *Monitor) prepareScan(working bool, now time.Time) map[string]bool {
	monitor.mu.Lock()
	monitor.pruneHooks(now)
	if !working {
		monitor.recheckWorkingUntil = time.Time{}
	}
	fresh := make(map[string]bool, len(monitor.starts)+len(monitor.stops)+len(monitor.pending))
	for _, turn := range monitor.starts {
		fresh[turn.thread] = true
		working = working || now.Before(turn.until)
	}
	for _, turn := range monitor.stops {
		fresh[turn.thread] = true
	}
	for _, event := range monitor.pending {
		fresh[event.ThreadID] = true
	}
	notify := monitor.setWorkingLocked(working)
	monitor.mu.Unlock()
	if notify != nil {
		notify()
	}
	return fresh
}

// 调用方释放锁后再执行回调，以便回调读取快照。
func (monitor *Monitor) setWorkingLocked(working bool) func() {
	if monitor.snapshot.IsWorking == working {
		return nil
	}
	monitor.snapshot.IsWorking = working
	return monitor.onChange
}

// Snapshot 返回当前活动事实的防御性副本。
func (monitor *Monitor) Snapshot() Snapshot {
	monitor.mu.RLock()
	defer monitor.mu.RUnlock()
	snapshot := monitor.snapshot
	if snapshot.CompletionEvent != nil {
		event := *snapshot.CompletionEvent
		snapshot.CompletionEvent = &event
	}
	return snapshot
}

// Refresh 扫描新完成 turn；首次成功只建立基线，避免启动时重放历史通知。
func (monitor *Monitor) Refresh(ctx context.Context) {
	// 本地工作态已可读时先更新圆环，历史任务列表可能要等 app-server 超时。
	working := monitor.scanner.IsWorking(ctx)
	if errors.Is(ctx.Err(), context.Canceled) {
		return
	}
	started := monitor.now()
	fresh := monitor.prepareScan(working, started)
	threads, err := monitor.scanner.Scan(ctx, fresh)
	if errors.Is(ctx.Err(), context.Canceled) {
		return
	}
	now := monitor.now().Unix()
	monitor.mu.Lock()
	previous := monitor.snapshot
	onChange := monitor.onChange

	if err != nil {
		monitor.snapshot.Status = StatusUnavailable
		monitor.snapshot.Message = err.Error()
		changed := !activitySnapshotsEqual(previous, monitor.snapshot)
		monitor.mu.Unlock()
		if changed && onChange != nil {
			onChange()
		}
		return
	}

	// 只有成功完成补查才清除到期的开始信号，查询失败时下一轮仍要按会话重试。
	for id, turn := range monitor.starts {
		if !started.Before(turn.until) {
			delete(monitor.starts, id)
		}
	}
	minCompletedAt := now - int64(completionFreshnessWindow/time.Second)
	if !monitor.initialized {
		monitor.rememberCompletions(threads, minCompletedAt)
		monitor.initialized = true
		monitor.completionBaseline = started.Unix()
		// 启动基线保持静默，但本进程已经收过 Stop 的轮次仍须交付。
		for id := range monitor.stops {
			delete(monitor.seen, id)
		}
	}

	candidates := latestIdleCompletionEvents(threads)
	for index := range candidates {
		event := candidates[index]
		if request, ok := monitor.approvals[event.ThreadID]; ok && request.turn == event.ID {
			delete(monitor.approvals, event.ThreadID)
			monitor.publishApprovalLocked()
		}
		if _, exists := monitor.seen[event.ID]; exists {
			continue
		}
		stop, observedStop := monitor.stops[event.ID]
		observedStop = observedStop && stop.thread == event.ThreadID
		if monitor.superseded(event) {
			continue
		}
		if !isFreshCompletion(event, now) || (!observedStop && event.CompletedAt < monitor.completionBaseline) {
			continue
		}
		monitor.pending = append(monitor.pending, event)
		delete(monitor.stops, event.ID)
	}
	monitor.rememberCompletions(threads, minCompletedAt)
	monitor.pending = publishablePendingEvents(monitor.pending, candidates, now)
	monitor.snapshot.Status = StatusAvailable
	monitor.snapshot.Message = ""
	if len(monitor.pending) > 0 {
		event := monitor.pending[0]
		monitor.pending = monitor.pending[1:]
		event.NotifyUntil = event.CompletedAt + int64(completionFreshnessWindow/time.Second)
		monitor.snapshot.CompletionEvent = &event
	}
	changed := !activitySnapshotsEqual(previous, monitor.snapshot)
	monitor.mu.Unlock()
	if changed && onChange != nil {
		onChange()
	}
}

func activitySnapshotsEqual(a, b Snapshot) bool {
	if a.IsWorking != b.IsWorking || a.ApprovalThreadID != b.ApprovalThreadID || a.Status != b.Status || a.Message != b.Message {
		return false
	}
	if a.CompletionEvent == nil || b.CompletionEvent == nil {
		return a.CompletionEvent == b.CompletionEvent
	}
	return *a.CompletionEvent == *b.CompletionEvent
}

// publishablePendingEvents 在真正发布前再次检查队列，防止等待期间已继续运行的会话收到迟到提醒。
func publishablePendingEvents(events, candidates []CompletionEvent, now int64) []CompletionEvent {
	if len(events) == 0 {
		return events
	}
	latest := make(map[string]string, len(candidates))
	for _, candidate := range candidates {
		latest[candidate.ThreadID] = candidate.ID
	}
	publishable := events[:0]
	for _, event := range events {
		if latest[event.ThreadID] == event.ID && isFreshCompletion(event, now) {
			publishable = append(publishable, event)
		}
	}
	return publishable
}

// 每个会话只有最新轮次可以触发提醒，后续失败或中断同样使前一轮的成功提醒失效。
func latestIdleCompletionEvents(threads []Thread) []CompletionEvent {
	var events []CompletionEvent
	for _, thread := range threads {
		if len(thread.Turns) == 0 {
			continue
		}
		latest := thread.Turns[0]
		if latest.Status != TurnStatusCompleted || latest.ID == "" {
			continue
		}
		if slices.ContainsFunc(thread.Turns[1:], func(turn Turn) bool { return turn.Status == TurnStatusInProgress }) {
			continue
		}
		events = append(events, CompletionEvent{
			ID: latest.ID, ThreadID: thread.ID, Title: threadTitle(thread), CompletedAt: latest.CompletedAt,
		})
	}
	sortCompletionEvents(events)
	return events
}

// isFreshCompletion 以任务完成时间判断提醒是否过期，允许完成记录晚于实际完成时间被读到。
func isFreshCompletion(event CompletionEvent, now int64) bool {
	if event.CompletedAt <= 0 || event.CompletedAt > now {
		return false
	}
	return time.Duration(now-event.CompletedAt)*time.Second <= completionFreshnessWindow
}

// Run 持续刷新活动状态，直到本轮采集被取消。
func (monitor *Monitor) Run(ctx context.Context, refreshInterval time.Duration, queryTimeout time.Duration) {
	var workers sync.WaitGroup
	workers.Go(func() { monitor.watchApprovals(ctx) })
	defer workers.Wait()
	for {
		queryContext, cancel := context.WithTimeout(ctx, queryTimeout)
		monitor.Refresh(queryContext)
		cancel()

		timer := time.NewTimer(monitor.nextScan(refreshInterval))
		select {
		case <-ctx.Done():
			if !timer.Stop() {
				select {
				case <-timer.C:
				default:
				}
			}
			return
		case <-monitor.wake:
			timer.Stop()
		case <-timer.C:
		}
	}
}

// 保留仍可能进入提醒窗口的轮次，包括曾被新一轮遮住的旧轮次。
func (monitor *Monitor) rememberCompletions(threads []Thread, minCompletedAt int64) {
	for id, completedAt := range monitor.seen {
		if completedAt < minCompletedAt {
			delete(monitor.seen, id)
		}
	}
	for _, thread := range threads {
		for _, turn := range thread.Turns {
			if turn.Status == TurnStatusCompleted && turn.ID != "" && turn.CompletedAt >= minCompletedAt {
				monitor.seen[turn.ID] = turn.CompletedAt
			}
		}
	}
}

func sortCompletionEvents(events []CompletionEvent) {
	sort.Slice(events, func(left int, right int) bool {
		if events[left].CompletedAt == events[right].CompletedAt {
			return events[left].ID < events[right].ID
		}
		return events[left].CompletedAt < events[right].CompletedAt
	})
}

// threadTitle 统一完成通知可见标题的降级顺序。
func threadTitle(thread Thread) string {
	if title := strings.TrimSpace(thread.Name); title != "" {
		return title
	}
	if preview := strings.TrimSpace(thread.Preview); preview != "" {
		return preview
	}
	return "Codex 任务"
}
