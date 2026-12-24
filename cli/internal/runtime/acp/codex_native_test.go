package acp

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"testing"
	"time"

	p "github.com/LaLanMo/muxagent/cli/internal/acpprotocol"
	"github.com/LaLanMo/muxagent/cli/internal/domain"
	"github.com/LaLanMo/muxagent/cli/internal/testsupport/testhome"
	"github.com/stretchr/testify/require"
)

func TestCodexModelCatalog(t *testing.T) {
	ctx := context.Background()
	home := t.TempDir()
	calls := 0
	catalog := modelCatalog{home: home, list: func(_ context.Context, cursor string) (json.RawMessage, error) {
		calls++
		if calls > 2 {
			return nil, errors.New("offline")
		}
		if cursor == "" {
			return json.RawMessage(`{"data":[{"id":"private","hidden":true},null,{"model":"future","displayName":"Future","inputModalities":["audio","text"],"supportedReasoningEfforts":[{"reasoningEffort":"ultra"}],"defaultReasoningEffort":"ultra","serviceTiers":[{"id":"priority","name":"Fast","description":"2x"}]}],"nextCursor":"page2"}`), nil
		}
		require.Equal(t, "page2", cursor)
		return json.RawMessage(`{"data":[{"model":"future"},{"model":"basic"}]}`), nil
	}}
	models, cached := catalog.read(ctx, false)
	require.False(t, cached)
	require.Len(t, models, 2)
	require.Equal(t, "ultra", models[0].Efforts[0].Value)
	require.Equal(t, "priority", models[0].Fast)
	require.Equal(t, "2x", models[0].FastDescription)
	require.Contains(t, models[0].Inputs, "audio")
	catalog.read(ctx, false)
	require.Equal(t, 2, calls)
	last, cached := catalog.read(ctx, true)
	require.True(t, cached)
	require.Equal(t, models, last)
	data := []byte(`{"models":[{"slug":"old","visibility":"hide"},{"slug":"new","visibility":"list","additional_speed_tiers":["fast"],"supported_reasoning_levels":[{"effort":"max"}]}]}`)
	require.NoError(t, os.WriteFile(filepath.Join(home, "models_cache.json"), data, 0600))
	models, cached = catalog.read(ctx, true)
	require.True(t, cached)
	require.Len(t, models, 1)
	require.Equal(t, "new", models[0].ID)
	require.NotEmpty(t, models[0].Fast)
	require.Equal(t, "max", models[0].Efforts[0].Value)
}

func TestCodexFastScope(t *testing.T) {
	models := []codexModel{{ID: "future", Fast: "priority", Default: "ultra"}, {ID: "standard", Default: "low"}}
	s := codexSettings{model: "future", mode: "read-only", models: models}
	other := s
	require.NoError(t, s.set("fast", "on"))
	params, err := turnParams(s, "thread", []domain.ContentBlock{{Type: "text", Text: "sample"}})
	require.NoError(t, err)
	require.Equal(t, "priority", params["serviceTierForTurn"])
	require.Equal(t, "default", other.tier())
	require.NoError(t, s.set("model", "standard"))
	require.Equal(t, "low", s.effort)
	require.Equal(t, "default", s.tier())
	require.Error(t, s.set("fast", "on"))
	require.Equal(t, true, s.options()[3].Meta["preferred"])
	require.NoError(t, s.set("model", "future"))
	require.Equal(t, "priority", s.tier())
	require.NoError(t, s.set("fast", "off"))
	require.Equal(t, "default", s.tier())
	require.Equal(t, "priority", params["serviceTierForTurn"], "must not change a running turn")
	require.Error(t, s.set("model", "missing"))
}

