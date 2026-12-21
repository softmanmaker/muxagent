package acp

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	p "github.com/LaLanMo/muxagent/cli/internal/acpprotocol"
)

type codexModel struct {
	ID, Name, Description, Default, Fast, FastDescription string
	Efforts                                               []p.SessionConfigSelectOption
	Inputs                                                []string
}

type modelCatalog struct {
	mu      sync.Mutex
	models  []codexModel
	fetched time.Time
	cached  bool
	home    string
	list    func(context.Context, string) (json.RawMessage, error)
}

func first(values ...string) string {
	for _, v := range values {
		if v != "" {
			return v
		}
	}
	return ""
}

// Read each entry independently. Future enum values are opaque strings.
func parseModel(raw json.RawMessage, cache bool) (codexModel, bool) {
	var fields map[string]json.RawMessage
	if json.Unmarshal(raw, &fields) != nil {
		return codexModel{}, false
	}
	get := func(keys ...string) string {
		for _, k := range keys {
			var v string
			if json.Unmarshal(fields[k], &v) == nil && v != "" {
				return v
			}
		}
		return ""
	}
	var hidden bool
	if cache && get("visibility") != "list" {
		return codexModel{}, false
	}
	if !cache && fields["hidden"] != nil && (json.Unmarshal(fields["hidden"], &hidden) != nil || hidden) {
		return codexModel{}, false
	}
	m := codexModel{ID: get("model", "slug", "id"), Name: get("displayName", "display_name"), Description: get("description"), Default: get("defaultReasoningEffort", "default_reasoning_level")}
	if strings.TrimSpace(m.ID) == "" {
		return m, false
	}
	m.Name = first(m.Name, m.ID)

	for _, key := range []string{"inputModalities", "input_modalities"} {
		if json.Unmarshal(fields[key], &m.Inputs) == nil {
			break
		}
	}
	for _, key := range []string{"supportedReasoningEfforts", "supported_reasoning_levels"} {
		var levels []json.RawMessage
		if json.Unmarshal(fields[key], &levels) != nil {
			continue
		}
		for _, raw := range levels {
			var level struct{ ReasoningEffort, Effort, Description string }
			if json.Unmarshal(raw, &level) != nil {
				continue
			}
			if v := first(level.ReasoningEffort, level.Effort); v != "" {
				m.Efforts = append(m.Efforts, p.SessionConfigSelectOption{Value: v, Name: v, Description: &level.Description})
			}
		}
		break
	}
	for _, key := range []string{"serviceTiers", "service_tiers"} {
		var tiers []json.RawMessage
		if json.Unmarshal(fields[key], &tiers) != nil || len(tiers) == 0 {
			continue
		}
		for _, raw := range tiers {
			var t struct{ ID, Name, Description string }
			if json.Unmarshal(raw, &t) == nil && (t.ID == "priority" || t.ID == "fast" || strings.EqualFold(t.Name, "fast") && t.ID != "") {
				m.Fast, m.FastDescription = t.ID, t.Description
				break
			}
		}
		return m, true
	}
	for _, key := range []string{"additionalSpeedTiers", "additional_speed_tiers"} {
		var tiers []string
		if json.Unmarshal(fields[key], &tiers) == nil {
			for _, v := range tiers {
				if v == "fast" {
					m.Fast = "priority"
				}
			}
		}
	}
	return m, true
}

