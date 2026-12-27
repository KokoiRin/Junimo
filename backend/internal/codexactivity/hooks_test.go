package codexactivity

import (
	"context"
	"testing"
	"time"
)

// 两个对话先后开始后，取消其一仍保持绿环，另一个 Stop 直到成功记录落盘才发出一次通知。
func TestHooksTrackConcurrentTurnsAndConfirmStop(t *testing.T) {
	now := int64(100)
	source := &fakeScanner{}
	m := testMonitorAt(source, &now)
	m.Refresh(t.Context())
	observe := func(event, thread string) { m.ObserveHook(Hook{event, thread, thread + "-turn"}) }
	observe("UserPromptSubmit", "a")
	observe("UserPromptSubmit", "b")
	if !m.Snapshot().IsWorking {
		t.Fatal("开始信号应立即点亮")
	}
	observe("Interrupt", "a")
	m.Refresh(t.Context())
	if !m.Snapshot().IsWorking {
		t.Fatal("另一对话仍在运行")
	}
	observe("Stop", "b")
	m.Refresh(t.Context())
	if m.Snapshot().CompletionEvent != nil {
		t.Fatal("Stop 早于持久化结果")
	}
	if m.nextScan(time.Hour) >= time.Second {
		t.Fatal("应尽快复查尚未落盘的状态")
	}
	source.set([]Thread{completedThread("a", "a-turn", "取消", 100), completedThread("b", "b-turn", "完成", 100)}, nil)
	m.Refresh(t.Context())
	s := m.Snapshot()
	if s.IsWorking || s.CompletionEvent == nil || s.CompletionEvent.ID != "b-turn" {
		t.Fatalf("意外快照 %#v", s)
	}
	count := 0
	m.SetOnChange(func() { count++ })
	observe("Stop", "b")
	m.Refresh(t.Context())
	if count != 0 || m.nextScan(time.Hour) != reconcileInterval {
		t.Fatal("重复信号不应再发通知或持续快速查询")
	}
}

// 缺少结束回调时，保底扫描应恢复真实工作状态并在通知窗口内找回完成记录。
func TestMissingHookReconciles(t *testing.T) {
	now := int64(100)
	src := &fakeScanner{}
	m := testMonitorAt(src, &now)
	m.Refresh(t.Context())
	m.ObserveHook(Hook{"UserPromptSubmit", "a", "a-turn"})
	now += int64(reconcileInterval / time.Second)
	src.set([]Thread{completedThread("a", "a-turn", "完成", now-2)}, nil)
	m.Refresh(t.Context())
	s := m.Snapshot()
	if s.IsWorking || s.CompletionEvent == nil {
		t.Fatal("漏报 Stop 后补查未恢复空闲并发布完成")
	}
}

// 监控刚启动时收到的 Stop 可以在首次扫描确认，同批历史以及新轮次已开始的旧完成均保持静默。
func TestHooksAtStartupAndSupersededTurn(t *testing.T) {
	now := int64(100)
	src := &fakeScanner{}
	m := testMonitorAt(src, &now)
	m.ObserveHook(Hook{"Stop", "a", "exact"})
	src.set([]Thread{completedThread("a", "exact", "本轮", 99), completedThread("b", "older", "历史", 99)}, nil)
	m.Refresh(context.Background())
	if event := m.Snapshot().CompletionEvent; event == nil || event.ID != "exact" {
		t.Fatal("冷启动漏掉了已收到的 Stop")
	}
	m.ObserveHook(Hook{"Stop", "b", "previous"})
	m.ObserveHook(Hook{"UserPromptSubmit", "b", "next"})
	src.set([]Thread{completedThread("b", "previous", "已继续", 100)}, nil)
	m.Refresh(context.Background())
	if m.Snapshot().CompletionEvent.ID != "exact" {
		t.Fatal("已继续的旧轮次被当作新完成")
	}
}

// 两条提醒同时排队后，第二个会话已收到下一轮开始信号，即使历史尚未更新，也不应再弹出上一轮的提醒。
func TestNewPromptSupersedesQueuedCompletionBeforeHistoryUpdates(t *testing.T) {
	now := int64(100)
	source := &fakeScanner{}
	m := testMonitorAt(source, &now)
	m.Refresh(t.Context())
	now++
	source.set([]Thread{
		completedThread("first", "a", "第一条", now),
		completedThread("second", "b", "等待中", now),
	}, nil)
	m.Refresh(t.Context())
	m.ObserveHook(Hook{"UserPromptSubmit", "second", "next"})
	m.Refresh(t.Context())
	if event := m.Snapshot().CompletionEvent; event == nil || event.ID != "a" {
		t.Fatalf("不应发布已开始新一轮的旧提醒 %v", event)
	}
}
