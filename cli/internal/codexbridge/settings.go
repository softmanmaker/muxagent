package codexbridge

import "encoding/json"

// Desktop thread/start and thread/resume replies contain the initial settings
// even when there is no settings notification before the phone attaches.
func (b *bridge) opened(line []byte) {
	var f struct {
		Result struct {
			Thread                              struct{ ID string }
			Model, ReasoningEffort, ServiceTier string
			Sandbox, ApprovalPolicy             json.RawMessage
		}
	}
	if json.Unmarshal(line, &f) != nil {
		return
	}
	r := f.Result
	if r.Thread.ID == "" || r.Model == "" || len(r.Sandbox) == 0 {
		return
	}
	data, err := json.Marshal(map[string]any{"method": "thread/settings/updated", "params": map[string]any{
		"threadId": r.Thread.ID, "threadSettings": map[string]any{"model": r.Model, "effort": r.ReasoningEffort, "serviceTier": r.ServiceTier, "sandboxPolicy": r.Sandbox, "approvalPolicy": r.ApprovalPolicy}}})
	if err != nil {
		return
	}
	data = append(data, '\n')
	b.rememberSettings(r.Thread.ID, data)
	b.send(data)
}

func (b *bridge) rememberSettings(id string, line []byte) {
	if b.settings == nil {
		b.settings = map[string][]byte{}
	}
	if len(b.settings) >= 64 && b.settings[id] == nil {
		for key := range b.settings {
			delete(b.settings, key)
			break
		}
	}
	b.settings[id] = line
}