func TestNativeCodexStdio(t *testing.T) {
	command := os.Getenv("MUXAGENT_TEST_CODEX")
	if command == "" {
		t.Skip("opt-in local Codex protocol smoke test")
	}
	home := t.TempDir()
	testhome.Set(t, home)
	t.Setenv("CODEX_HOME", home)
	for _, key := range []string{"OPENAI_API_KEY", "CODEX_API_KEY", "CODEX_THREAD_ID"} {
		t.Setenv(key, "")
	}
	c := NewCodex(Config{RuntimeID: "codex", Command: command, CWD: home}, nil)
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	require.NoError(t, c.Start(ctx))
	defer c.Stop()
	r, err := c.NewSession(ctx, home, "read-only")
	require.NoError(t, err)
	require.NotEmpty(t, r.SessionID)
	o, err := c.ModelOptions(ctx, r.SessionID, true)
	require.NoError(t, err)
	require.NotEmpty(t, o[1].Options.Flatten())
	_, err = c.transport.Call(ctx, "thread/settings/update", codexSettings{mode: "read-only"}.updateParams(r.SessionID, "mode"))
	require.NoError(t, err)
	require.NoError(t, c.SetConfigOption(ctx, r.SessionID, "fast", "off"))
	_, err = c.ListSessions(ctx, home)
	require.NoError(t, err)
}

func TestCodexInterruptedTurnKeepsSubscriptionForReplacement(t *testing.T) {
	testhome.Set(t, t.TempDir())
	const id = "local"
	c := NewCodex(Config{RuntimeID: "codex"}, nil)
	c.sessions[id] = codexSettings{needsResume: true}
	c.transport = NewTransport("", nil, "", nil)
	in, w := io.Pipe()
	stdout, out := io.Pipe()
	defer in.Close()
	defer out.Close()
	c.transport.stdin, c.transport.stdout = w, stdout
	go c.transport.readLoop()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	methods := make(chan string, 10)
	started := make(chan struct{})
	go func() {
		scanner := bufio.NewScanner(in)
		first := true
		for scanner.Scan() {
			var req Request
			if json.Unmarshal(scanner.Bytes(), &req) != nil {
				return
			}
			methods <- req.Method
			result := object{}
			switch req.Method {
			case "thread/resume":
				result["thread"] = object{"id": id}
			case "turn/start":
				tid := "second"
				if first {
					tid = "first"
				}
				result["turn"] = object{"id": tid}
			}
			out.Write(append(encode(object{"id": req.ID, "result": result}), '\n'))
			switch req.Method {
			case "turn/start":
				if first {
					first = false
					close(started)
					continue
				}
				c.notification(&Notification{Method: "turn/completed", Params: encode(object{"threadId": id, "turn": nativeTurn{ID: "second", Status: "completed"}})})
			case "turn/interrupt":
				c.notification(&Notification{Method: "turn/completed", Params: encode(object{"threadId": id, "turn": nativeTurn{ID: "first", Status: "interrupted"}})})
			}
		}
	}()
	cancelled := make(chan error, 1)
	go func() {
		select {
		case <-started:
			cancelled <- c.Cancel(ctx, id)
		case <-ctx.Done():
			cancelled <- ctx.Err()
		}
	}()
	firstCtx := domain.WithPendingPrompt(ctx, func() bool { return true })
	reason, _, err := c.Prompt(firstCtx, id, []domain.ContentBlock{{Type: "text", Text: "first"}})
	require.NoError(t, err)
	require.NoError(t, <-cancelled)
	require.Equal(t, "cancelled", reason)
	reason, _, err = c.Prompt(ctx, id, []domain.ContentBlock{{Type: "text", Text: "replacement"}})
	require.NoError(t, err)
	require.Equal(t, "end_turn", reason)
	require.Len(t, methods, 5)
	for _, want := range []string{"thread/resume", "turn/start", "turn/interrupt", "turn/start", "thread/unsubscribe"} {
		require.Equal(t, want, <-methods)
	}
	require.True(t, c.sessions[id].needsResume)
}

