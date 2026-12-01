// Package antigravity joins the desktop app's local task state with its Stop events.
package antigravity

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"junimo/backend/internal/processwatch"
	"junimo/backend/internal/quota"
)

const idle = "CASCADE_RUN_STATUS_IDLE"
const running = "CASCADE_RUN_STATUS_RUNNING"
const completionFreshness = 30 * time.Second
const markerRetention = 24 * time.Hour

type task struct {
	Conversation  string `json:"conversation_id"`
	Title         string `json:"title"`
	Status        string `json:"status"`
	Background    int    `json:"not_fully_idle"`
	Killed        int    `json:"killed"`
	InputMillis   int64  `json:"input_ms"`
	UpdatedMillis int64  `json:"updated_ms"`
	InputStep     int    `json:"last_user_input_step_index"`
}

func (t task) eventID() string {
	data, _ := json.Marshal([]any{t.Conversation, t.InputMillis, t.InputStep})
	digest := sha256.Sum256(data)
	return hex.EncodeToString(digest[:])
}

type Event struct {
	ID          string `json:"id"`
	Title       string `json:"title"`
	StoppedAt   int64  `json:"stoppedAt"`
	NotifyUntil int64  `json:"notifyUntil"`
}
type Snapshot struct {
	IsAppRunning       *bool               `json:"isAppRunning"`
	WeeklyQuota        *quota.Snapshot     `json:"weeklyQuota,omitempty"`
	IsWorking          *bool               `json:"isWorking"`
	Events             []Event             `json:"events,omitempty"`
	WorkingObservation *WorkingObservation `json:"workingObservation,omitempty"`
}

type WorkingObservation struct {
	ObservedAtMillis       int64 `json:"observedAtMillis"`
	InputAtMillis          int64 `json:"inputAtMillis,omitempty"`
	SummaryUpdatedAtMillis int64 `json:"summaryUpdatedAtMillis,omitempty"`
}

type Source struct{ db, events string }

func DesktopSource(home string) Source {
	return Source{
		db:     filepath.Join(home, ".gemini", "antigravity", "conversation_summaries.db"),
		events: filepath.Join(home, "Library", "Application Support", "Junimo", "antigravity-events"),
	}
}

type fileStamp struct {
	Size     int64
	Modified time.Time
}
type dbStamp struct{ DB, WAL fileStamp }

func stamp(path string) fileStamp {
	info, err := os.Stat(path)
	if err != nil {
		return fileStamp{}
	}
	return fileStamp{info.Size(), info.ModTime()}
}
func (s Source) version() dbStamp { return dbStamp{stamp(s.db), stamp(s.db + "-wal")} }

func (s Source) tasks(ctx context.Context, version dbStamp) ([]task, error) {
	if version.DB.Modified.IsZero() {
		return nil, os.ErrNotExist
	}
	uri := url.URL{Scheme: "file", Path: s.db, RawQuery: "mode=ro"}
	// When the writer has closed and removed its WAL, avoid creating auxiliary
	// files in Antigravity's directory. Reject a racing change below.
	if version.WAL.Modified.IsZero() {
		uri.RawQuery += "&immutable=1"
	}
	const query = "SELECT conversation_id,title,status,not_fully_idle,killed,CAST((julianday(last_user_input_time)-2440587.5)*86400000 AS INTEGER) AS input_ms,CAST(ROUND((julianday(last_modified_time)-2440587.5)*86400000) AS INTEGER) AS updated_ms,last_user_input_step_index FROM conversation_summaries WHERE nesting_depth=0 AND parent_conversation_id=''"
	out, err := exec.CommandContext(ctx, "/usr/bin/sqlite3", "-init", "/dev/null", "-batch", "-readonly", "-json", "-cmd", ".timeout 250", uri.String(), query).Output()
	if err != nil {
		return nil, err
	}
	if version.WAL.Modified.IsZero() && s.version() != version {
		return nil, errors.New("summary changed during read")
	}
	var rows []task
	if len(out) > 0 {
		err = json.Unmarshal(out, &rows)
	}
	return rows, err
}

type stopEvent struct {
	Conversation string `json:"conversationId"`
	Reason       string `json:"terminationReason"`
	Error        string `json:"error"`
	FullyIdle    bool   `json:"fullyIdle"`
	Artifacts    string `json:"artifactDirectoryPath"`
}

