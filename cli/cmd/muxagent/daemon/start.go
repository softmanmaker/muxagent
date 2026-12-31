package daemon

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"time"

	"github.com/LaLanMo/muxagent/cli/internal/auth"
	"github.com/LaLanMo/muxagent/cli/internal/config"
	"github.com/LaLanMo/muxagent/cli/internal/privdir"
	"github.com/LaLanMo/muxagent/cli/internal/relayws"
	"github.com/spf13/cobra"
)

func newStartCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "start",
		Short: "Start daemon in background",
		RunE: func(cmd *cobra.Command, args []string) error {
			// Fast-path existing live daemon before attempting background spawn.
			stale, existingPID, err := config.IsLockStale()
			if err != nil {
				return err
			}
			if existingPID != 0 && !stale {
				return fmt.Errorf("daemon already running (pid %d)", existingPID)
			}
			if stale {
				if err := config.CleanStaleLock(); err != nil {
					return fmt.Errorf("clean stale lock: %w", err)
				}
			}

			cfg, err := config.LoadEffective()
			if err != nil {
				return fmt.Errorf("load config: %w", err)
			}
			pair := !auth.HasCredentials()
			if !pair {
				creds, _, _, err := auth.LoadCredentials()
				if err != nil {
					return fmt.Errorf("credentials check failed: %w; run muxagent auth login --force to pair again", err)
				}
				err = relayws.CheckPairing(cmd.Context(), cfg.RelayURL, creds.MachineID)
				if cmd.Context().Err() != nil {
					return cmd.Context().Err()
				}
				if errors.Is(err, relayws.ErrMachineRevoked) {
					fmt.Fprintln(cmd.OutOrStdout(), "Machine pairing revoked. Scan again to reconnect.")
					pair = true
				} else if err != nil {
					fmt.Fprintf(cmd.ErrOrStderr(), "Could not confirm pairing (%v). Keeping credentials and retrying in the background.\n", err)
				}
			}
			if pair {
				fmt.Fprintln(cmd.OutOrStdout(), "Starting authentication...")
				httpURL := relayws.HTTPURLFromWS(cfg.RelayURL)
				relaySignPub, err := config.ResolveRelaySigningPublicKey(httpURL, cfg.RelaySigningPublicKey)
				if err != nil {
					return err
				}
				flow := auth.NewAuthFlow(httpURL, relaySignPub)
				if _, err := flow.RunAuthFlow(cmd.Context(), func(qrURL string) error {
					fmt.Println("Scan this QR code with the muxagent mobile app:")
					if err := auth.QRTerminalOutput(os.Stdout, qrURL); err != nil {
						fmt.Println("(Could not display QR code)")
					}
					fmt.Printf("\nOr open this URL manually:\n%s\n\n", qrURL)
					if err := auth.CopyToClipboard(qrURL); err == nil {
						fmt.Println("(Copied to clipboard)")
					}
					fmt.Println("Waiting for approval...")
					return nil
				}); err != nil {
					return fmt.Errorf("authentication failed: %w", err)
				}
				fmt.Println("Authentication successful!")
			}

			exe, err := os.Executable()
			if err != nil {
				return fmt.Errorf("resolve executable: %w", err)
			}

			logPath, logFile, err := openDaemonLogFile()
			if err != nil {
				return err
			}
			defer logFile.Close()

			child := exec.Command(exe, "daemon", "start-sync")
			child.Stdout = logFile
			child.Stderr = logFile
			child.Stdin = nil
			child.SysProcAttr = daemonSysProcAttr()

			if err := child.Start(); err != nil {
				return fmt.Errorf("start daemon process: %w", err)
			}
			childPID := child.Process.Pid
			_ = child.Process.Release()

			readyState, err := waitForDaemonReady(childPID, 10*time.Second)
			if err != nil {
				return fmt.Errorf("daemon failed to start: %w (see log: %s)", err, logPath)
			}

			statePath, err := config.StatePath()
			if err != nil {
				statePath = "(unknown state path)"
			}

			fmt.Fprintf(cmd.OutOrStdout(), "Daemon started at %s (state: %s)\n", readyState.Address, statePath)
			return nil
		},
	}
}

func openDaemonLogFile() (string, *os.File, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", nil, fmt.Errorf("resolve home dir: %w", err)
	}
	logPath := filepath.Join(home, ".muxagent", "daemon.log")
	if err := privdir.Ensure(filepath.Dir(logPath)); err != nil {
		return "", nil, fmt.Errorf("create daemon log dir: %w", err)
	}
	f, err := os.OpenFile(logPath, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return "", nil, fmt.Errorf("open daemon log file: %w", err)
	}
	return logPath, f, nil
}

func waitForDaemonReady(expectedPID int, timeout time.Duration) (config.DaemonState, error) {
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if !isPIDAlive(expectedPID) {
			return config.DaemonState{}, fmt.Errorf("daemon process %d exited during startup", expectedPID)
		}

		state, err := config.LoadState()
		if err == nil && state.PID == expectedPID && isDaemonHealthy(state) {
			return state, nil
		}
		if err != nil && !os.IsNotExist(err) {
			return config.DaemonState{}, fmt.Errorf("load daemon state: %w", err)
		}

		time.Sleep(100 * time.Millisecond)
	}
	return config.DaemonState{}, fmt.Errorf("timeout waiting for daemon readiness")
}

func isDaemonHealthy(state config.DaemonState) bool {
	return probeDaemonState(state) == nil
}

func probeDaemonState(state config.DaemonState) error {
	return probeDaemonDesktop(state, nil)
}

// DesktopShared checks the daemon's completed handshake without connecting
// another peer to the desktop's single-client pipe.
func DesktopShared() bool {
	state, err := config.LoadState()
	var desktop string
	return err == nil && probeDaemonDesktop(state, &desktop) == nil && desktop == "shared"
}

func probeDaemonDesktop(state config.DaemonState, desktop *string) error {
	token, err := state.GetToken()
	if err != nil {
		return err
	}

	req, err := http.NewRequestWithContext(
		context.Background(),
		http.MethodGet,
		fmt.Sprintf("http://%s/health", state.Address),
		nil,
	)
	if err != nil {
		return err
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}

	client := &http.Client{Timeout: 500 * time.Millisecond}
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("health failed: %s", resp.Status)
	}
	var health struct {
		Status     string `json:"status"`
		InstanceID string `json:"instance_id"`
		Desktop    string `json:"codex_desktop"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&health); err != nil {
		return fmt.Errorf("decode health: %w", err)
	}
	if state.InstanceID != "" && health.InstanceID != "" && health.InstanceID != state.InstanceID {
		return fmt.Errorf("daemon instance mismatch")
	}
	if desktop != nil {
		*desktop = health.Desktop
	}
	return nil
}

func isPIDAlive(pid int) bool { return config.ProcessAlive(pid) }
