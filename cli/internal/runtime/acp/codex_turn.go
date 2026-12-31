package acp

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/LaLanMo/muxagent/cli/internal/appwire"
	"github.com/LaLanMo/muxagent/cli/internal/domain"
	"github.com/google/uuid"
)

type nativeItem struct {
	Questions []struct {
		Title   string   `json:"title"`
		Options []string `json:"options"`
	}

	ID, ClientID, Type, Text, Command, Status, AggregatedOutput, Tool, Query string
	Content                                                                  []struct{ Type, Text string }
	Changes, Arguments, Result                                               json.RawMessage
}

func (it nativeItem) userText() string {
	var parts []string
	for _, v := range it.Content {
		switch v.Type {
		case "text", "input_text", "inputText":
			parts = append(parts, v.Text)
		case "image", "localImage":
			parts = append(parts, "[image]")
		}
	}
	return strings.Join(parts, "\n")
}

type nativeTurn struct {
	ID, Status string
	Items      []nativeItem
	Error      *struct{ Message string }
}

type activeTurn struct {
	userMu        sync.Mutex
	desktopDone   chan struct{}
	seenUsers     map[string]bool
	pendingSteers map[string][]string
	mobileInput   bool
	interrupt     bool
	id            string
	done          chan nativeTurn
	streamed      map[string]bool
	usage         *domain.PromptUsage
}

func encode(v any) json.RawMessage { b, _ := json.Marshal(v); return b }

func chunk(id, text string) json.RawMessage {
	return encode(object{"messageId": id, "content": object{"type": "text", "text": text}})
}

