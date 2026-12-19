package relayws

import (
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"
)

const notificationGrace = 1500 * time.Millisecond

// Only the UUID is encrypted here, never the event or its type. The same
// opaque reference travels inside the event, including after a key change.
func (c *Client) SealNotification(id string) string {
	s := c.currentActiveSession()
	if s == nil {
		return ""
	}
	nonce, ciphertext, err := s.encrypt("notify", "", []byte(id))
	if err != nil {
		return ""
	}
	return nonce + "." + ciphertext
}

type notificationFrame struct {
	Type       string `json:"type"`
	Event      string `json:"event"`
	Nonce      string `json:"nonce"`
	Ciphertext string `json:"ciphertext"`
}

type pendingNotification struct {
	session *Session
	timer   *time.Timer
}

type notificationDispatcher struct {
	mu      sync.Mutex
	pending map[string]pendingNotification
	jobs    chan notificationFrame
	done    chan struct{}
}

func (c *Client) writeRelay(conn *websocket.Conn, v any) error {
	c.relayWriteMu.Lock()
	defer c.relayWriteMu.Unlock()
	return writeJSONTo(conn, v)
}

// Each control connection owns one bounded, best-effort queue. A direct
// write never waits for an acknowledgement, a relay write or a retry.
func (c *Client) startNotifications(conn *websocket.Conn) func() {
	d := &notificationDispatcher{pending: make(map[string]pendingNotification), jobs: make(chan notificationFrame, 32), done: make(chan struct{})}
	c.stateMu.Lock()
	if c.conn == conn {
		c.notifications = d
	}
	c.stateMu.Unlock()
	go func() {
		for {
			select {
			case <-d.done:
				return
			case frame := <-d.jobs:
				c.relayWriteMu.Lock()
				c.stateMu.RLock()
				valid := c.conn == conn && c.notifications == d
				c.stateMu.RUnlock()
				if valid {
					_ = writeJSONTo(conn, frame)
				}
				c.relayWriteMu.Unlock()
			}
		}
	}()
	return func() {
		c.stateMu.Lock()
		if c.notifications == d {
			c.notifications = nil
		}
		c.stateMu.Unlock()
		d.mu.Lock()
		for _, entry := range d.pending {
			entry.timer.Stop()
		}
		d.pending = nil
		close(d.done)
		d.mu.Unlock()
	}
}

func (c *Client) enqueueNotification(session *Session, id, ref, event string) {
	nonce, data, ok := strings.Cut(ref, ".")
	if !ok || id == "" {
		return
	}
	c.stateMu.RLock()
	d := c.notifications
	current := c.activeSession == session
	c.stateMu.RUnlock()
	if d == nil || !current {
		return
	}
	frame := notificationFrame{Type: "notify", Event: event, Nonce: nonce, Ciphertext: data}
	d.mu.Lock()
	defer d.mu.Unlock()
	if _, exists := d.pending[id]; exists || d.pending == nil || len(d.pending) >= 64 {
		return
	}
	delay := time.Duration(0)
	if session.peer().path() != "" {
		delay = notificationGrace
	}
	timer := time.AfterFunc(delay, func() {
		d.mu.Lock()
		defer d.mu.Unlock()
		if _, exists := d.pending[id]; !exists {
			return
		}
		delete(d.pending, id)
		select {
		case d.jobs <- frame:
		default:
		}
	})
	d.pending[id] = pendingNotification{session: session, timer: timer}
}

func (c *Client) acknowledgeNotification(session *Session, id string) {
	c.stateMu.RLock()
	d := c.notifications
	c.stateMu.RUnlock()
	if d == nil {
		return
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if job, ok := d.pending[id]; ok && job.session == session {
		job.timer.Stop()
		delete(d.pending, id)
	}
}
