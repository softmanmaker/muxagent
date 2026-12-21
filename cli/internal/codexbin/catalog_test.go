package codexbin

import (
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"testing"

	"github.com/LaLanMo/muxagent/cli/internal/testsupport/testhome"
	"github.com/stretchr/testify/require"
)

func TestCatalogArgs(t *testing.T) {
	home := t.TempDir()
	testhome.Set(t, home)
	t.Setenv("CODEX_HOME", home)
	path := filepath.Join(home, "models_cache.json")
	raw := []byte(`{"models":[
		{"slug":"private","visibility":"hide"},
		{"slug":"current","visibility":"list","model_messages":{"instructions_template":"test"},
		 "input_modalities":["text","image","audio"],"default_reasoning_level":"max",
		 "supported_reasoning_levels":[{"effort":"medium"},{"effort":"max"}]}
	]}`)
	require.NoError(t, os.WriteFile(path, raw, 0o600))
	args := CatalogArgs(nil, nil)
	require.Len(t, args, 2)
	require.Equal(t, "-c", args[0])
	require.Contains(t, args[1], "model_catalog_json=")
	dest := filepath.Join(home, ".muxagent", "bin", "codex-models.json")
	converted, err := os.ReadFile(dest)
	require.NoError(t, err)
	if runtime.GOOS != "windows" {
		info, err := os.Stat(dest)
		require.NoError(t, err)
		require.Equal(t, os.FileMode(0o600), info.Mode().Perm())
	}
	var data struct {
		Models []map[string]any `json:"models"`
	}
	require.NoError(t, json.Unmarshal(converted, &data))
	require.Len(t, data.Models, 1)
	m := data.Models[0]
	require.Equal(t, "current", m["slug"])
	require.Equal(t, "test", m["base_instructions"])
	require.Equal(t, []any{"text", "image"}, m["input_modalities"])
	require.NotContains(t, string(converted), "max")
	require.Nil(t, compatibleCatalog(converted))
	original, err := os.ReadFile(path)
	require.NoError(t, err)
	require.Equal(t, raw, original)
	require.Equal(t, args, CatalogArgs(args, nil))
	require.NoError(t, os.WriteFile(filepath.Join(home, "config.toml"), []byte(`model_catalog_json = "custom.json"`), 0o600))
	require.Empty(t, CatalogArgs(nil, nil))
}
