package companion

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"junimo/backend/internal/codexactivity"
	"junimo/backend/internal/codexappserver"
)

// 每轮先走真实的缓存及 RPC 路径，再只向测试监控器返回上一轮扫描刚结束时生成的完成记录。
type pollingProbe struct {
	*codexactivity.Client
	previousScan time.Time
	eventReady   time.Time
	scanTime     time.Duration
	count        int
}

func (p *pollingProbe) Scan(ctx context.Context, fresh map[string]bool) ([]codexactivity.Thread, error) {
	start := time.Now()
	if _, err := p.Client.Scan(ctx, fresh); err != nil {
		return nil, err
	}
	end := time.Now()
	p.scanTime = end.Sub(start)
	p.eventReady, p.previousScan = p.previousScan, end
	if p.eventReady.IsZero() {
		return nil, nil
	}
	p.count++
	return []codexactivity.Thread{{
		ID: "perf-thread", Turns: []codexactivity.Turn{{
			ID: strconv.Itoa(p.count), Status: codexactivity.TurnStatusCompleted, CompletedAt: p.eventReady.Unix(),
		}},
	}}, nil
}

type processSample struct {
	pid        string
	cpuSeconds float64
	rssMiB     float64
}

func sampleCodexChild(t *testing.T) processSample {
	t.Helper()
	out, err := exec.Command("pgrep", "-P", strconv.Itoa(os.Getpid())).Output()
	pids := strings.Fields(string(out))
	if err != nil || len(pids) != 1 {
		t.Fatalf("期望独立采样进程只有一个 Codex 子进程，实际为 %v (%v)", pids, err)
	}
	out, err = exec.Command("ps", "-p", pids[0], "-o", "time=,rss=").Output()
	fields := strings.Fields(string(out))
	if err != nil || len(fields) != 2 {
		t.Fatalf("读取 Codex 子进程使用量失败 (%v)", err)
	}
	var cpu float64
	for _, part := range strings.Split(fields[0], ":") {
		value, err := strconv.ParseFloat(part, 64)
		if err != nil {
			t.Fatal(err)
		}
		cpu = cpu*60 + value
	}
	rss, err := strconv.ParseFloat(fields[1], 64)
	if err != nil {
		t.Fatal(err)
	}
	return processSample{pids[0], cpu, rss / 1024}
}

// 用本机 Codex 历史预热后，分别以产品间隔和双倍间隔扫描三次，核对模拟完成事件可见的延迟并采样子进程开销。
func TestLocalPollingPerformance(t *testing.T) {
	path := os.Getenv("JUNIMO_PERF_REPORT")
	if path == "" {
		t.Skip("仅在本机性能检查时运行")
	}
	exe := codexappserver.ResolveExecutable()
	if exe == "" {
		t.Fatal("请在装有 Codex 的 Mac 上运行性能检查")
	}
	version, err := exec.Command(exe, "--version").Output()
	if err != nil {
		t.Fatal(err)
	}
	metrics := map[string][]float64{}
	for _, phase := range []struct {
		name     string
		interval time.Duration
	}{
		{"current", activityRefreshInterval}, {"double", 2 * activityRefreshInterval},
	} {
		measurePolling(t, exe, phase.name, phase.interval, metrics)
	}
	measureHook(t, exe, metrics)
	data, err := json.Marshal(struct {
		Version string               `json:"codex"`
		Metrics map[string][]float64 `json:"metrics"`
	}{strings.TrimSpace(string(version)), metrics})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, data, 0600); err != nil {
		t.Fatalf("写入性能报告失败，%v", err)
	}
}

func measurePolling(t *testing.T, exe, key string, interval time.Duration, metrics map[string][]float64) {
	t.Helper()
	session := codexappserver.NewSession(exe)
	defer session.Close()
	probe := &pollingProbe{Client: codexactivity.NewClient(session)}
	monitor := codexactivity.NewMonitor(probe)
	ctx, cancel := context.WithTimeout(t.Context(), 4*interval+2*activityQueryTimeout)
	defer cancel()
	var start time.Time
	var first processSample
	var goStart float64
	lastID := ""
	monitor.SetOnChange(func() {
		snapshot := monitor.Snapshot()
		if snapshot.Status == codexactivity.StatusUnavailable {
			t.Fatalf("本机 Codex 查询失败")
		}
		if snapshot.Status != codexactivity.StatusAvailable {
			return
		}
		if start.IsZero() {
			first = sampleCodexChild(t)
			goStart = processCPUSeconds(t)
			start = time.Now()
			return
		}
		event := snapshot.CompletionEvent
		if event == nil || event.ID == lastID {
			return
		}
		lastID = event.ID
		metrics[key+"_delay"] = append(metrics[key+"_delay"], time.Since(probe.eventReady).Seconds())
		metrics[key+"_scan"] = append(metrics[key+"_scan"], float64(probe.scanTime)/float64(time.Millisecond))
		if len(metrics[key+"_delay"]) == 3 {
			last := sampleCodexChild(t)
			if first.pid != last.pid {
				t.Fatal("采样期间 Codex 子进程发生替换")
			}
			elapsed := time.Since(start).Seconds()
			metrics[key+"_cpu"] = []float64{100 * (last.cpuSeconds - first.cpuSeconds) / elapsed}
			metrics[key+"_go_cpu"] = []float64{100 * (processCPUSeconds(t) - goStart) / elapsed}
			metrics[key+"_rss"] = []float64{last.rssMiB}
			cancel()
		}
	})
	monitor.Run(ctx, interval, activityQueryTimeout)
	if len(metrics[key+"_delay"]) != 3 {
		t.Fatal("未收到全部模拟完成事件")
	}
}

