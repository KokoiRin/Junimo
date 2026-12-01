package codexactivity

import (
	"context"
	"os"
	"sync"

	"junimo/backend/internal/codexappserver"
)

const recentThreadLimit = 12

// Client 通过一个长生命周期 Codex app-server 读取最近会话的持久化 turn 状态。
type Client struct {
	mu           sync.Mutex
	session      *codexappserver.Session
	cache        map[string]Thread
	desktopWork  *workRoutes
	workingMu    sync.Mutex
	workingCache workingCache
}

// NewClient 创建延迟启动的活动读取客户端。
func NewClient(session *codexappserver.Session) *Client {
	home, _ := os.UserHomeDir()
	return &Client{
		desktopWork: &workRoutes{home: home},
		session:     session,
		cache:       make(map[string]Thread),
	}
}

// Scan 返回最近线程及其在本次更新时间对应的 turn 投影。
func (client *Client) Scan(ctx context.Context, fresh map[string]bool) ([]Thread, error) {
	client.mu.Lock()
	defer client.mu.Unlock()
	var listed struct {
		Data []threadPayload `json:"data"`
	}
	if err := client.session.Call(ctx, "thread/list", map[string]any{
		"limit":         recentThreadLimit,
		"sortKey":       "updated_at",
		"sortDirection": "desc",
	}, &listed); err != nil {
		return nil, err
	}

	client.workingMu.Lock()
	localTurns := client.workingCache.turns // 每次采样替换整张只读表。
	client.workingMu.Unlock()
	threads := make([]Thread, 0, len(listed.Data))
	current := make(map[string]struct{}, len(listed.Data))
	for _, summary := range listed.Data {
		current[summary.ID] = struct{}{}
		if turns := localTurns[summary.ID]; len(turns) > 0 {
			thread := summary.project()
			thread.Turns = turns
			threads = append(threads, thread)
			delete(client.cache, summary.ID)
			continue
		}
		if cached, exists := client.cache[summary.ID]; exists && !fresh[summary.ID] && cached.UpdatedAt == summary.UpdatedAt {
			threads = append(threads, cached)
			continue
		}
		thread, err := client.readTurns(ctx, summary)
		if err != nil {
			return nil, err
		}
		if fresh[thread.ID] {
			// Stop 可能先于提交。下一次保底扫描也要看到同一秒内迟到的终态。
			delete(client.cache, thread.ID)
		} else {
			client.cache[thread.ID] = thread
		}
		threads = append(threads, thread)
	}
	// 最近列表只含十二项；有明确 Stop 的较旧会话同样需要核实。
	for id := range fresh {
		if _, listed := current[id]; listed {
			continue
		}
		if turns := localTurns[id]; len(turns) > 0 {
			threads = append(threads, Thread{ID: id, Turns: turns})
			continue
		}
		if thread, err := client.readTurns(ctx, threadPayload{ID: id}); err == nil {
			threads = append(threads, thread)
		}
	}
	for id := range client.cache {
		if _, exists := current[id]; !exists {
			delete(client.cache, id)
		}
	}
	return threads, nil
}

func (client *Client) readTurns(ctx context.Context, summary threadPayload) (Thread, error) {
	var turns struct {
		Data []turnPayload `json:"data"`
	}
	if err := client.session.Call(ctx, "thread/turns/list", map[string]any{
		"threadId":      summary.ID,
		"limit":         20,
		"itemsView":     "notLoaded",
		"sortDirection": "desc",
	}, &turns); err != nil {
		return Thread{}, err
	}
	summary.Turns = turns.Data
	return summary.project(), nil
}

type threadPayload struct {
	ID        string        `json:"id"`
	Name      *string       `json:"name"`
	Preview   string        `json:"preview"`
	UpdatedAt int64         `json:"updatedAt"`
	Turns     []turnPayload `json:"turns"`
}

type turnPayload struct {
	ID          string     `json:"id"`
	Status      TurnStatus `json:"status"`
	CompletedAt *int64     `json:"completedAt"`
}

// project 将 app-server wire payload 收敛为完成检测所需的最小领域投影。
func (payload threadPayload) project() Thread {
	name := ""
	if payload.Name != nil {
		name = *payload.Name
	}
	thread := Thread{
		ID:        payload.ID,
		Name:      name,
		Preview:   payload.Preview,
		UpdatedAt: payload.UpdatedAt,
		Turns:     make([]Turn, 0, len(payload.Turns)),
	}
	for _, payload := range payload.Turns {
		completedAt := int64(0)
		if payload.CompletedAt != nil {
			completedAt = *payload.CompletedAt
		}
		thread.Turns = append(thread.Turns, Turn{
			ID:          payload.ID,
			Status:      payload.Status,
			CompletedAt: completedAt,
		})
	}
	return thread
}
