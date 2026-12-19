package codexsession

import (
	"context"
	"os"
	"path/filepath"
	"testing"

	"github.com/LaLanMo/muxagent/cli/internal/appwire"
	"github.com/stretchr/testify/require"
)

func TestFillMissingMessages(t *testing.T) {
	const id = "fa7d8c60-302f-457e-a00f-09894873479b"
	const meta = `{"type":"session_meta","payload":{"id":"` + id + `"}}`
	const user = `{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","id":"a","content":[{"type":"text","text":"hello"}]}}}`
	const agent = `{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","id":"b","content":[{"type":"Text","text":"world"}]}}}`
	const body = user + "\n" + user + `
{"type":"response_item","payload":{"type":"message","role":"developer","content":[{"type":"input_text","text":"private"}]}}
{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"Reasoning","id":"hidden","content":[{"type":"Text","text":"private"}]}}}
{"type":"response_item","payload":{"type":"custom_tool_call","call_id":"call1"}}
` + agent
	root := t.TempDir()
	t.Setenv("CODEX_HOME", root)
	dir := filepath.Join(root, "sessions", "2026", "01", "02")
	require.NoError(t, os.MkdirAll(dir, 0o755))
	file := filepath.Join(dir, "rollout-"+id+".jsonl")
	write := func(text string) { require.NoError(t, os.WriteFile(file, []byte(text), 0o600)) }
	ctx := context.Background()
	tool := &appwire.ToolEvent{App: appwire.ToolEventApp{CallID: "call1"}}
	events := []appwire.Event{
		{Type: appwire.EventToolStarted, SessionID: id, Tool: tool},
		{Type: appwire.EventToolCompleted, SessionID: id, Tool: tool},
	}
	write(meta + "\n" + body)
	got := FillMissingMessages(ctx, id, events)
	require.Len(t, got, 4)
	require.Equal(t, "hello", got[0].MessagePart.App.Delta)
	require.Equal(t, appwire.MessageRoleUser, got[0].MessagePart.App.Role)
	require.Equal(t, events, got[1:3])
	require.Equal(t, "world", got[3].MessagePart.App.Delta)
	require.Equal(t, appwire.MessageRoleAgent, got[3].MessagePart.App.Role)
	require.Equal(t, got, FillMissingMessages(ctx, id, got))
	require.Len(t, FillMissingMessages(ctx, id, nil), 2)
	require.Equal(t, events, FillMissingMessages(ctx, "*", events))
	for _, bad := range []string{
		body, `{"type":"session_meta","payload":{"id":"other"}}` + "\n" + body,
		meta + "\n" + body + "\n" + `{"type":"event_msg","payload":{"type":"thread_rolled_back"}}`,
		meta + "\n" + body + "\n{",
	} {
		write(bad)
		require.Equal(t, events, FillMissingMessages(ctx, id, events))
	}
}