func processCPUSeconds(t *testing.T) float64 {
	t.Helper()
	var usage syscall.Rusage
	if err := syscall.Getrusage(syscall.RUSAGE_SELF, &usage); err != nil {
		t.Fatal(err)
	}
	return float64(usage.Utime.Nano()+usage.Stime.Nano()) / float64(time.Second)
}

// 同一台 Mac 上先让后端静置十二秒，再从 hook 入口触发一次模拟结束，用真实会话扫描确认唤醒延迟。
type hookProbe struct {
	*codexactivity.Client
	realThread string
	scans      atomic.Int32
	completed  atomic.Int64
}

func (p *hookProbe) Scan(ctx context.Context, fresh map[string]bool) ([]codexactivity.Thread, error) {
	var actual map[string]bool
	if len(fresh) != 0 && p.realThread != "" {
		actual = map[string]bool{p.realThread: true}
	}
	threads, err := p.Client.Scan(ctx, actual)
	if err != nil {
		return nil, err
	}
	if len(threads) > 0 {
		p.realThread = threads[0].ID
	}
	p.scans.Add(1)
	at := p.completed.Load()
	if at == 0 {
		return nil, nil
	}
	return []codexactivity.Thread{{ID: "perf-session", Turns: []codexactivity.Turn{{
		ID: "perf-turn", Status: codexactivity.TurnStatusCompleted, CompletedAt: at,
	}}}}, nil
}

func measureHook(t *testing.T, exe string, metrics map[string][]float64) {
	t.Helper()
	session := codexappserver.NewSession(exe)
	defer session.Close()
	source := &hookProbe{Client: codexactivity.NewClient(session)}
	m := codexactivity.NewMonitor(source)
	send := func(name string) {
		body, err := json.Marshal(codexactivity.Hook{Event: name, Thread: "perf-session", Turn: "perf-turn"})
		if err != nil {
			t.Fatal(err)
		}
		r := httptest.NewRequest("POST", "http://127.0.0.1:"+defaultPort+hookPath, bytes.NewReader(body))
		r.Header.Set("Content-Type", "application/json")
		w := httptest.NewRecorder()
		hookHandler(m)(w, r)
		if w.Code != http.StatusNoContent {
			t.Fatalf("hook HTTP %d", w.Code)
		}
	}
	send("UserPromptSubmit")
	done := make(chan struct{})
	ready := make(chan struct{}, 1)
	published := make(chan struct{}, 1)
	m.SetOnChange(func() {
		s := m.Snapshot()
		if s.Status == codexactivity.StatusAvailable {
			ch := ready
			if s.CompletionEvent != nil {
				ch = published
			}
			select {
			case ch <- struct{}{}:
			default:
			}
		}
	})
	ctx, cancel := context.WithCancel(t.Context())
	go func() { defer close(done); m.Run(ctx, activityRefreshInterval, activityQueryTimeout) }()
	defer func() { cancel(); <-done }()
	select {
	case <-ready:
	case <-time.After(activityQueryTimeout):
		t.Fatal("事件采样未完成预热")
	}
	first := sampleCodexChild(t)
	firstScans := source.scans.Load()
	start := time.Now()
	time.Sleep(12 * time.Second)
	last := sampleCodexChild(t)
	if first.pid != last.pid {
		t.Fatal("空闲采样时子进程发生替换")
	}
	metrics["hook_idle_cpu"] = []float64{100 * (last.cpuSeconds - first.cpuSeconds) / time.Since(start).Seconds()}
	metrics["hook_idle_scans"] = []float64{float64(source.scans.Load() - firstScans)}
	if metrics["hook_idle_scans"][0] > 2 {
		t.Fatal("启用事件后仍频繁扫描空闲会话")
	}
	start = time.Now()
	source.completed.Store(start.Unix())
	send("Stop")
	select {
	case <-published:
		metrics["hook_delay"] = []float64{time.Since(start).Seconds()}
	case <-time.After(2 * time.Second):
		t.Fatal("Stop 未能及时唤醒后端确认完成状态")
	}
}
