// Package codexappserver 管理共享的 Codex app-server 子进程和 JSON-RPC 通信。
package codexappserver

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os/exec"
	"sync"
)

const maxMessageSize = 32 * 1024 * 1024

// Session 由额度和活动监控共用；只在启动或替换进程时串行，两个请求可乱序返回。
type Session struct {
	mu         sync.Mutex
	executable string
	current    *connection
}

func NewSession(executable string) *Session { return &Session{executable: executable} }

type rpcRequest struct {
	ID     *uint64 `json:"id,omitempty"`
	Method string  `json:"method"`
	Params any     `json:"params"`
}

type reply struct {
	ID     *uint64         `json:"id"`
	Result json.RawMessage `json:"result"`
	Error  json.RawMessage `json:"error"`
}

type connection struct {
	cmd       *exec.Cmd
	stdin     io.WriteCloser
	outgoing  chan rpcRequest
	ready     chan struct{}
	done      chan struct{}
	closeOnce sync.Once
	err       error // 在关闭 done 前写入，此后只读。
	users     int   // 由 Session.mu 保护，包括等待握手的调用方。

	mu      sync.Mutex
	nextID  uint64
	pending map[uint64]chan reply
}

func (s *Session) acquire() (*connection, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.current != nil {
		select {
		case <-s.current.done:
			s.current.stop(io.EOF)
		default:
			s.current.users++
			return s.current, nil
		}
	}
	if s.executable == "" {
		return nil, errors.New("codex executable not found")
	}
	cmd := exec.Command(s.executable, "app-server", "--stdio")
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		stdin.Close()
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		stdin.Close()
		stdout.Close()
		return nil, err
	}
	c := &connection{
		cmd: cmd, stdin: stdin, users: 1,
		ready: make(chan struct{}), done: make(chan struct{}),
		outgoing: make(chan rpcRequest), pending: make(map[uint64]chan reply),
	}
	s.current = c
	go c.read(stdout)
	go c.write()
	go c.initialize()
	return c, nil
}

func (s *Session) Call(ctx context.Context, method string, params any, result any) (err error) {
	if err := ctx.Err(); err != nil {
		return err
	}
	c, err := s.acquire()
	if err != nil {
		return err
	}
	defer func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		c.users--
		// 独占故障连接时回收并在下次重连；单个查询失败不能中断另一个在途查询。
		if err != nil && s.current == c && c.users == 0 {
			c.stop(err)
			s.current = nil
		}
	}()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-c.done:
		return c.err
	case <-c.ready:
		return c.request(ctx, method, params, result)
	}
}

func (s *Session) Close() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.current != nil {
		s.current.stop(io.EOF)
		s.current = nil
	}
}

func (c *connection) initialize() {
	err := c.request(context.Background(), "initialize", map[string]any{
		"clientInfo":   map[string]any{"name": "junimo", "title": "Junimo", "version": "0.2.0"},
		"capabilities": map[string]any{"experimentalApi": true},
	}, nil)
	if err != nil {
		c.stop(err)
		return
	}
	select {
	case c.outgoing <- rpcRequest{Method: "initialized", Params: struct{}{}}:
		close(c.ready)
	case <-c.done:
	}
}

func (c *connection) request(ctx context.Context, method string, params any, result any) error {
	response := make(chan reply, 1)
	c.mu.Lock()
	id := c.nextID
	c.nextID++
	c.pending[id] = response
	c.mu.Unlock()
	defer func() {
		c.mu.Lock()
		delete(c.pending, id)
		c.mu.Unlock()
	}()
	select {
	case c.outgoing <- rpcRequest{ID: &id, Method: method, Params: params}:
	case <-ctx.Done():
		return ctx.Err()
	case <-c.done:
		return c.err
	}
	select {
	case <-ctx.Done():
		return ctx.Err()
	case message := <-response:
		return message.decode(result)
	case <-c.done:
		// 子进程写完最后一个响应后可能立即关闭输出。
		select {
		case message := <-response:
			return message.decode(result)
		default:
			return c.err
		}
	}
}

func (r reply) decode(result any) error {
	if len(r.Error) > 0 && string(r.Error) != "null" {
		var rpcError struct {
			Message string `json:"message"`
		}
		if json.Unmarshal(r.Error, &rpcError) == nil && rpcError.Message != "" {
			return errors.New(rpcError.Message)
		}
		return fmt.Errorf("codex app-server error: %s", r.Error)
	}
	if result == nil {
		return nil
	}
	return json.Unmarshal(r.Result, result)
}

// 单独写入管道，子进程暂停读 stdin 时，读取响应、取消调用和关闭连接仍可继续。
func (c *connection) write() {
	encoder := json.NewEncoder(c.stdin)
	for {
		select {
		case <-c.done:
			return
		case request := <-c.outgoing:
			if err := encoder.Encode(request); err != nil {
				c.stop(err)
				return
			}
		}
	}
}

func (c *connection) read(stdout io.Reader) {
	scanner := bufio.NewScanner(stdout)
	scanner.Buffer(make([]byte, 64*1024), maxMessageSize)
	for scanner.Scan() {
		var message reply
		if json.Unmarshal(scanner.Bytes(), &message) != nil || message.ID == nil {
			continue
		}
		c.mu.Lock()
		if ch := c.pending[*message.ID]; ch != nil {
			ch <- message
			delete(c.pending, *message.ID)
		}
		c.mu.Unlock()
	}
	if err := scanner.Err(); err != nil {
		c.stop(err)
	} else {
		c.stop(io.EOF)
	}
}

func (c *connection) stop(err error) {
	c.closeOnce.Do(func() {
		c.err = err
		close(c.done)
		_ = c.cmd.Process.Kill()
		_ = c.stdin.Close()
		_ = c.cmd.Wait()
	})
}
