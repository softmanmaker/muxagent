package relayws

import (
	"bytes"
	"strings"
	"testing"

	"github.com/LaLanMo/muxagent/cli/internal/appwire"
	"github.com/stretchr/testify/require"
)

func TestPhoneSessionReplayBudget(t *testing.T) {
	tool := &appwire.ToolEvent{App: appwire.ToolEventApp{CallID: "cmd", Output: strings.Repeat("x", 64000)}}
	var load appwire.SessionLoadResult
	load.App.Replay.Complete = true
	load.App.Replay.Events = []appwire.Event{
		{Type: appwire.EventMessageDelta, MessagePart: &appwire.MessagePartEvent{App: appwire.MessagePartEventApp{Delta: "chat text"}}},
	}
	addTool := func() {
		load.App.Replay.Events = append(load.App.Replay.Events, appwire.Event{Type: appwire.EventToolCompleted, Tool: tool})
	}
	addTool()
	small, err := marshalPhoneResponse(load, "")
	require.NoError(t, err)
	want, err := appwire.MarshalRPCResponse(load, "")
	require.NoError(t, err)
	require.Equal(t, want, small)
	for range 65 {
		addTool()
	}
	got, err := marshalPhoneResponse(load, "")
	require.NoError(t, err)
	require.LessOrEqual(t, len(got), replayBudget)
	require.True(t, bytes.Contains(got, []byte("chat text")))
	require.True(t, bytes.Contains(got, []byte(`"outputTruncated":true`)))
	require.Equal(t, 66, bytes.Count(got, []byte(`"callId":"cmd"`)))
	require.Len(t, tool.App.Output, 64000)
}
