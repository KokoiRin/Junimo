package codexusage

import (
	"context"
	"errors"
	"strings"
	"sync"
	"time"

	"junimo/backend/internal/codexappserver"
	"junimo/backend/internal/quota"
)

const staleQuotaGrace = 5 * time.Minute

// Client 复用长生命周期 Codex app-server 会话查询额度，避免每次刷新重复启停子进程。
type Client struct {
	session *codexappserver.Session
	now     func() time.Time

	mu            sync.Mutex
	lastWindow    quota.Window
	lastFetchedAt time.Time
}

func NewClient(session *codexappserver.Session) *Client {
	return &Client{session: session, now: time.Now}
}

func (client *Client) Query(ctx context.Context) (quota.Snapshot, error) {
	var result rateLimitsResult
	if err := client.session.Call(ctx, "account/rateLimits/read", nil, &result); err != nil {
		if errors.Is(ctx.Err(), context.Canceled) {
			return quota.Snapshot{}, ctx.Err()
		}
		return client.quotaAfterRefreshError(err)
	}
	snapshot, err := snapshotFromRateLimits(result)
	client.mu.Lock()
	defer client.mu.Unlock()
	if err != nil {
		// 服务已响应但没有有效周窗口，旧读数已无法代表当前额度。
		client.lastFetchedAt = time.Time{}
		return quota.Snapshot{}, err
	}
	client.lastWindow = *snapshot.Primary
	client.lastFetchedAt = client.now()
	snapshot.RefreshedAt = client.lastFetchedAt.UTC().Format(time.RFC3339)
	return snapshot, nil
}

func (client *Client) quotaAfterRefreshError(err error) (quota.Snapshot, error) {
	// 网关有时会把整页 HTML 放进错误里，快照只需保留请求失败的摘要。
	detail, _, hasBody := strings.Cut(err.Error(), "; body=")
	if hasBody {
		err = errors.New(detail)
	}

	client.mu.Lock()
	defer client.mu.Unlock()
	now := client.now()
	window := client.lastWindow
	if client.lastFetchedAt.IsZero() || !now.Before(client.lastFetchedAt.Add(staleQuotaGrace)) ||
		(window.ResetsAt > 0 && now.Unix() >= window.ResetsAt) {
		return quota.Snapshot{}, err
	}
	return quota.Snapshot{
		Status:      quota.StatusAvailable,
		Primary:     &window,
		Message:     "周额度刷新失败，显示上次读数。\n" + detail,
		RefreshedAt: client.lastFetchedAt.UTC().Format(time.RFC3339),
	}, nil
}
