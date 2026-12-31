package acp

import (
	"context"
	"encoding/json"
	"net"
	"testing"
	"time"

	"github.com/LaLanMo/muxagent/cli/internal/appwire"
	"github.com/LaLanMo/muxagent/cli/internal/domain"
	"github.com/LaLanMo/muxagent/cli/internal/testsupport/testhome"
	"github.com/stretchr/testify/require"
)

func TestIdleHandoffAndDesktopInterruptOfPhoneTurn(t *testing.T) {
	testhome.Set(t, t.TempDir())
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	local, remote := net.Pipe()
	defer remote.Close()
	require.NoError(t, remote.SetDeadline(time.Now().Add(4*time.Second)))
	desktop := NewCodex(Config{RuntimeID: "codex"}, nil)
	done := make(chan error, 1)
	go func() { done <- desktop.StartShared(ctx, local) }()
	dec, enc := json.NewDecoder(remote), json.NewEncoder(remote)
	reply := func(method string, result object) {
		var req Request
		require.NoError(t, dec.Decode(&req))
		require.Equal(t, method, req.Method)
		require.NoError(t, enc.Encode(object{"id": req.ID, "result": result}))
	}
	reply("thread/loaded/list", object{"data": []string{}})
	require.NoError(t, <-done)
	defer desktop.Stop()
	old := NewCodex(Config{RuntimeID: "codex"}, nil)
	old.sessions["t"] = codexSettings{mode: "read-only", model: "chosen"}
	old.opening++
	require.False(t, old.CanAttach())
	old.opening--
	old.turns["t"] = &activeTurn{}
	require.False(t, old.HandOffToDesktop(desktop))
	delete(old.turns, "t")
	require.True(t, old.CanAttach())
	require.True(t, old.HandOffToDesktop(desktop))
	require.False(t, old.CanAttach())
	_, _, err := old.Prompt(ctx, "t", nil)
	require.ErrorContains(t, err, "transport stopped")
	require.Equal(t, "chosen", desktop.sessions["t"].model)
	for _, loaded := range []bool{true, false} {
		reason := make(chan string, 1)
		go func() {
			stop, _, err := desktop.Prompt(ctx, "t", []domain.ContentBlock{{Type: "text", Text: "phone"}})
			reason <- stop
			done <- err
		}()
		if loaded {
			reply("thread/loaded/list", object{"data": []string{"other"}, "nextCursor": "page2"})
			reply("thread/loaded/list", object{"data": []string{"t"}})
		} else {
			reply("thread/loaded/list", object{"data": []string{}})
			reply("thread/resume", object{"thread": object{"id": "t"}})
		}
		reply("turn/start", object{"turn": object{"id": "mobile"}})
		send := func(method string, params object) {
			params["threadId"] = "t"
			require.NoError(t, enc.Encode(object{"method": method, "params": params}))
		}
		send("turn/started", object{"turn": object{"id": "mobile"}})
		for _, item := range []object{
			{"type": "steeringUserMessage", "id": "ack", "content": []object{{"type": "text", "text": "desktop"}}},
			{"type": "userMessage", "id": "original", "content": []object{{"type": "text", "text": "phone"}}},
		} {
			send("item/completed", object{"turnId": "mobile", "item": item})
		}
		send("turn/completed", object{"turn": object{"id": "mobile", "status": "interrupted"}})
		select {
		case event := <-desktop.Events():
			require.Equal(t, "desktop", event.MessagePart.App.Delta)
			require.True(t, event.MessagePart.App.FromDesktop)
		case <-ctx.Done():
			t.Fatal("desktop steer was swallowed")
		}
		require.NoError(t, <-done)
		require.Equal(t, "cancelled", <-reason)
	}
}

