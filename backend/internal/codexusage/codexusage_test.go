package codexusage

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"junimo/backend/internal/codexappserver"
	"junimo/backend/internal/quota"
)

// 连续两次查询额度时应复用同一个 app-server 进程并分别得到周额度 99% 和 88%，同时提供合法的刷新时间。
func TestClientReusesPersistentSessionAcrossQueries(t *testing.T) {
	dir := t.TempDir()
	startsFile := filepath.Join(dir, "starts.log")
	executable := filepath.Join(dir, "fake-codex")
	script := `#!/bin/sh
echo "$$" >> "` + startsFile + `"
while IFS= read -r line; do
	case "$line" in
	  *'"id":0'*)
	      printf '%s\n' '{"id":0,"result":{"userAgent":"fake"}}'
	      ;;
	  *'"id":1'*'account/rateLimits/read'*)
	      printf '%s\n' '{"id":1,"result":{"rateLimits":{"primary":{"usedPercent":6,"windowDurationMins":300,"resetsAt":1783655023},"secondary":{"usedPercent":1,"windowDurationMins":10080,"resetsAt":1784241823}}}}'
	      ;;
	  *'"id":2'*'account/rateLimits/read'*)
	      printf '%s\n' '{"id":2,"result":{"rateLimits":{"primary":{"usedPercent":12,"windowDurationMins":10080,"resetsAt":1783655023}}}}'
	      ;;
	esac
done
`
	if err := os.WriteFile(executable, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}

	session := codexappserver.NewSession(executable)
	t.Cleanup(session.Close)
	client := NewClient(session)

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	first, err := client.Query(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if first.Primary == nil || first.Primary.RemainingPercent != 99 {
		t.Fatalf("first primary = %#v, want 99%% remaining", first.Primary)
	}
	if _, err := time.Parse(time.RFC3339, first.RefreshedAt); err != nil {
		t.Fatalf("refreshedAt = %q, want RFC3339 timestamp: %v", first.RefreshedAt, err)
	}

	second, err := client.Query(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if second.Primary == nil || second.Primary.RemainingPercent != 88 {
		t.Fatalf("second primary = %#v, want 88%% remaining", second.Primary)
	}

	startsData, err := os.ReadFile(startsFile)
	if err != nil {
		t.Fatal(err)
	}
	starts := strings.Split(strings.TrimSpace(string(startsData)), "\n")
	if len(starts) != 1 {
		t.Fatalf("app-server started %d times (%v), want 1 persistent process", len(starts), starts)
	}
}

// 周额度查询遇到 403 时保留同周期内的最近读数和原时间，重置或五分钟后失效，恢复成功后显示新额度。
func TestClientPreservesRecentQuotaAcrossRefreshErrors(t *testing.T) {
	dir := t.TempDir()
	executable := filepath.Join(dir, "fake-codex")
	response := filepath.Join(dir, "response.json")
	script := `#!/bin/sh
while IFS= read -r line; do
	case "$line" in
	  *'"method":"initialize"'*)
	      printf '%s\n' '{"id":0,"result":{"userAgent":"fake"}}'
	      ;;
	  *'account/rateLimits/read'*)
	      id=$(printf '%s\n' "$line" | sed -n 's/^{"id":\([0-9]*\),.*/\1/p')
	      printf '{"id":%s,%s}\n' "$id" "$(cat "` + response + `")"
	      ;;
	esac
done
`
	if err := os.WriteFile(executable, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	session := codexappserver.NewSession(executable)
	t.Cleanup(session.Close)
	client := NewClient(session)
	now := time.Date(2026, 12, 11, 12, 0, 0, 0, time.UTC)
	client.now = func() time.Time { return now }
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	query := func(payload string) (quota.Snapshot, error) {
		t.Helper()
		if err := os.WriteFile(response, []byte(payload), 0o600); err != nil {
			t.Fatal(err)
		}
		return client.Query(ctx)
	}
	const forbidden = `"error":{"code":-32603,"message":"usage failed: 403 Forbidden; body=<html>denied</html>"}`
	expectUnavailable := func() {
		t.Helper()
		_, err := query(forbidden)
		if err == nil || err.Error() != "usage failed: 403 Forbidden" {
			t.Fatalf("expected unavailable quota with a concise 403 error, got %v", err)
		}
	}
	expectAvailable := func(snapshot quota.Snapshot, err error, remaining int, fetched time.Time, stale bool) {
		t.Helper()
		if err != nil || snapshot.Status != quota.StatusAvailable || snapshot.Primary == nil ||
			snapshot.Primary.RemainingPercent != remaining || snapshot.RefreshedAt != fetched.Format(time.RFC3339) ||
			(snapshot.Message != "") != stale || strings.Contains(snapshot.Message, "<html>") {
			t.Fatalf("unexpected quota snapshot: %+v, error: %v", snapshot, err)
		}
	}

	expectUnavailable()
	fetched := now
	snapshot, err := query(fmt.Sprintf(`"result":{"rateLimits":{"primary":{"usedPercent":89,"windowDurationMins":10080,"resetsAt":%d}}}`, now.Add(2*time.Minute).Unix()))
	expectAvailable(snapshot, err, 11, fetched, false)
	now = now.Add(time.Minute)
	snapshot, err = query(forbidden)
	expectAvailable(snapshot, err, 11, fetched, true)
	now = now.Add(time.Minute)
	expectUnavailable()

	const recovered = `"result":{"rateLimits":{"primary":{"usedPercent":78,"windowDurationMins":10080}}}`
	fetched = now
	snapshot, err = query(recovered)
	expectAvailable(snapshot, err, 22, fetched, false)
	now = fetched.Add(staleQuotaGrace - time.Second)
	snapshot, err = query(forbidden)
	expectAvailable(snapshot, err, 22, fetched, true)
	now = fetched.Add(staleQuotaGrace)
	expectUnavailable()

	snapshot, err = query(recovered)
	expectAvailable(snapshot, err, 22, now, false)
	if _, err := query(`"result":{"rateLimits":{"primary":{"usedPercent":0,"windowDurationMins":300}}}`); err == nil {
		t.Fatal("a successful response without a weekly window must invalidate the old quota")
	}
	expectUnavailable()
}

// 周窗口异常返回已用 105% 或 -5% 时，剩余量应分别限制在 0% 和 100%。
func TestParseRateLimitsClampsUnexpectedPercentages(t *testing.T) {
	for _, test := range []struct{ used, remaining int }{{105, 0}, {-5, 100}} {
		response := []byte(fmt.Sprintf(`{"result":{"rateLimits":{"primary":{"usedPercent":%d,"windowDurationMins":10080}}}}`, test.used))
		snapshot, err := parseRateLimitsFixture(response)
		if err != nil {
			t.Fatal(err)
		}
		if snapshot.Primary == nil || snapshot.Primary.RemainingPercent != test.remaining {
			t.Fatalf("已用 %d%% 时得到 %#v，预期剩余 %d%%", test.used, snapshot.Primary, test.remaining)
		}
	}
}

// 输入为截断 JSON、只有其他额度桶、只有 5 小时额度或周窗口缺少用量时，解析应返回错误，界面不会得到伪造的满额状态。
func TestParseRateLimitsRejectsMalformedOrIncompleteResponses(t *testing.T) {
	tests := []struct {
		name     string
		response string
	}{
		{name: "malformed JSON", response: `{"result":`},
		{name: "missing usage", response: `{"result":{"rateLimits":{"secondary":{"usedPercent":null,"windowDurationMins":10080}}}}`},
		{name: "short window only", response: `{"result":{"rateLimits":{"primary":{"usedPercent":0,"windowDurationMins":300}}}}`},
		{name: "missing Codex bucket", response: `{"result":{"rateLimits":{"limitId":"other","primary":{"usedPercent":0}}}}`},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			if _, err := parseRateLimitsFixture([]byte(test.response)); err == nil {
				t.Fatal("ParseRateLimits should reject an unusable response")
			}
		})
	}
}

// Codex 通用桶的 5 小时额度为满额、周额度已耗尽时，只应显示已耗尽的周额度，即使默认桶来自另一条限额。
func TestParseRateLimitsSelectsExhaustedWeeklyWindow(t *testing.T) {
	response := []byte(`{"result":{
		"rateLimits":{"limitId":"other","primary":{"usedPercent":80}},
		"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":0,"windowDurationMins":300},
			"secondary":{"usedPercent":100,"windowDurationMins":10080,"resetsAt":1784241823}}}
	}}`)
	snapshot, err := parseRateLimitsFixture(response)
	if err != nil {
		t.Fatal(err)
	}
	if snapshot.Status != quota.StatusAvailable || snapshot.Primary == nil || snapshot.Primary.RemainingPercent != 0 ||
		snapshot.Primary.WindowDurationMinutes != 10080 || snapshot.Primary.ResetsAt != 1784241823 || snapshot.Secondary != nil {
		t.Fatalf("snapshot = %#v，预期只展示周额度 0%% 和重置时间", snapshot)
	}
}

// 套餐只返回有效周窗口、主窗口用量为空时，圆环应显示实际的周额度。
func TestParseRateLimitsSupportsSecondaryOnly(t *testing.T) {
	response := []byte(`{"result":{"rateLimits":{"primary":{"usedPercent":null},
		"secondary":{"usedPercent":20,"windowDurationMins":10080}}}}`)
	snapshot, err := parseRateLimitsFixture(response)
	if err != nil {
		t.Fatal(err)
	}
	if snapshot.Primary == nil || snapshot.Primary.RemainingPercent != 80 {
		t.Fatalf("snapshot = %#v，预期仅展示周额度 80%%", snapshot)
	}
}

// 周额度是唯一的主窗口且已用 25% 时，应得到剩余 75% 和准确的重置时间。
func TestParseRateLimitsAllowsMissingSecondaryAndPreservesResetTime(t *testing.T) {
	response := []byte(`{
		"result": {"rateLimits": {
			"primary": {"usedPercent": 25, "windowDurationMins": 10080, "resetsAt": 1783655023}
		}}
	}`)

	snapshot, err := parseRateLimitsFixture(response)
	if err != nil {
		t.Fatal(err)
	}
	if snapshot.Primary == nil || snapshot.Primary.RemainingPercent != 75 {
		t.Fatalf("primary = %#v, want 75%% remaining", snapshot.Primary)
	}
	if snapshot.Primary.ResetsAt != 1783655023 {
		t.Fatalf("resetsAt = %d, want 1783655023", snapshot.Primary.ResetsAt)
	}
	if snapshot.Secondary != nil {
		t.Fatalf("secondary = %#v, want nil", snapshot.Secondary)
	}
}

// 客户端收到空可执行文件路径时，应在启动进程前立即返回错误，不能生成 loading 或 available 的伪快照。
func TestClientRequiresAnExecutable(t *testing.T) {
	if _, err := NewClient(codexappserver.NewSession("")).Query(context.Background()); err == nil {
		t.Fatal("query should fail when no Codex executable is available")
	}
}

func parseRateLimitsFixture(data []byte) (quota.Snapshot, error) {
	var response struct {
		Result rateLimitsResult `json:"result"`
	}
	if err := json.Unmarshal(data, &response); err != nil {
		return quota.Snapshot{}, err
	}
	return snapshotFromRateLimits(response.Result)
}
