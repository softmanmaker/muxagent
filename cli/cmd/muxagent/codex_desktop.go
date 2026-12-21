package main

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"

	"github.com/LaLanMo/muxagent/cli/internal/codexbridge"
	"github.com/spf13/cobra"
)

// Scope the override to this GUI invocation. In particular, never change
// user PATH, launchd, the registry or the installed Codex executable.
func codexDesktopCmd() *cobra.Command {
	var cli string
	cmd := &cobra.Command{
		Use:   "codex-desktop [--cli PATH] [-- DESKTOP [ARGS...]]",
		Short: "Launch Codex Desktop with local session sharing",
		RunE: func(cmd *cobra.Command, args []string) error {
			if runtime.GOOS == "darwin" && len(args) == 0 {
				args = []string{"/Applications/ChatGPT.app/Contents/MacOS/ChatGPT"}
				if cli == "" {
					cli = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"
				}
			}
			if len(args) == 0 {
				return errors.New("specify the Codex Desktop executable after --")
			}
			if cli == "" {
				cli = "codex"
			}
			real, err := exec.LookPath(cli)
			if err != nil {
				return err
			}
			real, err = filepath.Abs(real)
			if err != nil {
				return err
			}
			self, err := os.Executable()
			if err != nil {
				return err
			}
			gui := exec.CommandContext(cmd.Context(), args[0], args[1:]...)
			gui.Env = append(os.Environ(), "CODEX_CLI_PATH="+self, codexbridge.RealCLI+"="+real)
			gui.Stdout, gui.Stderr = cmd.OutOrStdout(), cmd.ErrOrStderr()
			return gui.Run()
		}}
	cmd.Flags().StringVar(&cli, "cli", "", "Real Codex CLI bundled with the desktop application")
	return cmd
}