func TestCodexSharedSettings(t *testing.T) {
	testhome.Set(t, t.TempDir())
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	local, remote := net.Pipe()
	defer remote.Close()
	remote.SetDeadline(time.Now().Add(4 * time.Second))
	c := NewCodex(Config{RuntimeID: "codex"}, nil)
	c.catalog.list = func(context.Context, string) (json.RawMessage, error) {
		return json.RawMessage(`{"data":[{"model":"future","supportedReasoningEfforts":[{"reasoningEffort":"high"},{"reasoningEffort":"low"}],"defaultReasoningEffort":"low","serviceTiers":[{"id":"priority"}]}]}`), nil
	}
	catalog, err := c.ModelCatalog(ctx)
	require.NoError(t, err)
	meta := catalog[0].Options.Flatten()[0].Meta
	require.Equal(t, true, meta["fast"])
	require.Equal(t, []string{"high", "low"}, meta["efforts"])
	require.Empty(t, c.sessions)
	done := make(chan error, 1)
	go func() { done <- c.StartShared(ctx, local) }()
	dec, enc := json.NewDecoder(remote), json.NewEncoder(remote)
	var req Request
	reply := func(result object) { require.NoError(t, enc.Encode(object{"id": req.ID, "result": result})) }
	require.NoError(t, dec.Decode(&req))
	reply(object{})
	require.NoError(t, <-done)
	defer c.Stop()
	cwd := t.TempDir()
	go func() {
		_, err := c.NewConfiguredSession(ctx, cwd, "auto", &appwire.CodexPreferences{Model: "future", Effort: "high", Fast: true})
		done <- err
	}()
	require.NoError(t, dec.Decode(&req))
	require.Equal(t, "thread/start", req.Method)
	var params object
	require.NoError(t, json.Unmarshal(req.Params, &params))
	require.Equal(t, "future", params["model"])
	require.Equal(t, "priority", params["serviceTier"])
	require.Equal(t, "high", params["config"].(object)["model_reasoning_effort"])
	require.Equal(t, "workspace-write", params["sandbox"])
	reply(object{"thread": object{"id": "t"}})
	require.NoError(t, <-done)
	require.NoError(t, enc.Encode(object{"method": "thread/settings/updated", "params": object{"threadId": "t", "threadSettings": object{
		"model": "future", "effort": "low", "serviceTier": nil, "sandboxPolicy": object{"type": "readOnly"}, "approvalPolicy": "on-request"}}}))
	for i := 0; i < 2; i++ {
		select {
		case <-c.Events():
		case <-ctx.Done():
			t.Fatal("settings event missing")
		}
	}
	opts, err := c.CurrentOptions("t")
	require.NoError(t, err)
	require.Equal(t, "read-only", opts[0].CurrentValue)
	require.Equal(t, "low", opts[2].CurrentValue)
	require.Equal(t, "off", opts[3].CurrentValue)
	go func() { done <- c.SetConfigOption(ctx, "t", "fast", "on") }()
	require.NoError(t, dec.Decode(&req))
	require.Equal(t, "thread/settings/update", req.Method)
	require.JSONEq(t, `{"threadId":"t","serviceTier":"priority"}`, string(req.Params))
	reply(object{})
	require.NoError(t, <-done)
}

