// Package testhome isolates CLI tests and their child processes from the
// developer's config, session catalogs, provider histories and IPC endpoints.
package testhome

import (
	"path/filepath"
	"testing"
)

// Set must run before constructing a manager or starting a subprocess.
// Tests that need a specific provider fixture can override it afterwards.
func Set(t testing.TB, home string) {
	t.Helper()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	t.Setenv("MUXAGENT_TASKCONFIG_ROOT", "")
	t.Setenv("MUXAGENT_TASK_HOME", "")
	for key, dir := range map[string]string{
		"CODEX_HOME":        ".codex",
		"COPILOT_HOME":      ".copilot",
		"CLAUDE_CONFIG_DIR": ".claude",
		"XDG_DATA_HOME":     ".local/share",
		"XDG_CONFIG_HOME":   ".config",
		"XDG_CACHE_HOME":    ".cache",
		"APPDATA":           "AppData/Roaming",
		"LOCALAPPDATA":      "AppData/Local",
	} {
		t.Setenv(key, filepath.Join(home, filepath.FromSlash(dir)))
	}
}
