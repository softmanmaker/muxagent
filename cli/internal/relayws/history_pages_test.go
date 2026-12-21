package relayws

import (
	"bytes"
	"compress/gzip"
	"encoding/base64"
	"encoding/json"
	"io"
	"math/rand/v2"
	"testing"

	"github.com/LaLanMo/muxagent/cli/internal/appwire"
	"github.com/stretchr/testify/require"
)

func TestHistoryPageRoundTrip(t *testing.T) {
	payload := make([]byte, 4<<20)
	rng := rand.New(rand.NewPCG(1, 2))
	for i := range payload {
		payload[i] = byte(rng.Uint32())
	}
	var load appwire.SessionLoadResult
	load.App.Replay.Complete = true
	load.App.Replay.Events = []appwire.Event{{Type: appwire.EventMessageDelta, MessagePart: &appwire.MessagePartEvent{App: appwire.MessagePartEventApp{Delta: base64.StdEncoding.EncodeToString(payload)}}}}
	var h, foreign historyPages
	v, msg := h.start(load)
	require.Empty(t, msg)
	var buf bytes.Buffer
	for {
		p := v.(historyPage)
		require.Equal(t, buf.Len(), p.Offset)
		frame, err := marshalPhoneResponse(p, "")
		require.NoError(t, err)
		require.Less(t, len(frame), replayBudget)
		buf.Write(p.Data)
		if buf.Len() == p.Total {
			break
		}
		param, _ := json.Marshal(map[string]any{"token": p.Token, "offset": buf.Len()})
		_, bad := foreign.read(param)
		require.NotEmpty(t, bad)
		_, bad = h.read([]byte(`{}`))
		require.NotEmpty(t, bad)
		v, msg = h.read(param)
		require.Empty(t, msg)
	}
	require.Nil(t, h.data)
	reader, err := gzip.NewReader(&buf)
	require.NoError(t, err)
	got, err := io.ReadAll(reader)
	require.NoError(t, err)
	want, _ := json.Marshal(load)
	require.True(t, bytes.Equal(got, want))
}