// RecordStop records the last Stop for a conversation without waiting for the
// desktop to commit its summary. File names contain no prompts or titles.
func (s Source) RecordStop(input io.Reader) error {
	var stop stopEvent
	if err := json.NewDecoder(io.LimitReader(input, 4<<20)).Decode(&stop); err != nil {
		return err
	}
	if stop.Conversation == "" {
		return nil
	}
	if stop.Artifacts != "" {
		// The global hooks file is shared by the desktop, CLI and IDE.
		root := filepath.Dir(s.db)
		artifacts := strings.Replace(stop.Artifacts, "~/.gemini/antigravity/", root+"/", 1)
		if filepath.Clean(artifacts) != filepath.Join(root, "brain", stop.Conversation) {
			return nil
		}
	}
	marker := filepath.Join(s.events, conversationKey(stop.Conversation))
	if !stop.FullyIdle || stop.Error != "" || (stop.Reason != "NO_TOOL_CALL" && stop.Reason != "model_stop") {
		err := os.Remove(marker)
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	if err := os.MkdirAll(s.events, 0700); err != nil {
		return err
	}
	payload := s.markerFor(stop.Conversation)
	f, err := os.CreateTemp(s.events, ".stop-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	writeErr := json.NewEncoder(f).Encode(payload)
	if err := errors.Join(writeErr, f.Close()); err != nil {
		return err
	}
	return os.Rename(f.Name(), marker)
}

func conversationKey(id string) string {
	sum := sha256.Sum256([]byte(id))
	return hex.EncodeToString(sum[:])
}

type idleObservation struct {
	id    string
	since time.Time
}

type matchedStop struct {
	when      time.Time
	stoppedAt time.Time
	id        string
}

type Monitor struct {
	idleTurns       map[string]idleObservation
	matched         map[string]matchedStop
	source          Source
	started         time.Time
	watcher         *processwatch.Watcher
	version         dbStamp
	tasks           []task
	loaded          bool
	mu              sync.RWMutex
	snapshot        Snapshot
	onChange        func()
	onRunningChange func(bool)
	hasNotifiedRun  bool
	lastNotifiedRun bool
}

func NewMonitor(source Source) *Monitor {
	return &Monitor{
		source:    source,
		idleTurns: make(map[string]idleObservation),
		matched:   make(map[string]matchedStop),
		started:   time.Now(),
		watcher:   processwatch.New("Antigravity"),
	}
}

func (m *Monitor) SetOnChange(fn func()) {
	m.mu.Lock()
	m.onChange = fn
	m.mu.Unlock()
}

func (m *Monitor) SetOnRunningChange(fn func(bool)) {
	m.mu.Lock()
	m.onRunningChange = fn
	m.mu.Unlock()
}

func (m *Monitor) Snapshot() Snapshot {
	m.mu.RLock()
	defer m.mu.RUnlock()
	return m.snapshot
}

func (m *Monitor) refresh(ctx context.Context, now time.Time) {
	version := m.source.version()
	dbChanged := m.version != version
	snapshot := Snapshot{IsAppRunning: m.watcher.IsRunning(ctx, now, dbChanged)}
	if dbChanged || (!m.loaded && !version.DB.Modified.IsZero()) {
		rows, err := m.source.tasks(ctx, version)
		m.tasks, m.version, m.loaded = rows, version, err == nil
		if err == nil {
			idleTurns := make(map[string]idleObservation)
			for _, row := range rows {
				if row.Status != idle || row.Background != 0 || row.Killed != 0 {
					continue
				}
				observed := m.idleTurns[row.Conversation]
				if id := row.eventID(); observed.id != id {
					observed = idleObservation{id, now}
				}
				idleTurns[row.Conversation] = observed
			}
			m.idleTurns = idleTurns
		}
	}
	if m.loaded {
		snapshot.IsWorking = workingState(m.tasks, snapshot.IsAppRunning)
	}
	snapshot.Events = m.recentCompletions(now)
	m.mu.Lock()
	snapshot.WorkingObservation = m.snapshot.WorkingObservation
	if !boolPtrEqual(m.snapshot.IsWorking, snapshot.IsWorking) {
		observation := WorkingObservation{ObservedAtMillis: time.Now().UnixMilli()}
		if snapshot.IsWorking != nil && *snapshot.IsWorking {
			for _, row := range m.tasks {
				if row.isWorking() && row.UpdatedMillis > observation.SummaryUpdatedAtMillis {
					observation.InputAtMillis = row.InputMillis
					observation.SummaryUpdatedAtMillis = row.UpdatedMillis
				}
			}
		}
		snapshot.WorkingObservation = &observation
		log.Printf("Antigravity working state: running=%t known=%t observed_ms=%d input_ms=%d summary_updated_ms=%d",
			snapshot.IsWorking != nil && *snapshot.IsWorking, snapshot.IsWorking != nil,
			observation.ObservedAtMillis, observation.InputAtMillis, observation.SummaryUpdatedAtMillis)
	}
	changed := !antigravitySnapshotsEqual(m.snapshot, snapshot)
	m.snapshot = snapshot
	onChange := m.onChange
	onRunning := m.onRunningChange
	runningNow := snapshot.IsAppRunning != nil && *snapshot.IsAppRunning
	runningChanged := !m.hasNotifiedRun || m.lastNotifiedRun != runningNow
	m.hasNotifiedRun = true
	m.lastNotifiedRun = runningNow
	m.mu.Unlock()
	if runningChanged && onRunning != nil {
		onRunning(runningNow)
	}
	if changed && onChange != nil {
		onChange()
	}
}

func antigravitySnapshotsEqual(a, b Snapshot) bool {
	if !boolPtrEqual(a.IsAppRunning, b.IsAppRunning) || !boolPtrEqual(a.IsWorking, b.IsWorking) {
		return false
	}
	if len(a.Events) != len(b.Events) {
		return false
	}
	for i := range a.Events {
		if a.Events[i] != b.Events[i] {
			return false
		}
	}
	return true
}

func boolPtrEqual(a, b *bool) bool {
	if a == nil || b == nil {
		return a == b
	}
	return *a == *b
}

func (t task) isWorking() bool {
	return t.Killed == 0 && (t.Status == running || t.Background != 0)
}

func workingState(tasks []task, appRunning *bool) *bool {
	known := true
	for _, row := range tasks {
		if row.Killed != 0 {
			continue
		}
		if row.isWorking() {
			return appRunning
		}
		if row.Status != idle {
			known = false
		}
	}
	if !known {
		return nil
	}
	return new(false)
}

func (m *Monitor) recentCompletions(now time.Time) []Event {
	entries, _ := os.ReadDir(m.source.events)
	recent := make(map[string]time.Time)
	for _, entry := range entries {
		if len(entry.Name()) != 64 || !entry.Type().IsRegular() {
			continue
		}
		info, err := entry.Info()
		if err != nil {
			continue
		}
		when := info.ModTime()
		if now.Sub(when) > markerRetention {
			os.Remove(filepath.Join(m.source.events, entry.Name()))
		} else if !when.Before(m.started) && !when.After(now) && now.Sub(when) < completionFreshness {
			recent[entry.Name()] = when
		}
	}
	for key, match := range m.matched {
		if now.Sub(match.stoppedAt) > markerRetention {
			delete(m.matched, key)
		}
	}
	if len(recent) == 0 {
		return nil
	}
	var events []Event
	for _, row := range m.tasks {
		observed, idle := m.idleTurns[row.Conversation]
		if !idle {
			continue
		}
		key := conversationKey(row.Conversation)
		when, ok := recent[key]
		if !ok || row.InputMillis <= 0 || when.UnixMilli() < row.InputMillis {
			continue
		}
		match := m.matched[key]
		if !when.Equal(match.when) {
			marker, ok := readStopMarker(filepath.Join(m.source.events, key), when)
			if !ok {
				continue
			}
			if marker.InputStep != nil {
				if *marker.InputStep != row.InputStep {
					continue
				}
			} else if observed.since.Before(when) && match.id != observed.id {
				// 旧标记没有轮次号，需要等摘要在 Stop 之后进入空闲。
				continue
			}
			if match.id != observed.id {
				match = matchedStop{id: observed.id, stoppedAt: when}
			}
			match.when = when
			m.matched[key] = match
		}
		deadline := match.stoppedAt.Add(completionFreshness)
		if match.id == observed.id && now.Before(deadline) {
			events = append(events, Event{
				ID: match.id, Title: row.Title, StoppedAt: match.stoppedAt.Unix(), NotifyUntil: deadline.Unix(),
			})
		}
	}
	sort.Slice(events, func(i, j int) bool {
		if events[i].StoppedAt == events[j].StoppedAt {
			return events[i].ID < events[j].ID
		}
		return events[i].StoppedAt < events[j].StoppedAt
	})
	return events
}

func (m *Monitor) Run(ctx context.Context) {
	ticker := time.NewTicker(2 * time.Second)
	defer ticker.Stop()
	for {
		readCtx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
		m.refresh(readCtx, time.Now())
		cancel()
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}