func TestCodexResumeAndTurn(t *testing.T) {
	testhome.Set(t, t.TempDir())
	const id = "local"
	c := NewCodex(Config{RuntimeID: "codex"}, func(_ string) []p.SessionConfigOption {
		return []p.SessionConfigOption{{ID: "fast", CurrentValue: "off", Meta: p.Meta{"preferred": true}}}
	})
	c.transport = NewTransport("", nil, "", nil)
	in, w := io.Pipe()
	stdout, out := io.Pipe()
	defer in.Close()
	defer out.Close()
	c.transport.stdin = w
	c.transport.stdout = stdout
	go c.transport.readLoop()
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	sent := make(chan object, 1)
	released := make(chan object, 2)
	resumes := make(chan object, 4)
	resumeErrors := []string{
		"thread already has an active writer",
		"thread is closing, retry thread/resume later",
		"thread is closing, retry thread/resume later",
	}
	go func() {
		scanner := bufio.NewScanner(in)
		for scanner.Scan() {
			var req Request
			if json.Unmarshal(scanner.Bytes(), &req) != nil {
				return
			}
			var params object
			json.Unmarshal(req.Params, &params)
			var result object
			switch req.Method {
			case "model/list":
				result = object{"data": []object{{"model": "basic"}, {"model": "future", "serviceTiers": []object{{"id": "priority"}}}}}
			case "thread/read":
				result = object{"thread": object{"id": id, "model": "basic", "historyMode": "paginated"}}
			case "thread/resume":
				resumes <- params
				if len(resumeErrors) > 0 {
					message := resumeErrors[0]
					resumeErrors = resumeErrors[1:]
					out.Write(append(encode(object{"id": req.ID, "error": object{"code": -32000, "message": message}}), '\n'))
					continue
				}
				result = object{"thread": object{"id": id}}
			case "thread/turns/list":
				if params["cursor"] == nil {
					result = object{"data": []object{{"items": []object{{"id": "u", "type": "userMessage", "content": []object{{"type": "text", "text": "question"}}}}}}, "nextCursor": "older"}
				} else {
					result = object{"data": []object{{"items": []object{{"id": "a", "type": "agentMessage", "text": "answer"}}}}}
				}
			case "thread/unsubscribe":
				released <- params
				result = object{"status": "unsubscribed"}
			case "turn/start":
				sent <- params
				result = object{"turn": object{"id": "turn"}}
			}
			out.Write(append(encode(object{"id": req.ID, "result": result}), '\n'))
			if req.Method == "turn/start" {
				c.notification(&Notification{Method: "item/agentMessage/delta", Params: encode(object{"threadId": id, "itemId": "reply", "delta": "hi"})})
				c.notification(&Notification{Method: "turn/completed", Params: encode(object{"threadId": id, "turn": object{"id": "turn", "status": "completed"}})})
			}
		}
	}()
	r, history, err := c.LoadSessionScoped(ctx, id, t.TempDir(), "read-only", "")
	require.NoError(t, err)
	require.Len(t, history, 2)
	require.Equal(t, "question", history[0].MessagePart.App.Delta)
	require.Equal(t, "answer", history[1].MessagePart.App.Delta)
	require.Equal(t, "off", r.ConfigOptions[3].CurrentValue)
	require.NoError(t, c.SetConfigOption(ctx, id, "model", "future"))
	require.Empty(t, resumes)
	_, _, err = c.Prompt(ctx, id, []domain.ContentBlock{{Type: "text", Text: "blocked"}})
	require.ErrorContains(t, err, "already has an active writer")
	require.Equal(t, true, (<-resumes)["excludeTurns"])
	require.Empty(t, sent)
	_, history, err = c.LoadSessionScoped(ctx, id, t.TempDir(), "", "")
	require.NoError(t, err)
	require.Len(t, history, 2)
	require.Empty(t, resumes)
	reason, _, err := c.Prompt(ctx, id, []domain.ContentBlock{{Type: "text", Text: "hello"}})
	require.NoError(t, err)
	require.Equal(t, "end_turn", reason)
	require.Len(t, resumes, 3)
	firstResume := <-resumes
	require.Equal(t, id, firstResume["threadId"])
	require.Equal(t, firstResume, <-resumes)
	require.Equal(t, firstResume, <-resumes)
	require.Equal(t, id, (<-released)["threadId"])
	require.Len(t, sent, 1)
	params := <-sent
	require.JSONEq(t, `[{"type":"text","text":"hello"}]`, string(encode(params["input"])))
	require.Equal(t, "priority", params["serviceTierForTurn"])
	require.Equal(t, "future", params["model"])
	require.Equal(t, "readOnly", params["sandboxPolicy"].(map[string]any)["type"])
	require.Equal(t, "reply", c.CompletionAnchor(id).MessageID)
}
