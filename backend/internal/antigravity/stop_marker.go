package antigravity

import (
	"bufio"
	"bytes"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"time"
)

// 只将用户输入的步骤号写入标记，摘要随后落盘时用它核对所属轮次。
type stopMarker struct {
	InputStep *int `json:"inputStep,omitempty"`
}

func (s Source) markerFor(conversation string) stopMarker {
	if filepath.Base(conversation) != conversation || conversation == "." || conversation == ".." {
		return stopMarker{}
	}
	path := filepath.Join(filepath.Dir(s.db), "brain", conversation, ".system_generated", "logs", "transcript.jsonl")
	f, err := os.Open(path)
	if err != nil {
		return stopMarker{}
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() {
		return stopMarker{}
	}
	// 通常最新一轮就在末尾。固定读取快照长度，避免并发追加把下一轮算到本次 Stop。
	for window := int64(64 << 10); ; window *= 2 {
		start := max(int64(0), info.Size()-window)
		reader := bufio.NewReader(io.NewSectionReader(f, start, info.Size()-start))
		if start > 0 {
			for {
				_, err := reader.ReadSlice('\n')
				if err != bufio.ErrBufferFull {
					break
				}
			}
		}
		marker := lastInputStep(reader)
		if marker.InputStep != nil || start == 0 {
			return marker
		}
	}
}

func lastInputStep(reader *bufio.Reader) stopMarker {
	var marker stopMarker
	for {
		line, err := reader.ReadBytes('\n')
		if bytes.Contains(line, []byte(`"USER_INPUT"`)) {
			var step struct {
				Type  string `json:"type"`
				Index *int   `json:"step_index"`
			}
			if json.Unmarshal(line, &step) == nil && step.Type == "USER_INPUT" {
				marker.InputStep = step.Index
			}
		}
		if err == io.EOF {
			return marker
		}
		if err != nil {
			return stopMarker{}
		}
	}
}

func readStopMarker(path string, when time.Time) (stopMarker, bool) {
	f, err := os.Open(path)
	if err != nil {
		return stopMarker{}, false
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.ModTime().Equal(when) {
		return stopMarker{}, false
	}
	raw, err := io.ReadAll(io.LimitReader(f, 256))
	if err != nil {
		return stopMarker{}, false
	}
	if len(raw) == 1 && raw[0] == 1 {
		return stopMarker{}, true
	}
	var marker stopMarker
	err = json.Unmarshal(raw, &marker)
	return marker, err == nil
}
