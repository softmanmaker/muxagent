package acp

import (
	"context"
	"encoding/json"
	"errors"
	"slices"
	"time"

	"github.com/LaLanMo/muxagent/cli/internal/appwire"
)

func (c *Codex) desktopLoaded(ctx context.Context, id string) (bool, error) {
	params := object{}
	for {
		raw, err := c.transport.Call(ctx, "thread/loaded/list", params)
		if err != nil {
			return false, err
		}
		var page struct {
			Data       []string
			NextCursor string
		}
		if err := json.Unmarshal(raw, &page); err != nil {
			return false, err
		}
		if slices.Contains(page.Data, id) {
			return true, nil
		}
		if page.NextCursor == "" {
			return false, nil
		}
		if page.NextCursor == params["cursor"] {
			return false, errors.New("repeated Codex loaded thread cursor")
		}
		params["cursor"] = page.NextCursor
	}
}

func (c *Codex) desktopStatus(id string, status appwire.SessionStatus) {
	now := time.Now()
	c.mu.Lock()
	meta := c.desktopMeta[id]
	cwd := first(c.sessions[id].cwd, meta.CWD)
	c.mu.Unlock()
	c.emit(appwire.Event{Type: appwire.EventSessionStatus, SessionID: id, At: now, SessionInfo: &appwire.SessionStatusEvent{App: appwire.SessionStatusEventApp{ID: id, Status: status, Runtime: "codex", CWD: cwd, Title: meta.Name, CreatedAt: meta.creationTime(), UpdatedAt: now}}})
}

func (c *Codex) desktopStart(id, turn string) {
	c.mu.Lock()
	if c.turns[id] != nil {
		c.mu.Unlock()
		return
	}
	c.turns[id] = &activeTurn{id: turn, desktopDone: make(chan struct{}), streamed: map[string]bool{}}
	c.mu.Unlock()
	c.clearSessionMsgState(id)
	c.desktopStatus(id, "running")
}

func (c *Codex) desktopFinish(id string, t *activeTurn, turn nativeTurn) {
	c.clearApprovals(id)
	now := time.Now()
	if turn.Error != nil || turn.Status == "failed" {
		message := "Codex turn failed"
		if turn.Error != nil {
			message = turn.Error.Message
		}
		c.emit(appwire.Event{Type: appwire.EventRunFailed, SessionID: id, At: now, RunFailed: &appwire.RunFailedEvent{App: appwire.RunFailedEventApp{Error: appwire.SessionError{Code: "prompt_error", Message: message}}}})
		c.desktopStatus(id, "error")
	} else {
		reason := "end_turn"
		if turn.Status == "interrupted" {
			reason = "cancelled"
		}
		c.emit(appwire.Event{Type: appwire.EventRunFinished, SessionID: id, At: now, NotificationAnchor: c.CompletionAnchor(id), RunFinished: &appwire.RunFinishedEvent{App: appwire.RunFinishedEventApp{StopReason: reason}}})
		c.desktopStatus(id, "idle")
	}
	c.mu.Lock()
	delete(c.turns, id)
	close(t.desktopDone)
	c.mu.Unlock()
}

// Wait for the exact desktop turn. A later turn must never inherit a
// previous interrupt request.
func (c *Codex) WaitDesktop(ctx context.Context, id string, interrupt bool) error {
	for {
		c.mu.Lock()
		t := c.turns[id]
		if t == nil || t.desktopDone == nil {
			c.mu.Unlock()
			return nil
		}
		done, tid := t.desktopDone, t.id
		c.mu.Unlock()
		if interrupt {
			_, err := c.transport.Call(ctx, "turn/interrupt", object{"threadId": id, "turnId": tid})
			if err != nil {
				select {
				case <-done:
				default:
					return err
				}
			}
			interrupt = false
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-done:
		case <-c.transport.done:
			return errors.New("desktop disconnected while waiting for turn")
		}
	}
}

func (c *Codex) desktopReplied(request string) {
	c.permMu.Lock()
	v := c.pendingPerm[request]
	delete(c.pendingPerm, request)
	c.permMu.Unlock()
	if v == nil || v.request.ACP == nil {
		return
	}
	id := v.request.ACP.SessionID
	c.emit(appwire.Event{Type: appwire.EventApprovalReplied, SessionID: id, At: time.Now(), Approval: &appwire.ApprovalRequest{App: appwire.ApprovalApp{RequestID: request}}})
	c.desktopStatus(id, "running")
}
