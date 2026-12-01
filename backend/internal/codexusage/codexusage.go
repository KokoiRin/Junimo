// Package codexusage adapts Codex app-server quota snapshots into Junimo's shared quota contract.
// It does not expose Codex process or JSON-RPC details to the Swift shell.
package codexusage

import (
	"errors"

	"junimo/backend/internal/quota"
)

type rateLimitWindow struct {
	UsedPercent        *int  `json:"usedPercent"`
	WindowDurationMins int   `json:"windowDurationMins"`
	ResetsAt           int64 `json:"resetsAt"`
}

type rateLimitsResult struct {
	RateLimits          rateLimitBucket            `json:"rateLimits"`
	RateLimitsByLimitID map[string]rateLimitBucket `json:"rateLimitsByLimitId"`
}

type rateLimitBucket struct {
	LimitID   string           `json:"limitId"`
	Primary   *rateLimitWindow `json:"primary"`
	Secondary *rateLimitWindow `json:"secondary"`
}

func snapshotFromRateLimits(result rateLimitsResult) (quota.Snapshot, error) {
	bucket, found := result.RateLimitsByLimitID["codex"]
	if !found {
		bucket = result.RateLimits
		if bucket.LimitID != "" && bucket.LimitID != "codex" {
			return quota.Snapshot{}, errors.New("未找到 Codex 通用额度")
		}
	}
	const weeklyMinutes = 7 * 24 * 60
	for _, window := range []*rateLimitWindow{bucket.Primary, bucket.Secondary} {
		if window != nil && window.WindowDurationMins == weeklyMinutes && window.UsedPercent != nil {
			return quota.Snapshot{Status: quota.StatusAvailable, Primary: windowSnapshot(window)}, nil
		}
	}
	return quota.Snapshot{}, errors.New("未找到 Codex 周额度")
}

func windowSnapshot(window *rateLimitWindow) *quota.Window {
	remaining := 100 - min(100, max(0, *window.UsedPercent))
	return &quota.Window{
		RemainingPercent:      remaining,
		WindowDurationMinutes: window.WindowDurationMins,
		ResetsAt:              window.ResetsAt,
	}
}
