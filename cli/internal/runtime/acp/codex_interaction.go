package acp

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
)

// Codex approval methods have distinct response schemas. Keep the request and
// allowed decisions on the host. The phone can select, never supply, grants.
func (c *Codex) request(req *IncomingMessage) {
	var p object
	if req.ID == nil || json.Unmarshal(req.Params, &p) != nil || p == nil {
		return
	}
	str := func(k string) string { v, _ := p[k].(string); return v }
	id := first(str("threadId"), str("conversationId"))
	item := first(str("itemId"), str("callId"), req.IDString())
	c.mu.Lock()
	t := c.turns[id]
	active := t != nil && (t.id == "" || str("turnId") == "" || t.id == str("turnId"))
	c.mu.Unlock()
	title, kind := str("reason"), "execute"
	var options []object
	add := func(value, name, kind string) {
		options = append(options, object{"optionId": value, "name": name, "kind": kind})
	}
	raw := object{"method": req.Method}
	for _, k := range []string{"command", "cwd", "reason", "grantRoot", "networkApprovalContext", "additionalPermissions", "commandActions", "permissions", "questions", "requestedSchema", "mode", "message", "serverName", "fileChanges"} {
		if v := p[k]; v != nil {
			raw[k] = v
		}
	}
	switch req.Method {
	case "item/commandExecution/requestApproval", "item/fileChange/requestApproval", "execCommandApproval", "applyPatchApproval":
		if req.Method == "item/fileChange/requestApproval" || req.Method == "applyPatchApproval" {
			kind = "edit"
			title = "File change"
		} else {
			title = "Command execution"
		}
		legacy := req.Method == "execCommandApproval" || req.Method == "applyPatchApproval"
		if !active && !c.shared {
			decision := "decline"
			if legacy {
				decision = "denied"
			}
			_ = c.transport.Respond(req.ID, object{"decision": decision})
			return
		}
		decisions, provided := p["availableDecisions"].([]any)
		if !provided {
			decisions = []any{"accept", "decline"}
		}
		if legacy {
			decisions = []any{"approved", "denied"}
		}
		for _, d := range decisions {
			switch v := d.(type) {
			case string:
				switch v {
				case "approved", "accept":
					add(v, "Allow once", "allow_once")
				case "acceptForSession":
					add(v, "Allow for this session", "allow_always")
				case "decline", "denied":
					add(v, "Deny", "reject_once")
				case "cancel":
					add(v, "Cancel turn", "reject_always")
				}
			case map[string]any:
				// Only offer the concrete policy amendment proposed by the host.
				if v["acceptWithExecpolicyAmendment"] != nil || v["applyNetworkPolicyAmendment"] != nil {
					add(string(encode(v)), string(encode(v)), "allow_always")
				}
			}
		}
	case "item/permissions/requestApproval":
		title, kind = "Additional permissions", "permissions"
		add("accept", "Allow for this turn", "allow_once")
		add("decline", "Deny", "reject_once")
	case "item/tool/requestUserInput":
		title, kind = "Input requested", "input"
		add("decline", "Skip", "reject_once")
	case "mcpServer/elicitation/request":
		title, kind = str("serverName"), "form"
		switch str("mode") {
		case "form", "openai/form", "openaiForm":
		case "url", "openai/userVerification":
			// Never relay verification challenges or sign-in URLs.
			kind = "desktopOnly"
			if str("mode") == "openai/userVerification" {
				kind = "deviceVerification"
			}
			raw = object{"method": req.Method, "mode": str("mode")}
		default:
			kind = "desktopOnly"
		}
		add("decline", "Decline", "reject_once")
	default:
		if !c.shared {
			_ = c.transport.send(object{"id": req.ID, "error": object{"code": -32601, "message": "unsupported Codex request"}})
		}
		return
	}
	if id == "" {
		return
	}
	req.Params = encode(object{"sessionId": id, "toolCall": object{"toolCallId": item, "title": title, "kind": kind, "rawInput": raw}, "options": options})
	c.handlePermissionRequest(req)
}