func (c *modelCatalog) read(ctx context.Context, force bool) ([]codexModel, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if !force && time.Since(c.fetched) < time.Minute {
		return c.models, c.cached
	}
	ctx, cancel := context.WithTimeout(ctx, 6*time.Second)
	defer cancel()
	var models []codexModel
	seen := map[string]bool{}
	add := func(rows []json.RawMessage, cache bool) {
		for _, raw := range rows {
			if m, ok := parseModel(raw, cache); ok && !seen[m.ID] {
				models = append(models, m)
				seen[m.ID] = true
			}
		}
	}
	cursor := ""
	for page := 0; page < 100; page++ {
		raw, err := c.list(ctx, cursor)
		var data struct {
			Data       []json.RawMessage
			NextCursor string
		}
		if err != nil || json.Unmarshal(raw, &data) != nil {
			break
		}
		add(data.Data, false)
		if data.NextCursor == "" {
			if len(models) > 0 {
				c.models, c.cached, c.fetched = models, false, time.Now()
				return models, false
			}
			break
		}
		if cursor == data.NextCursor {
			break
		}
		cursor = data.NextCursor
	}
	models = nil
	seen = map[string]bool{}
	if c.home != "" {
		raw, _ := os.ReadFile(filepath.Join(c.home, "models_cache.json"))
		var data struct{ Models []json.RawMessage }
		if json.Unmarshal(raw, &data) == nil {
			add(data.Models, true)
		}
	}
	if len(models) > 0 {
		c.models = models
	}
	c.cached = true
	return c.models, true
}

type codexSettings struct {
	cwd                 string
	needsResume         bool
	model, effort, mode string
	fast                bool
	models              []codexModel
	cached              bool
}

func (s codexSettings) selected() codexModel {
	for _, m := range s.models {
		if m.ID == s.model {
			return m
		}
	}
	return codexModel{}
}

func (s *codexSettings) normalize() {
	m := s.selected()
	for _, e := range m.Efforts {
		if e.Value == s.effort {
			return
		}
	}
	s.effort = m.Default
}

func (s codexSettings) tier() string {
	if m := s.selected(); s.fast && m.Fast != "" {
		return m.Fast
	}
	return "default"
}

func (s *codexSettings) set(id, v string) error {
	switch id {
	case "model":
		for _, m := range s.models {
			if m.ID == v {
				s.model = v
				s.normalize()
				return nil
			}
		}
	case "reasoning_effort":
		for _, e := range s.selected().Efforts {
			if e.Value == v {
				s.effort = v
				return nil
			}
		}
	case "fast":
		if v == "off" || v == "on" && s.selected().Fast != "" {
			s.fast = v == "on"
			return nil
		}
	case "mode":
		if v == "read-only" || v == "auto" || v == "full-access" {
			s.mode = v
			return nil
		}
	}
	return errors.New("unsupported Codex configuration value")
}

func (s codexSettings) options() []p.SessionConfigOption {
	option := func(id, name, value string, items []p.SessionConfigSelectOption) p.SessionConfigOption {
		return p.SessionConfigOption{ID: id, Category: &id, Name: name, Type: "select", CurrentValue: value, Options: p.SessionConfigSelectOptions{Ungrouped: items}}
	}
	models := []p.SessionConfigSelectOption{}
	for _, m := range s.models {
		models = append(models, p.SessionConfigSelectOption{Value: m.ID, Name: m.Name, Description: &m.Description, Meta: p.Meta{"inputModalities": m.Inputs}})
	}
	model := option("model", "Model", s.model, models)
	model.Meta = p.Meta{"cached": s.cached}
	m := s.selected()
	choices := []p.SessionConfigSelectOption{{Value: "off", Name: "Standard"}}
	if m.Fast != "" {
		choices = append(choices, p.SessionConfigSelectOption{Value: "on", Name: "Fast", Description: &m.FastDescription})
	}
	v := "off"
	if s.tier() != "default" {
		v = "on"
	}
	fast := option("fast", "Fast", v, choices)
	fast.Meta = p.Meta{"preferred": s.fast}
	fast.Description = &m.FastDescription
	return []p.SessionConfigOption{
		option("mode", "Approval Preset", s.mode, []p.SessionConfigSelectOption{
			{Value: "read-only", Name: "Read Only"},
			{Value: "auto", Name: "Default"},
			{Value: "full-access", Name: "Full Access"},
		}),
		model,
		option("reasoning_effort", "Reasoning", s.effort, m.Efforts),
		fast,
	}
}
