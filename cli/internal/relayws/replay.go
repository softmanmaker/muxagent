package relayws

import (
	"encoding/json"

	"github.com/LaLanMo/muxagent/cli/internal/appwire"
)

// Both transports have a 5 MiB envelope limit. Reserve space for base64,
// the authentication tag and routing metadata before encrypting the RPC.
const replayBudget = (directMessageLimit - 2048) * 3 / 4

func marshalPhoneResponse(result any, rpcErr string) ([]byte, error) {
	raw, err := appwire.MarshalRPCResponse(result, rpcErr)
	load, ok := result.(appwire.SessionLoadResult)
	if err != nil || !ok || len(raw) <= replayBudget {
		return raw, err
	}

	// Preserve chat text, tool identities and ordering. Trim the oldest tool
	// details only as needed, without modifying shared events or local history.
	events := append([]appwire.Event(nil), load.App.Replay.Events...)
	load.App.Replay.Events = events
	size := len(raw)
	for i := range events {
		if events[i].Tool == nil {
			continue
		}
		tool := *events[i].Tool
		app := &tool.App
		before, _ := json.Marshal(tool)
		if len(before) < 1024 {
			continue
		}
		app.InputTruncated = app.InputTruncated || app.Input != nil
		app.OutputTruncated = app.OutputTruncated || app.Output != ""
		app.ErrorTruncated = app.ErrorTruncated || app.Error != ""
		app.DiffsTruncated = app.DiffsTruncated || len(app.Diffs) != 0
		app.Input, app.Output, app.Error, app.Diffs = nil, "", "", nil
		events[i].Tool = &tool
		after, _ := json.Marshal(tool)
		size -= len(before) - len(after)
		if size <= replayBudget {
			break
		}
	}
	raw, err = appwire.MarshalRPCResponse(load, rpcErr)
	if err == nil && len(raw) > replayBudget {
		return appwire.MarshalRPCResponse(nil, "session history exceeds the mobile transfer limit")
	}
	return raw, err
}