func TestSharedDesktopEventsAndInterrupt(t *testing.T) {
	testhome.Set(t, t.TempDir())
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	local, remote := net.Pipe()
	defer remote.Close()
	remote.SetDeadline(time.Now().Add(4 * time.Second))
	c := NewCodex(Config{RuntimeID: "codex"}, nil)
	started := make(chan error, 1)
	go func() { started <- c.StartShared(ctx, local) }()
	dec, enc := json.NewDecoder(remote), json.NewEncoder(remote)
	var req Request
	require.NoError(t, dec.Decode(&req))
	require.Equal(t, "thread/loaded/list", req.Method)
	require.NoError(t, enc.Encode(object{"id": req.ID, "result": object{"data": []string{"t"}}}))
	require.NoError(t, <-started)
	defer c.Stop()
	send := func(method string, params object) {
		require.NoError(t, enc.Encode(object{"method": method, "params": params}))
	}
	next := func(kind appwire.EventType) appwire.Event {
		select {
		case ev := <-c.Events():
			require.Equal(t, kind, ev.Type)
			return ev
		case <-ctx.Done():
			t.Fatal("missing event", kind)
			return appwire.Event{}
		}
	}
	send("thread/started", object{"thread": object{"id": "t", "cwd": "/work", "createdAt": 1700000000}})
	send("turn/started", object{"threadId": "t", "turn": object{"id": "one"}})
	status := next(appwire.EventSessionStatus).SessionInfo.App
	require.Equal(t, "/work", status.CWD)
	require.Equal(t, time.Unix(1700000000, 0).UTC(), status.CreatedAt)
	send("item/started", object{"threadId": "t", "turnId": "one", "item": object{"id": "msg", "type": "userMessage", "content": []object{{"type": "text", "text": "desktop input"}}}})
	send("item/completed", object{"threadId": "t", "turnId": "one", "item": object{"id": "msg", "type": "userMessage", "content": []object{{"type": "text", "text": "desktop input"}}}})
	user := next(appwire.EventMessageDelta).MessagePart.App
	require.True(t, user.FromDesktop)
	require.Equal(t, "desktop input", user.Delta)
	steered := make(chan error, 1)
	go func() {
		steered <- c.Steer(ctx, "t", []domain.ContentBlock{{Type: "text", Text: "adjust"}})
	}()
	require.NoError(t, dec.Decode(&req))
	require.Equal(t, "turn/steer", req.Method)
	var params object
	require.NoError(t, json.Unmarshal(req.Params, &params))
	require.Equal(t, "one", params["expectedTurnId"])
	require.Equal(t, "t", params["threadId"])
	require.NotEmpty(t, params["clientUserMessageId"])
	// A server echo preceding the RPC response must not duplicate the phone bubble.
	send("item/completed", object{"threadId": "t", "turnId": "one", "item": object{
		"id": "echo-phone", "clientId": params["clientUserMessageId"], "type": "userMessage", "content": params["input"],
	}})
	require.NoError(t, enc.Encode(object{"id": req.ID, "result": object{"turnId": "one"}}))
	require.NoError(t, <-steered)
	for _, item := range []object{
		{"type": "steeringUserMessage", "id": "ack"},
		{"type": "userMessage", "id": "echo", "clientId": "ack"},
		{"type": "userMessage", "id": "repeat"},
	} {
		item["content"] = []object{{"type": "text", "text": "same text"}}
		send("item/completed", object{"threadId": "t", "turnId": "one", "item": item})
	}
	for range 2 {
		require.Equal(t, "same text", next(appwire.EventMessageDelta).MessagePart.App.Delta)
	}
	send("item/completed", object{"threadId": "t", "turnId": "one", "item": object{"id": "q", "type": "agentMessage", "questions": []object{{"title": "Pick", "options": []string{"A", "B"}}}}})
	question := next(appwire.EventMessageDelta).MessagePart.App
	require.Equal(t, "questions", question.PartType)
	require.JSONEq(t, `[{"title":"Pick","options":["A","B"]}]`, question.Delta)
	send("item/agentMessage/delta", object{"threadId": "t", "turnId": "one", "itemId": "m", "delta": "answer"})
	require.Equal(t, "answer", next(appwire.EventMessageDelta).MessagePart.App.Delta)
	done := make(chan error, 1)
	go func() { done <- c.WaitDesktop(ctx, "t", true) }()
	require.NoError(t, dec.Decode(&req))
	require.Equal(t, "turn/interrupt", req.Method)
	require.JSONEq(t, `{"threadId":"t","turnId":"one"}`, string(req.Params))
	require.NoError(t, enc.Encode(object{"id": req.ID, "result": object{}}))
	require.Empty(t, done)
	send("turn/completed", object{"threadId": "t", "turn": object{"id": "one", "status": "interrupted"}})
	require.Equal(t, "cancelled", next(appwire.EventRunFinished).RunFinished.App.StopReason)
	require.Equal(t, "idle", string(next(appwire.EventSessionStatus).SessionInfo.App.Status))
	require.NoError(t, <-done)
	require.ErrorContains(t, c.Steer(ctx, "t", []domain.ContentBlock{{Type: "text", Text: "late"}}), "no active")
}

func TestArchiveSharedThread(t *testing.T) {
	testhome.Set(t, t.TempDir())
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	local, remote := net.Pipe()
	defer remote.Close()
	remote.SetDeadline(time.Now().Add(4 * time.Second))
	c := NewCodex(Config{RuntimeID: "codex"}, nil)
	done := make(chan error, 1)
	go func() { done <- c.StartShared(ctx, local) }()
	dec, enc := json.NewDecoder(remote), json.NewEncoder(remote)
	respond := func(method string, result any, failure string) {
		var req Request
		require.NoError(t, dec.Decode(&req))
		require.Equal(t, method, req.Method)
		response := object{"id": req.ID, "result": result}
		if failure != "" {
			delete(response, "result")
			response["error"] = object{"code": -32600, "message": failure}
		}
		require.NoError(t, enc.Encode(response))
	}
	respond("thread/loaded/list", object{"data": []string{}}, "")
	require.NoError(t, <-done)
	defer c.Stop()
	for _, tc := range []struct {
		state, readErr, archiveErr string
		wantError                  bool
	}{
		{"active", "", "", true}, {"idle", "", "", false}, {"notLoaded", "", "no rollout found for thread id s", false}, {"", "thread not loaded: s", "", false}, {"", "permission denied", "", true}, {"", "thread not loaded: other", "", true},
	} {
		go func() { done <- c.ArchiveSession(ctx, "s") }()
		respond("thread/read", object{"thread": object{"id": "s", "status": object{"type": tc.state}}}, tc.readErr)
		if tc.state == "idle" || tc.state == "notLoaded" {
			respond("thread/archive", object{}, tc.archiveErr)
		}
		require.Equal(t, tc.wantError, <-done != nil)
	}
}
