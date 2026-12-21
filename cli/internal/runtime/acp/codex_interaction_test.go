package acp

import (
	"encoding/json"
	"testing"

	"github.com/LaLanMo/muxagent/cli/internal/testsupport/testhome"
	"github.com/stretchr/testify/require"
)

func TestCodexInteractionResponse(t *testing.T) {
	testhome.Set(t, t.TempDir())
	for _, tc := range []struct{ method, params, option, response string }{
		{"item/tool/requestUserInput", `{"questions":[{"id":"q","question":"Name?"}]}`, `input:{"q":"hello"}`, `{"answers":{"q":{"answers":["hello"]}}}`},
		{"item/tool/requestUserInput", `{"questions":[{"id":"q"}]}`, `input:{"wrong":"x"}`, ""},
		{"item/commandExecution/requestApproval", `{"availableDecisions":["accept","decline"]}`, "acceptForSession", ""},
		{"item/commandExecution/requestApproval", `{"availableDecisions":["accept","decline"]}`, "accept", `{"decision":"accept"}`},
		{"execCommandApproval", `{"command":["ls"]}`, "denied", `{"decision":"denied"}`},
		{"applyPatchApproval", `{}`, "approved", `{"decision":"approved"}`},
		{"item/fileChange/requestApproval", `{}`, "decline", `{"decision":"decline"}`},
		{"item/permissions/requestApproval", `{"permissions":{"network":{"enabled":true}}}`, "accept", `{"permissions":{"network":{"enabled":true}},"scope":"turn"}`},
		{"item/permissions/requestApproval", `{"permissions":{"network":{"enabled":true}}}`, `input:{"scope":"session"}`, ""},
		{"mcpServer/elicitation/request", `{"mode":"form","requestedSchema":{"properties":{"x":{"type":"integer"}}}}`, `input:{"x":3}`, `{"action":"accept","content":{"x":3}}`},
		{"mcpServer/elicitation/request", `{"mode":"openai/userVerification","challenge":"private-challenge"}`, `input:{"proof":"x"}`, ""},
	} {
		t.Run(tc.method, func(t *testing.T) {
			c := NewCodex(Config{RuntimeID: "codex"}, nil)
			c.shared = true
			var params object
			require.NoError(t, json.Unmarshal([]byte(tc.params), &params))
			params["threadId"] = "thread"
			c.request(&IncomingMessage{ID: float64(42), Method: tc.method, Params: encode(params)})
			v := c.pendingPerm["42"]
			require.NotNil(t, v)
			if params["mode"] == "openai/userVerification" {
				require.Equal(t, "deviceVerification", v.request.App.ToolKind)
				require.NotContains(t, string(encode(v.request)), "private-challenge")
			}
			actual, err := codexResponse(v, tc.option)
			if tc.response == "" {
				require.Error(t, err)
			} else {
				require.NoError(t, err)
				require.JSONEq(t, tc.response, string(encode(actual)))
			}
			c.notification(&Notification{Method: "serverRequest/resolved", Params: encode(object{"requestId": 42, "threadId": "thread"})})
			require.Empty(t, c.PendingApprovals())
		})
	}
}