func codexResponse(v *pendingPermission, option string) (object, error) {
	var raw object
	invalid := errors.New("invalid Codex response")
	if json.Unmarshal(v.request.ACP.ToolCall.RawInput, &raw) != nil {
		return nil, invalid
	}
	allowed := false
	for _, o := range v.request.ACP.Options {
		if o.OptionID == option {
			allowed = true
			break
		}
	}
	var values object
	if !allowed {
		if !strings.HasPrefix(option, "input:") || len(option) > 1<<20 || json.Unmarshal([]byte(strings.TrimPrefix(option, "input:")), &values) != nil || values == nil {
			return nil, invalid
		}
	}
	switch raw["method"] {
	case "item/tool/requestUserInput":
		answers := object{}
		if option != "decline" {
			qs, _ := raw["questions"].([]any)
			if len(qs) == 0 || len(values) != len(qs) {
				return nil, invalid
			}
			for _, q := range qs {
				field, _ := q.(object)
				key, _ := field["id"].(string)
				text, _ := values[key].(string)
				if key == "" || strings.TrimSpace(text) == "" {
					return nil, invalid
				}
				answers[key] = object{"answers": []string{text}}
			}
		}
		return object{"answers": answers}, nil
	case "mcpServer/elicitation/request":
		if option == "decline" {
			return object{"action": "decline"}, nil
		}
		switch raw["mode"] {
		case "form", "openai/form", "openaiForm":
		default:
			return nil, invalid
		}
		schema, _ := raw["requestedSchema"].(object)
		fields, _ := schema["properties"].(object)
		for key := range values {
			if fields[key] == nil {
				return nil, invalid
			}
		}
		required, _ := schema["required"].([]any)
		for _, r := range required {
			key, _ := r.(string)
			if values[key] == nil {
				return nil, invalid
			}
		}
		return object{"action": "accept", "content": values}, nil
	case "item/permissions/requestApproval":
		if !allowed {
			return nil, invalid
		}
		permissions := object{}
		if option == "accept" {
			permissions, _ = raw["permissions"].(object)
			if permissions == nil {
				return nil, invalid
			}
		}
		return object{"permissions": permissions, "scope": "turn"}, nil
	case "item/commandExecution/requestApproval", "item/fileChange/requestApproval", "execCommandApproval", "applyPatchApproval":
		if !allowed {
			return nil, invalid
		}
		if strings.HasPrefix(option, "{") {
			return object{"decision": json.RawMessage(option)}, nil
		}
		return object{"decision": option}, nil
	}
	return nil, invalid
}

func (c *Codex) ReplyPermission(ctx context.Context, id, request, option string) error {
	c.permMu.Lock()
	defer c.permMu.Unlock()
	v := c.pendingPerm[request]
	if v == nil || v.request.ACP == nil || v.request.ACP.SessionID != id {
		return errors.New("approval no longer pending")
	}
	result, err := codexResponse(v, option)
	if err != nil {
		return err
	}
	if err = c.transport.Respond(v.rpcID, result); err != nil {
		return err
	}
	delete(c.pendingPerm, request)
	return nil
}

// An async question is a message, not a blocking JSON-RPC request. Only steer
// the observed turn. When idle, let the ordinary prompt queue start a new turn.
func (c *Codex) AnswerQuestion(ctx context.Context, id, text string) (bool, error) {
	c.mu.Lock()
	t := c.turns[id]
	if t == nil {
		c.mu.Unlock()
		return false, nil
	}
	tid := t.id
	c.mu.Unlock()
	if tid == "" {
		return true, errors.New("turn still starting")
	}
	_, err := c.transport.Call(ctx, "turn/steer", object{"threadId": id, "expectedTurnId": tid, "input": []object{{"type": "text", "text": text}}})
	return true, err
}
