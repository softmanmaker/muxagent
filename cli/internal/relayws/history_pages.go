package relayws

import (
	"bytes"
	"compress/gzip"
	"encoding/json"
	"sync"
	"time"

	"github.com/LaLanMo/muxagent/cli/internal/appwire"
	"github.com/google/uuid"
)

// Pages belong to one authenticated connection. Freeze a single replay so
// turns arriving mid-transfer cannot shift event boundaries or be lost.
const historyPageBytes = 512 << 10

type historyPage struct {
	Token  string `json:"token"`
	Offset int    `json:"offset"`
	Total  int    `json:"total"`
	Data   []byte `json:"data"`
}
type historyPages struct {
	mu    sync.Mutex
	token string
	data  []byte
	next  int
	timer *time.Timer
}

func (h *historyPages) start(load appwire.SessionLoadResult) (any, string) {
	raw, err := json.Marshal(load)
	if err != nil {
		return nil, err.Error()
	}
	if len(raw) <= replayBudget-256 {
		return json.RawMessage(raw), ""
	}
	var buf bytes.Buffer
	w, _ := gzip.NewWriterLevel(&buf, gzip.BestSpeed)
	if _, err = w.Write(raw); err != nil {
		return nil, err.Error()
	}
	if err = w.Close(); err != nil {
		return nil, err.Error()
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.timer != nil {
		h.timer.Stop()
	}
	h.token = uuid.NewString()
	h.data = buf.Bytes()
	h.next = 0
	return h.takeLocked(), ""
}

func (h *historyPages) read(params json.RawMessage) (any, string) {
	var p struct {
		Token  string
		Offset int
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if json.Unmarshal(params, &p) != nil || h.data == nil || p.Token != h.token || p.Offset != h.next {
		return nil, "history transfer expired or out of order; reload session"
	}
	return h.takeLocked(), ""
}

func (h *historyPages) takeLocked() historyPage {
	end := min(h.next+historyPageBytes, len(h.data))
	page := historyPage{h.token, h.next, len(h.data), h.data[h.next:end]}
	h.next = end
	if h.timer != nil {
		h.timer.Stop()
	}
	if end == len(h.data) {
		h.data = nil
		h.timer = nil
	} else {
		token := h.token
		h.timer = time.AfterFunc(2*time.Minute, func() {
			h.mu.Lock()
			defer h.mu.Unlock()
			if h.token == token && h.next == end {
				h.data = nil
			}
		})
	}
	return page
}
