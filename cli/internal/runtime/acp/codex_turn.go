package acp

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/LaLanMo/muxagent/cli/internal/domain"
)

type nativeItem struct {
	ID, Type, Text, Command, Status, AggregatedOutput, Tool, Query string
	Content                                                        []struct{ Type, Text string }
	Changes, Arguments, Result                                     json.RawMessage
}

type nativeTurn struct {
	ID, Status string
	Items      []nativeItem
	Error      *struct{ Message string }
}

type activeTurn struct {
	desktopDone chan struct{}
	interrupt   bool
	id          string
	done        chan nativeTurn
	streamed    map[string]bool
	usage       *domain.PromptUsage
}

func encode(v any) json.RawMessage { b, _ := json.Marshal(v); return b }

func chunk(id, text string) json.RawMessage {
	return encode(object{"messageId": id, "content": object{"type": "text", "text": text}})
}

func renderItem(client *Client, id string, it nativeItem, completed, includeText bool) {
	switch it.Type {
	case "agentMessage":
		if completed && includeText && it.Text != "" {
			client.handleAgentMessageChunk(id, chunk(it.ID, it.Text))
		}
	case "userMessage":
		if includeText && completed {
			for _, v := range it.Content {
				if v.Type == "text" {
					client.handleUserMessageChunk(id, chunk(it.ID, v.Text))
				}
			}
		}
	case "commandExecution", "fileChange", "mcpToolCall", "dynamicToolCall", "webSearch", "collabAgentToolCall":
		kind := map[string]string{"commandExecution": "execute", "fileChange": "edit", "webSearch": "search"}[it.Type]
		data := object{"toolCallId": it.ID, "title": first(it.Command, it.Tool, it.Query, it.Type), "kind": first(kind, "other"), "status": "pending"}
		if it.Command != "" {
			data["rawInput"] = object{"command": it.Command}
		} else if it.Arguments != nil {
			data["rawInput"] = it.Arguments
		} else if it.Changes != nil {
			data["rawInput"] = it.Changes
		}
		if completed {
			data["status"] = "completed"
			if it.Status == "failed" || it.Status == "declined" {
				data["status"] = "failed"
			}
			if it.AggregatedOutput != "" {
				data["rawOutput"] = it.AggregatedOutput
			} else if it.Result != nil {
				data["rawOutput"] = it.Result
			}
		}
		client.handleToolCallUpdate(id, encode(data))
	}
}

func turnParams(s codexSettings, id string, content []domain.ContentBlock) (object, error) {
	var input []object
	for _, b := range content {
		switch b.Type {
		case "text":
			input = append(input, object{"type": "text", "text": b.Text})
		case "image", "audio":
			input = append(input, object{"type": b.Type, "url": "data:" + b.MimeType + ";base64," + b.Data})
		default:
			return nil, fmt.Errorf("unsupported Codex input %q", b.Type)
		}
	}
	_, sandbox, approval := preset(s.mode)
	params := object{"threadId": id, "input": input, "sandboxPolicy": object{"type": sandbox}, "approvalPolicy": approval, "serviceTierForTurn": s.tier()}
	if s.model != "" {
		params["model"] = s.model
	}
	if s.effort != "" {
		params["effort"] = s.effort
	}
	return params, nil
}