func renderItem(client *Client, id string, it nativeItem, completed, includeText bool) {
	switch it.Type {
	case "agentMessage":
		if completed && len(it.Questions) > 0 {
			client.emit(messagePartEvent(appwire.EventMessageDelta, id, nil, appwire.MessagePartEventApp{Role: appwire.MessageRoleAgent, MessageID: it.ID, PartID: it.ID + "/questions", PartType: "questions", Delta: string(encode(it.Questions))}))
			return
		}
		if completed && includeText && it.Text != "" {
			client.handleAgentMessageChunk(id, chunk(it.ID, it.Text))
		}
	case "userMessage", "steeringUserMessage":
		if includeText && completed {
			client.handleUserMessageChunk(id, chunk(it.ID, it.userText()))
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

func turnInput(content []domain.ContentBlock) ([]object, error) {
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
	return input, nil
}

func turnParams(s codexSettings, id string, content []domain.ContentBlock) (object, error) {
	input, err := turnInput(content)
	if err != nil {
		return nil, err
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

// Unsubscribe can return before Codex finishes closing the previous thread.
// Retry only the rejected resume, never replay turn/start or the user's input.
func (c *Codex) resumeThread(ctx context.Context, params object) (json.RawMessage, error) {
	delay := 50 * time.Millisecond
	for attempt := 0; ; attempt++ {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		raw, err := c.transport.Call(ctx, "thread/resume", params)
		var rpcErr *RPCError
		if attempt >= 32 || !errors.As(err, &rpcErr) ||
			!strings.Contains(strings.ToLower(rpcErr.Message), "thread is closing") {
			return raw, err
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(delay):
		}
		delay = min(delay*2, 500*time.Millisecond)
	}
}

func (c *Codex) Prompt(ctx context.Context, id string, content []domain.ContentBlock) (string, *domain.PromptUsage, error) {
	c.mu.Lock()
	if c.retired {
		c.mu.Unlock()
		return "", nil, errors.New("transport stopped: switched to Codex Desktop")
	}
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
	a := &activeTurn{mobileInput: true, done: make(chan nativeTurn, 1), streamed: map[string]bool{}}
	c.turns[id] = a
	c.mu.Unlock()
	defer func() { c.clearApprovals(id); c.mu.Lock(); delete(c.turns, id); c.mu.Unlock() }()
	c.clearSessionMsgState(id)
	if c.shared {
		// Desktop may have opened or closed the thread since we read history.
		// Reuse its live subscription instead of acquiring another writer.
		loaded, err := c.desktopLoaded(ctx, id)
		if err != nil {
			return "", nil, err
		}
		s.needsResume = !loaded
	}
	if s.needsResume {
		sandbox, _, approval := preset(s.mode)
		resume := object{"threadId": id, "excludeTurns": true, "sandbox": sandbox, "approvalPolicy": approval}
		if s.cwd != "" {
			resume["cwd"] = s.cwd
		}
		if c.shared {
			resume = object{"threadId": id, "excludeTurns": true}
		}
		raw, err := c.resumeThread(ctx, resume)
		if err != nil {
			return "", nil, err
		}
		var result threadResult
		if json.Unmarshal(raw, &result) != nil || result.Thread.ID != id {
			return "", nil, errors.New("unexpected resumed Codex thread")
		}
	}
	// A queued successor can use the same subscription once turn/completed
	// arrives. Unsubscribing here would race Codex's asynchronous shutdown.
	completed := false
	defer func() {
		if c.shared {
			return
		}
		keep := completed && domain.HasPendingPrompt(ctx)
		if !keep {
			release, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			defer cancel()
			_, _ = c.transport.Call(release, "thread/unsubscribe", object{"threadId": id})
		}
		c.mu.Lock()
		current := c.sessions[id]
		current.needsResume = !keep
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
			completed = true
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

// Steer targets the observed turn only. The phone already shows this input,
// so reserve its echo before calling the server (events can beat the ACK).
func (c *Codex) Steer(ctx context.Context, id string, content []domain.ContentBlock) error {
	input, err := turnInput(content)
	if err != nil {
		return err
	}
	c.mu.Lock()
	t := c.turns[id]
	if t == nil || t.id == "" {
		c.mu.Unlock()
		return errors.New("no active Codex turn to steer")
	}
	tid := t.id
	c.mu.Unlock()
	key := uuid.NewString()
	var parts []string
	for _, b := range content {
		if b.Type == "text" {
			parts = append(parts, b.Text)
		} else {
			parts = append(parts, "[image]")
		}
	}
	text := strings.Join(parts, "\n")
	t.userMu.Lock()
	if t.pendingSteers == nil {
		t.pendingSteers = map[string][]string{}
	}
	t.pendingSteers[text] = append(t.pendingSteers[text], key)
	t.userMu.Unlock()
	_, err = c.transport.Call(ctx, "turn/steer", object{
		"threadId": id, "expectedTurnId": tid, "input": input, "clientUserMessageId": key,
	})
	if err != nil {
		t.userMu.Lock()
		for i, pending := range t.pendingSteers[text] {
			if pending == key {
				keys := t.pendingSteers[text]
				t.pendingSteers[text] = append(keys[:i], keys[i+1:]...)
				break
			}
		}
		t.userMu.Unlock()
	}
	return err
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
	if n.Method == "thread/settings/updated" && c.shared {
		c.settingsUpdated(n.Params)
		return
	}
	var e struct {
		ThreadID, TurnID, ItemID, Delta string
		RequestID                       any
		Thread                          struct {
			ID, CWD, Name, Preview string
			CreatedAt              int64
		}
		Item       nativeItem
		Turn       nativeTurn
		TokenUsage struct {
			Total              struct{ InputTokens, OutputTokens, CachedInputTokens, TotalTokens int64 }
			ModelContextWindow int64
		}
	}
	if json.Unmarshal(n.Params, &e) != nil {
		return
	}
	id := e.ThreadID
	if (n.Method == "thread/archived" || n.Method == "thread/unarchived") && id != "" {
		c.emit(appwire.Event{Type: appwire.EventSessionCatalogChanged, SessionID: id, At: time.Now()})
		return
	}
	if n.Method == "serverRequest/resolved" || n.Method == "muxagent/approvalResolved" {
		c.desktopReplied((&IncomingMessage{ID: e.RequestID}).IDString())
		return
	}
	if c.shared && n.Method == "thread/started" && e.Thread.ID != "" {
		c.mu.Lock()
		c.desktopMeta[e.Thread.ID] = threadData{CreatedAt: e.Thread.CreatedAt, CWD: e.Thread.CWD, Name: first(e.Thread.Name, e.Thread.Preview)}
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
	case "turn/started":
		for _, item := range e.Turn.Items {
			c.forwardUser(id, t, item)
		}
	case "item/agentMessage/delta":
		t.streamed[e.ItemID] = true
		c.handleAgentMessageChunk(id, chunk(e.ItemID, e.Delta))
	case "item/started", "item/completed":
		if e.Item.Type == "userMessage" || e.Item.Type == "steeringUserMessage" {
			c.forwardUser(id, t, e.Item)
		} else {
			renderItem(c.Client, id, e.Item, n.Method == "item/completed", !t.streamed[e.Item.ID])
		}
	case "turn/completed":
		for _, item := range e.Turn.Items {
			c.forwardUser(id, t, item)
		}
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

// The first input of a mobile-origin turn already has an optimistic bubble.
// Subsequent desktop steering messages still need to cross the bridge.
func (c *Codex) forwardUser(id string, t *activeTurn, item nativeItem) {
	t.userMu.Lock()
	defer t.userMu.Unlock()
	if item.Type != "userMessage" && item.Type != "steeringUserMessage" {
		return
	}
	text := item.userText()
	if text == "" {
		return
	}
	if t.seenUsers == nil {
		t.seenUsers = map[string]bool{}
	}
	key := first(item.ID, item.ClientID, text)
	if item.Type == "steeringUserMessage" {
		if t.seenUsers[key] {
			return
		}
		if t.pendingSteers == nil {
			t.pendingSteers = map[string][]string{}
		}
		t.pendingSteers[text] = append(t.pendingSteers[text], key)
	} else {
		// An actual item may carry the client ID or only a new server ID.
		for i, pending := range t.pendingSteers[text] {
			if pending == item.ClientID || pending == item.ID || (item.ClientID == "" && !t.seenUsers[key]) {
				t.pendingSteers[text] = append(t.pendingSteers[text][:i], t.pendingSteers[text][i+1:]...)
				t.seenUsers[key] = true
				return
			}
		}
		if t.seenUsers[key] {
			return
		}
		if item.ClientID != "" {
			t.seenUsers[item.ClientID] = true
		}
	}
	t.seenUsers[key] = true
	// A desktop steer acknowledgement can precede the original phone echo.
	if t.mobileInput && item.Type == "userMessage" {
		t.mobileInput = false
		if !strings.HasPrefix(text, "<send_user_message_question_reply>") {
			return
		}
	}
	c.handleUserInput(id, chunk(item.ID, text), true)
}

func (c *Codex) clearApprovals(id string) {
	c.permMu.Lock()
	var resolved []string
	for k, v := range c.pendingPerm {
		if v.request.ACP != nil && v.request.ACP.SessionID == id {
			delete(c.pendingPerm, k)
			resolved = append(resolved, k)
		}
	}
	c.permMu.Unlock()
	for _, request := range resolved {
		c.emit(appwire.Event{Type: appwire.EventApprovalReplied, SessionID: id, At: time.Now(), Approval: &appwire.ApprovalRequest{App: appwire.ApprovalApp{RequestID: request}}})
	}
}
