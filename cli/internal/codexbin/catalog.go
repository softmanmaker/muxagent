package codexbin

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// CatalogArgs bridges newer Codex caches to the schema embedded in codex-acp.
// An unknown enum in any single model makes ACP discard the entire catalog.
// Keep the original cache untouched and respect explicit catalog overrides.
func CatalogArgs(args []string, env map[string]string) []string {
	home := env["CODEX_HOME"]
	if home == "" {
		home = os.Getenv("CODEX_HOME")
	}
	if home == "" {
		user, err := os.UserHomeDir()
		if err != nil {
			return args
		}
		home = filepath.Join(user, ".codex")
	}
	if !filepath.IsAbs(home) || strings.Contains(strings.Join(args, " "), "model_catalog_json") {
		return args
	}
	cfg, err := os.ReadFile(filepath.Join(home, "config.toml"))
	if (err != nil && !os.IsNotExist(err)) || bytes.Contains(cfg, []byte("model_catalog_json")) {
		return args
	}
	raw, err := os.ReadFile(filepath.Join(home, "models_cache.json"))
	if err != nil {
		return args
	}
	catalog := compatibleCatalog(raw)
	if catalog == nil {
		return args
	}
	dir, err := BinDir()
	if err != nil {
		return args
	}
	tmp, err := os.CreateTemp(dir, ".catalog-*")
	if err != nil {
		return args
	}
	defer os.Remove(tmp.Name())
	path := filepath.Join(dir, "codex-models.json")
	_, writeErr := tmp.Write(catalog)
	if tmp.Close() != nil || writeErr != nil || os.Rename(tmp.Name(), path) != nil {
		return args
	}
	return append(append([]string(nil), args...), "-c", "model_catalog_json="+strconv.Quote(path))
}

func compatibleCatalog(raw []byte) []byte {
	var cache struct {
		Models []map[string]any `json:"models"`
	}
	if json.Unmarshal(raw, &cache) != nil {
		return nil
	}
	var models []map[string]any
	changed := false
	for _, model := range cache.Models {
		if model["visibility"] != "list" {
			continue
		}
		slug, _ := model["slug"].(string)
		if slug == "" {
			return nil
		}
		if model["base_instructions"] == nil {
			messages, _ := model["model_messages"].(map[string]any)
			template, _ := messages["instructions_template"].(string)
			if template == "" {
				return nil
			}
			model["base_instructions"] = template
			changed = true
		}
		for _, key := range []string{"supports_reasoning_summaries", "supports_parallel_tool_calls"} {
			if model[key] == nil {
				model[key] = false
				changed = true
			}
		}
		if levels, ok := model["supported_reasoning_levels"].([]any); ok {
			filtered := make([]any, 0, len(levels))
			for _, level := range levels {
				entry, _ := level.(map[string]any)
				if supportedEffort(entry["effort"]) {
					filtered = append(filtered, level)
				}
			}
			if len(filtered) != len(levels) {
				model["supported_reasoning_levels"] = filtered
				changed = true
			}
		}
		if effort := model["default_reasoning_level"]; effort != nil && !supportedEffort(effort) {
			delete(model, "default_reasoning_level")
			changed = true
		}
		if inputs, ok := model["input_modalities"].([]any); ok {
			filtered := make([]string, 0, len(inputs))
			for _, input := range inputs {
				if input == "text" || input == "image" {
					filtered = append(filtered, input.(string))
				}
			}
			if len(filtered) != len(inputs) {
				model["input_modalities"] = filtered
				changed = true
			}
		}
		models = append(models, model)
	}
	if !changed || len(models) == 0 {
		return nil
	}
	cache.Models = models
	data, _ := json.Marshal(cache)
	return data
}

func supportedEffort(value any) bool {
	switch value {
	case "none", "minimal", "low", "medium", "high", "xhigh":
		return true
	}
	return false
}