func (c *Codex) Prompt(ctx context.Context, id string, content []domain.ContentBlock) (string, *domain.PromptUsage, error) {
	c.mu.Lock()
	s, ok := c.sessions[id]
	if !ok {
		c.mu.Unlock()
		return "", nil, errors.New("unknown session")
	}
	if c.turns[id] != nil {
		c.mu.Unlock()
		return "", nil, errors.New("turn already active")
	}
	params, err := turnParams(s, id, content)
	if err != nil {
		c.mu.Unlock()
		return "", nil, err
	}
	a := &activeTurn{done: make(chan nativeTurn, 1), streamed: map[string]bool{}}
	c.turns[id] = a
	c.mu.Unlock()
	defer func() { c.clearApprovals(id); c.mu.Lock(); delete(c.turns, id); c.mu.Unlock() }()
	c.clearSessionMsgState(id)
	if s.needsResume {
		sandbox, _, approval := preset(s.mode)
		resume := object{"threadId": id, "excludeTurns": true, "sandbox": sandbox, "approvalPolicy": approval}
		if s.cwd != "" {
			resume["cwd"] = s.cwd
		}
		if c.shared {
			resume = object{"threadId": id, "excludeTurns": true}
		}
		raw, err := c.transport.Call(ctx, "thread/resume", resume)
		if err != nil {
			return "", nil, err
		}
		var result threadResult
		if json.Unmarshal(raw, &result) != nil || result.Thread.ID != id {
			return "", nil, errors.New("unexpected resumed Codex thread")
		}
	}
	// Leave the app-server running, but release this thread when idle.
	defer func() {
		if c.shared {
			return
		}
		release, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		_, _ = c.transport.Call(release, "thread/unsubscribe", object{"threadId": id})
		c.mu.Lock()
		current := c.sessions[id]
		current.needsResume = true
		c.sessions[id] = current
		c.mu.Unlock()
	}()
	raw, err := c.transport.Call(ctx, "turn/start", params)
	if err != nil {
		return "", nil, err
	}
	var result struct{ Turn nativeTurn }
	if json.Unmarshal(raw, &result) != nil || result.Turn.ID == "" {
		return "", nil, errors.New("invalid turn/start response")
	}
	c.mu.Lock()
	a.id = result.Turn.ID
	interrupt := a.interrupt
	c.mu.Unlock()
	if interrupt {
		_ = c.Cancel(ctx, id)
	}
	for {
		select {
		case <-ctx.Done():
			cancelCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			_ = c.Cancel(cancelCtx, id)
			return "", nil, ctx.Err()
		case <-c.transport.done:
			return "", nil, errors.New("Codex disconnected during active turn")
		case t := <-a.done:
			if t.ID != result.Turn.ID {
				continue
			}
			c.mu.Lock()
			usage := a.usage
			c.mu.Unlock()
			if t.Error != nil {
				return "", usage, errors.New(t.Error.Message)
			}
			switch t.Status {
			case "completed":
				return "end_turn", usage, nil
			case "interrupted":
				return "cancelled", usage, nil
			default:
				return "", usage, fmt.Errorf("turn %s", t.Status)
			}
		}
	}
}

func (c *Codex) Cancel(ctx context.Context, id string) error {
	c.mu.Lock()
	t := c.turns[id]
	if t == nil {
		c.mu.Unlock()
		return errors.New("no active turn")
	}
	tid := t.id
	if tid == "" {
		t.interrupt = true
		c.mu.Unlock()
		return nil
	}
	c.mu.Unlock()
	_, err := c.transport.Call(ctx, "turn/interrupt", object{"threadId": id, "turnId": tid})
	return err
}

