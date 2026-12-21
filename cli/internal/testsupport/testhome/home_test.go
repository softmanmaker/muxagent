package testhome

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestSetOverridesInheritedPathsAndRestoresThem(t *testing.T) {
	parent := t.TempDir()
	child := t.TempDir()
	keys := []string{"HOME", "USERPROFILE", "CODEX_HOME", "COPILOT_HOME", "CLAUDE_CONFIG_DIR", "XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "APPDATA", "LOCALAPPDATA"}
	overrides := []string{"MUXAGENT_TASK_HOME", "MUXAGENT_TASKCONFIG_ROOT"}
	for _, key := range append(keys, overrides...) {
		t.Setenv(key, parent)
	}
	t.Run("isolated", func(t *testing.T) {
		Set(t, child)
		for _, key := range overrides {
			require.Empty(t, os.Getenv(key), key)
		}
		home, err := os.UserHomeDir()
		require.NoError(t, err)
		require.Equal(t, child, home)
		for _, key := range keys {
			relative, err := filepath.Rel(child, os.Getenv(key))
			require.NoError(t, err)
			require.True(t, filepath.IsLocal(relative), key)
		}
	})
	for _, key := range append(keys, overrides...) {
		require.Equal(t, parent, os.Getenv(key), key)
	}
}
