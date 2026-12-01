package companion

import (
	"bytes"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"time"

	"junimo/backend/internal/codexactivity"
)

const hookPath = "/codex/hook"

// ForwardCodexHook 在 Codex 进程之外投递最小事件；Junimo 未启动时也不会等待启动或阻塞任务。
func ForwardCodexHook(input io.Reader) {
	forwardCodexHook(input, "http://127.0.0.1:"+defaultPort+hookPath)
}

func forwardCodexHook(input io.Reader, url string) {
	var hook codexactivity.Hook
	if json.NewDecoder(io.LimitReader(input, 8<<20)).Decode(&hook) != nil || !hook.Valid() {
		return
	}
	body, err := json.Marshal(hook)
	if err != nil {
		return
	}
	client := http.Client{Timeout: 300 * time.Millisecond, CheckRedirect: func(*http.Request, []*http.Request) error {
		return http.ErrUseLastResponse
	}}
	resp, err := client.Post(url, "application/json", bytes.NewReader(body))
	if err == nil {
		resp.Body.Close()
	}
}

func hookHandler(m *codexactivity.Monitor) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		host, _, err := net.SplitHostPort(r.Host)
		if err != nil || host != "127.0.0.1" || r.Header.Get("Origin") != "" || r.Header.Get("Content-Type") != "application/json" {
			w.WriteHeader(http.StatusForbidden)
			return
		}
		var hook codexactivity.Hook
		body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 1024))
		if err != nil || json.Unmarshal(body, &hook) != nil || !hook.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		m.ObserveHook(hook)
		w.WriteHeader(http.StatusNoContent)
	}
}
