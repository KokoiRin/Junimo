package companion

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"junimo/backend/internal/codexactivity"
)

type idleHookSource struct{}

func (idleHookSource) Scan(context.Context, map[string]bool) ([]codexactivity.Thread, error) {
	return nil, nil
}
func (idleHookSource) IsWorking(context.Context) bool { return false }

// 命令收到含提示词的输入后仅转交三个身份字段，后端从同一条 HTTP 链路立即点亮绿环。
func TestHookBridgeForwardsOnlyLifecycleFields(t *testing.T) {
	monitor := codexactivity.NewMonitor(idleHookSource{})
	keys := make(chan int, 1)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, err := io.ReadAll(r.Body)
		if err != nil {
			t.Error(err)
			return
		}
		var fields map[string]string
		if err := json.Unmarshal(raw, &fields); err != nil {
			t.Error(err)
			return
		}
		keys <- len(fields)
		r.Body = io.NopCloser(strings.NewReader(string(raw)))
		hookHandler(monitor)(w, r)
	}))
	defer server.Close()
	forwardCodexHook(strings.NewReader(`{"hook_event_name":"UserPromptSubmit","session_id":"s1","turn_id":"t1","prompt":"private","transcript_path":"private"}`), server.URL+hookPath)
	if !monitor.Snapshot().IsWorking {
		t.Fatal("未通过本机 HTTP 触发绿环")
	}
	if <-keys != 3 {
		t.Fatal("回调附带了额外字段")
	}
}

// 授权请求含命令和路径时只转交三个身份字段，而且不向 Codex 返回授权决定。
func TestPermissionHookDoesNotForwardCommand(t *testing.T) {
	const thread = "019d1f61-0dd7-7dd1-b6f4-0d64c4c162a1"
	got := make(chan map[string]any, 1)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var data map[string]any
		if err := json.NewDecoder(r.Body).Decode(&data); err != nil {
			t.Error(err)
		}
		got <- data
		w.WriteHeader(http.StatusNoContent)
	}))
	defer server.Close()
	forwardCodexHook(strings.NewReader(`{"hook_event_name":"PermissionRequest","session_id":"`+thread+`","turn_id":"t1","tool_input":{"command":"private"},"cwd":"private"}`), server.URL+hookPath)
	select {
	case data := <-got:
		if len(data) != 3 || data["hook_event_name"] != "PermissionRequest" || data["session_id"] != thread || data["turn_id"] != "t1" {
			t.Fatal(data)
		}
	default:
		t.Fatal("没有收到授权请求")
	}
}

// 网页发起的提交、无效轮次和不认识的事件都不应更改工作状态。
func TestHookEndpointRejectsInvalidSignals(t *testing.T) {
	m := codexactivity.NewMonitor(idleHookSource{})
	for _, tc := range []struct {
		origin, event, turn string
		code                int
	}{
		{"https://example.com", "UserPromptSubmit", "t", 403}, {"", "Stop", "", 400}, {"", "SubagentStop", "t", 400},
	} {
		data, _ := json.Marshal(codexactivity.Hook{Event: tc.event, Thread: "s", Turn: tc.turn})
		r := httptest.NewRequest("POST", "http://127.0.0.1:44832"+hookPath, strings.NewReader(string(data)))
		r.Header.Set("Origin", tc.origin)
		r.Header.Set("Content-Type", "application/json")
		w := httptest.NewRecorder()
		hookHandler(m)(w, r)
		if w.Code != tc.code || m.Snapshot().IsWorking {
			t.Fatalf("意外的状态，HTTP %d", w.Code)
		}
	}
}
