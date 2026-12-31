package main

import (
	"os"
	"path/filepath"
	"runtime"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestDesktopLaunchArgs(t *testing.T) {
	const flag = "--do-not-de-elevate"
	require.Empty(t, desktopLaunchArgs(nil, false))
	require.Equal(t, []string{flag}, desktopLaunchArgs(nil, true))
	custom := []string{"--profile", "my profile"}
	require.Equal(t, custom, desktopLaunchArgs(custom, false))
	require.Equal(t, []string{flag, "--profile", "my profile"}, desktopLaunchArgs(custom, true))
	require.Equal(t, []string{flag}, desktopLaunchArgs([]string{flag}, true))
}

func TestCodexDesktopExplicitPaths(t *testing.T) {
	exe, err := os.Executable()
	require.NoError(t, err)
	args := []string{"custom desktop", "--profile", "my profile"}
	got, cli, err := desktopPaths(t.Context(), args, exe)
	require.NoError(t, err)
	require.Equal(t, args, got)
	require.Equal(t, exe, cli)
}

func TestCodexDesktopStore(t *testing.T) {
	if runtime.GOOS != "windows" || os.Getenv("MUXAGENT_TEST_CODEX_STORE") != "1" {
		t.Skip("requires the installed OpenAI.Codex Store package")
	}
	args, cli, err := desktopPaths(t.Context(), nil, "")
	require.NoError(t, err)
	require.Len(t, args, 1)
	require.FileExists(t, args[0])
	require.Equal(t, filepath.Join(filepath.Dir(args[0]), "resources", "codex.exe"), cli)
	require.FileExists(t, cli)
	t.Logf("desktop %s, CLI %s", args[0], cli)

	override, err := os.Executable()
	require.NoError(t, err)
	got, cli, err := desktopPaths(t.Context(), nil, override)
	require.NoError(t, err)
	require.Equal(t, args, got)
	require.Equal(t, override, cli)
}
