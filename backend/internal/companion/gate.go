package companion

import (
	"context"
	"sync"
)

// agentGate 根据桌面应用运行状态按需启停后台采集协程，并在重启前确保上一轮资源释放完成。
type agentGate struct {
	parent   context.Context
	run      func(context.Context)
	onPaused func()

	mu     sync.Mutex
	cancel context.CancelFunc
	done   chan struct{}
}

func newAgentGate(parent context.Context, run func(context.Context), onPaused func()) *agentGate {
	return &agentGate{
		parent:   parent,
		run:      run,
		onPaused: onPaused,
	}
}

// SetActive 在目标应用启动时拉起采集，退出时取消上下文以暂停轮询并释放子进程。
func (g *agentGate) SetActive(active bool) {
	g.mu.Lock()
	defer g.mu.Unlock()
	if active == (g.cancel != nil) {
		return
	}
	if !active {
		g.stopLocked()
		if g.onPaused != nil {
			g.onPaused()
		}
		return
	}
	if g.parent.Err() != nil {
		return
	}
	childCtx, cancel := context.WithCancel(g.parent)
	done := make(chan struct{})
	g.cancel = cancel
	g.done = done
	go func() {
		defer close(done)
		g.run(childCtx)
	}()
}

// Stop 取消正在运行的采集并等待清理完成。
func (g *agentGate) Stop() {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.stopLocked()
}

func (g *agentGate) stopLocked() {
	if g.cancel != nil {
		g.cancel()
		<-g.done
		g.cancel = nil
		g.done = nil
	}
}