func (c *Codex) notification(n *Notification) {
	var e struct {
		ThreadID, TurnID, ItemID, Delta, RequestID string
		Thread                                     struct{ ID, CWD, Name, Preview string }
		Item                                       nativeItem
		Turn                                       nativeTurn
		TokenUsage                                 struct {
			Total              struct{ InputTokens, OutputTokens, CachedInputTokens, TotalTokens int64 }
			ModelContextWindow int64
		}
	}
	if json.Unmarshal(n.Params, &e) != nil {
		return
	}
	id := e.ThreadID
	if c.shared && n.Method == "muxagent/approvalResolved" {
		c.desktopReplied(e.RequestID)
		return
	}
	if c.shared && n.Method == "thread/started" && e.Thread.ID != "" {
		c.mu.Lock()
		c.desktopMeta[e.Thread.ID] = threadData{CWD: e.Thread.CWD, Name: first(e.Thread.Name, e.Thread.Preview)}
		c.mu.Unlock()
		return
	}
	if c.shared && n.Method == "turn/started" && id != "" && e.Turn.ID != "" {
		c.desktopStart(id, e.Turn.ID)
	}
	c.mu.Lock()
	t := c.turns[id]
	if t == nil || t.id != "" && first(e.TurnID, e.Turn.ID) != "" && t.id != first(e.TurnID, e.Turn.ID) {
		c.mu.Unlock()
		return
	}
	if n.Method == "turn/started" {
		t.id = e.Turn.ID
	}
	if n.Method == "thread/tokenUsage/updated" {
		u := e.TokenUsage.Total
		t.usage = &domain.PromptUsage{InputTokens: u.InputTokens, OutputTokens: u.OutputTokens, CachedReadTokens: u.CachedInputTokens, TotalTokens: u.TotalTokens}
	}
	c.mu.Unlock()
	switch n.Method {
	case "item/agentMessage/delta":
		t.streamed[e.ItemID] = true
		c.handleAgentMessageChunk(id, chunk(e.ItemID, e.Delta))
	case "item/started", "item/completed":
		if e.Item.Type == "userMessage" {
			if t.desktopDone != nil && n.Method == "item/completed" {
				for _, v := range e.Item.Content {
					if v.Type == "text" {
						c.handleUserInput(id, chunk(e.Item.ID, v.Text), true)
					}
				}
			}
		} else {
			renderItem(c.Client, id, e.Item, n.Method == "item/completed", !t.streamed[e.Item.ID])
		}
	case "turn/completed":
		if t.desktopDone != nil {
			c.desktopFinish(id, t, e.Turn)
			return
		}
		select {
		case t.done <- e.Turn:
		default:
		}
	case "thread/tokenUsage/updated":
		c.handleUsageUpdate(id, encode(object{"used": e.TokenUsage.Total.TotalTokens, "size": e.TokenUsage.ModelContextWindow}))
	}
}

func (c *Codex) request(req *IncomingMessage) {
	var v struct{ ThreadID, TurnID, ItemID, Command, Reason, CWD string }
	json.Unmarshal(req.Params, &v)
	c.mu.Lock()
	t := c.turns[v.ThreadID]
	active := t != nil && (t.id == "" || v.TurnID == t.id)
	c.mu.Unlock()
	switch req.Method {
	case "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
		if !active && !c.shared {
			_ = c.transport.Respond(req.ID, object{"decision": "decline"})
			return
		}
		kind := "execute"
		if req.Method == "item/fileChange/requestApproval" {
			kind = "edit"
		}
		req.Params = encode(object{"sessionId": v.ThreadID, "toolCall": object{"toolCallId": v.ItemID, "title": first(v.Command, v.Reason, "File change"), "kind": kind, "rawInput": object{"command": v.Command, "cwd": v.CWD, "reason": v.Reason}},
			"options": []object{{"optionId": "accept", "kind": "allow_once", "name": "Allow once"}, {"optionId": "decline", "kind": "reject_once", "name": "Deny"}}})
		c.handlePermissionRequest(req)
	default:
		_ = c.transport.send(object{"id": req.ID, "error": object{"code": -32601, "message": "unsupported Codex request"}})
	}
}

func (c *Codex) clearApprovals(id string) {
	c.permMu.Lock()
	defer c.permMu.Unlock()
	for k, v := range c.pendingPerm {
		if v.request.ACP != nil && v.request.ACP.SessionID == id {
			delete(c.pendingPerm, k)
		}
	}
}

func (c *Codex) ReplyPermission(ctx context.Context, id, request, option string) error {
	c.permMu.Lock()
	defer c.permMu.Unlock()
	v := c.pendingPerm[request]
	if v == nil || v.request.ACP == nil || v.request.ACP.SessionID != id || option != "accept" && option != "decline" {
		return errors.New("invalid approval")
	}
	delete(c.pendingPerm, request)
	return c.transport.Respond(v.rpcID, object{"decision": option})
}
