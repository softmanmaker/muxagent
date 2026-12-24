package acp

import (
	"context"
	"encoding/json"
	"errors"
	p "github.com/LaLanMo/muxagent/cli/internal/acpprotocol"
	"github.com/LaLanMo/muxagent/cli/internal/appwire"
)

func (c *Codex) ModelCatalog(ctx context.Context) ([]p.SessionConfigOption, error) {
	models, cached := c.catalog.read(ctx, false)
	if len(models) == 0 {
		return nil, errors.New("Codex model catalog unavailable")
	}
	s := codexSettings{models: models, cached: cached}
	model := s.options()[1]
	for i, m := range models {
		meta := model.Options.Ungrouped[i].Meta
		levels := make([]string, 0, len(m.Efforts))
		for _, level := range m.Efforts {
			levels = append(levels, level.Value)
		}
		meta["efforts"] = levels
		meta["defaultEffort"] = m.Default
		meta["fast"] = m.Fast != ""
	}
	return []p.SessionConfigOption{model}, nil
}

type threadSettings struct {
	Model, Effort, ServiceTier string
	SandboxPolicy              struct{ Type string }
	ApprovalPolicy             json.RawMessage
}

func (t threadSettings) apply(s *codexSettings) {
	s.model = first(t.Model, s.model)
	s.effort = t.Effort
	s.fast = t.ServiceTier == "priority" || t.ServiceTier == "fast" || t.ServiceTier != "" && t.ServiceTier == s.selected().Fast
	s.normalize()
	// Do not translate custom approval policies to a more permissive preset.
	var policy string
	_ = json.Unmarshal(t.ApprovalPolicy, &policy)
	switch {
	case t.SandboxPolicy.Type == "workspaceWrite" && policy == "on-request":
		s.mode = "auto"
	case t.SandboxPolicy.Type == "dangerFullAccess" && policy == "never":
		s.mode = "full-access"
	default:
		s.mode = "read-only"
	}
}

func (c *Codex) settingsUpdated(raw json.RawMessage) {
	var e struct {
		ThreadID       string
		ThreadSettings threadSettings
	}
	if json.Unmarshal(raw, &e) != nil || e.ThreadID == "" || e.ThreadSettings.Model == "" {
		return
	}
	id := e.ThreadID
	c.mu.Lock()
	s, ok := c.sessions[id]
	if !ok {
		if c.desktopSettings == nil {
			c.desktopSettings = make(map[string]threadSettings)
		}
		c.desktopSettings[id] = e.ThreadSettings
		c.mu.Unlock()
		return
	}
	old := s
	e.ThreadSettings.apply(&s)
	c.sessions[id] = s
	c.mu.Unlock()
	opts := s.options()
	update := &p.ConfigOptionUpdate{SessionUpdate: "config_option_update", ConfigOptions: opts}
	if old.mode != s.mode {
		if ev := configOptionEvent(id, opts, "mode", appwire.EventModeChanged, update); ev != nil {
			c.emit(*ev)
		}
	}
	if old.model != s.model || old.effort != s.effort || old.fast != s.fast {
		if ev := configOptionEvent(id, opts, "model", appwire.EventModelChanged, update); ev != nil {
			c.emit(*ev)
		}
	}
}

func (s codexSettings) updateParams(id, key string) object {
	p := object{"threadId": id}
	switch key {
	case "mode":
		_, sandbox, approval := preset(s.mode)
		p["sandboxPolicy"] = object{"type": sandbox}
		p["approvalPolicy"] = approval
	case "model":
		p["model"] = s.model
		if s.effort != "" {
			p["effort"] = s.effort
		}
	case "reasoning_effort":
		p["effort"] = s.effort
	}
	if key == "fast" || key == "model" {
		p["serviceTier"] = nil
		if s.tier() != "default" {
			p["serviceTier"] = s.tier()
		}
	}
	return p
}
