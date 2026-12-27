package codexactivity

import (
	"context"
	"os"
	"sync"
	"time"

	"junimo/backend/internal/codexappserver"
)

const recentThreadLimit = 12

// Client 通过一个长生命周期 Codex app-server 读取最近会话的持久化 turn 状态。
type Client struct {
	mu              sync.Mutex
	session         *codexappserver.Session
	cache           map[string]Thread
	nextRepair      time.Time
	retryIndexAfter time.Time
	lastWriters     map[string][]Turn
	desktopWork     *workRoutes
	workingMu       sync.Mutex
	workingCache    workingCache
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
	client.workingMu.Lock()
	localTurns := client.workingCache.turns // 每次采样替换整张只读表。
	client.workingMu.Unlock()
	// 即使漏收 Stop，活跃轮次结束或写入进程退出也应立即校准，不能等到下一分钟。
	repair := len(fresh) > 0
	for id, before := range client.lastWriters {
		after := localTurns[id]
		if len(before) > 0 && before[0].Status == TurnStatusInProgress &&
			(len(after) == 0 || after[0].Status != TurnStatusInProgress || after[0].ID != before[0].ID) {
			repair = true
			break
		}
	}
	listed, err := client.listThreads(ctx, repair)
	if err != nil {
		return nil, err
	}
	threads := make([]Thread, 0, len(listed))
	current := make(map[string]struct{}, len(listed))
	for _, summary := range listed {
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
	client.lastWriters = localTurns
	return threads, nil
}

// 平时只读索引。启动、收到 Stop 和每分钟的校准仍允许 Codex 从会话文件修复索引。
// 调用方持有 client.mu，列表查询策略不影响后续的活跃写入者检查和轮次确认。
func (client *Client) listThreads(ctx context.Context, repair bool) ([]threadPayload, error) {
	params := map[string]any{"limit": recentThreadLimit, "sortKey": "updated_at", "sortDirection": "desc"}
	var listed struct {
		Data []threadPayload `json:"data"`
	}
	now := time.Now()
	indexed := !repair && !now.Before(client.retryIndexAfter) && now.Before(client.nextRepair)
	if indexed {
		params["useStateDbOnly"] = true
		err := client.session.Call(ctx, "thread/list", params, &listed)
		if err == nil && len(listed.Data) > 0 {
			return listed.Data, nil
		}
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		// 兼容拒绝新参数的旧版本；索引暂时为空时也用普通查询复核。
		delete(params, "useStateDbOnly")
		listed.Data = nil
		if err != nil {
			client.retryIndexAfter = now.Add(5 * time.Minute)
		}
	}
	if err := client.session.Call(ctx, "thread/list", params, &listed); err != nil {
		return nil, err
	}
	client.nextRepair = time.Now().Add(time.Minute)
	return listed.Data, nil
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
