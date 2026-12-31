package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"time"

	"github.com/LaLanMo/muxagent/cli/cmd/muxagent/daemon"
	"github.com/LaLanMo/muxagent/cli/internal/codexbridge"
	"github.com/spf13/cobra"
)

// Read the registered package rather than guessing a versioned WindowsApps
// directory. Some releases ship both Codex.exe and ChatGPT.exe.
func windowsCodexDesktop(ctx context.Context) (string, error) {
	shell := filepath.Join(os.Getenv("SystemRoot"), "System32", "WindowsPowerShell", "v1.0", "powershell.exe")
	const query = `$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$pkg = Get-AppxPackage -Name OpenAI.Codex | Select-Object -First 1
if ($pkg) {
  $app = ($pkg | Get-AppxPackageManifest).Package.Applications.Application |
    Where-Object Id -eq 'App' | Select-Object -First 1
  if ($app.Executable) { Join-Path $pkg.InstallLocation $app.Executable }
}`
	out, err := exec.CommandContext(ctx, shell, "-NoProfile", "-NonInteractive", "-Command", query).Output()
	if err != nil {
		return "", fmt.Errorf("query OpenAI.Codex package: %w", err)
	}
	path := strings.TrimSpace(string(out))
	if !filepath.IsAbs(path) {
		return "", errors.New("OpenAI.Codex desktop entry not found")
	}
	return exec.LookPath(path)
}

func desktopPaths(ctx context.Context, args []string, cli string) ([]string, string, error) {
	if len(args) == 0 {
		switch runtime.GOOS {
		case "windows":
			gui, err := windowsCodexDesktop(ctx)
			if err != nil {
				return nil, "", fmt.Errorf("%w; specify the Codex Desktop executable after --", err)
			}
			args = []string{gui}
			if cli == "" {
				cli = filepath.Join(filepath.Dir(gui), "resources", "codex.exe")
			}
		case "darwin":
			args = []string{"/Applications/ChatGPT.app/Contents/MacOS/ChatGPT"}
			if cli == "" {
				cli = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"
			}
		default:
			return nil, "", errors.New("specify the Codex Desktop executable after --")
		}
	}
	if cli == "" {
		cli = "codex"
	}
	real, err := exec.LookPath(cli)
	if err != nil {
		return nil, "", fmt.Errorf("locate Codex CLI (use --cli PATH): %w", err)
	}
	real, err = filepath.Abs(real)
	return args, real, err
}

func desktopLaunchArgs(args []string, elevated bool) []string {
	// Electron can relaunch through the shell and lose both the caller's
	// elevation and its per-launch CODEX_CLI_PATH. Preserve an already
	// elevated launch on the first invocation, before any user arguments.
	const keepElevation = "--do-not-de-elevate"
	if !elevated || slices.Contains(args, keepElevation) {
		return args
	}
	return append([]string{keepElevation}, args...)
}

// Scope the override to this GUI invocation. In particular, never change
// user PATH, launchd, the registry or the installed Codex executable.
func codexDesktopCmd() *cobra.Command {
	var cli string
	cmd := &cobra.Command{
		Use:   "codex-desktop [--cli PATH] [-- DESKTOP [ARGS...]]",
		Short: "Launch Codex Desktop with local session sharing",
		RunE: func(cmd *cobra.Command, args []string) error {
			args, real, err := desktopPaths(cmd.Context(), args, cli)
			if err != nil {
				return err
			}
			self, err := os.Executable()
			if err != nil {
				return err
			}
			gui := exec.CommandContext(cmd.Context(), args[0], desktopLaunchArgs(args[1:], desktopLauncherElevated())...)
			gui.Env = append(os.Environ(), "CODEX_CLI_PATH="+self, codexbridge.RealCLI+"="+real)
			gui.Stdout, gui.Stderr = cmd.OutOrStdout(), cmd.ErrOrStderr()
			if err := gui.Start(); err != nil {
				return err
			}
			// A second Electron launch may just activate the original window.
			// Never report that as a successful shared launch.
			exit := make(chan error, 1)
			go func() { exit <- gui.Wait() }()
			ticker := time.NewTicker(time.Second)
			defer ticker.Stop()
			warning := time.NewTimer(20 * time.Second)
			defer warning.Stop()
			const hint = "Codex Desktop sharing not confirmed. Finish active turns, quit Desktop from the tray, then run muxagent codex-desktop again. Check muxagent daemon status for 'Codex Desktop: shared'."
			for {
				select {
				case err := <-exit:
					if err == nil && !daemon.DesktopShared() {
						return errors.New(hint)
					}
					return err
				case <-warning.C:
					fmt.Fprintln(cmd.ErrOrStderr(), hint)
				case <-ticker.C:
					if daemon.DesktopShared() {
						fmt.Fprintln(cmd.OutOrStdout(), "Codex Desktop: shared")
						ticker.Stop()
						warning.Stop()
						return <-exit
					}
				}
			}
		}}
	cmd.Flags().StringVar(&cli, "cli", "", "Real Codex CLI bundled with the desktop application")
	return cmd
}
