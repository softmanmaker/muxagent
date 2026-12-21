package daemon

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"time"

	"github.com/LaLanMo/muxagent/cli/internal/config"
	"github.com/spf13/cobra"
)

func newStatusCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "status",
		Short: "Check daemon status",
		RunE: func(cmd *cobra.Command, args []string) error {
			state, err := config.LoadState()
			if err != nil {
				if os.IsNotExist(err) {
					fmt.Fprintln(cmd.OutOrStdout(), "Daemon is not running (no state file)")
					return nil
				}
				return err
			}

			// Validate PID is actually running
			if state.PID > 0 && !isProcessAlive(state.PID) {
				fmt.Fprintf(cmd.OutOrStdout(), "Daemon is not running (stale state, pid %d dead)\n", state.PID)
				return nil
			}

			// Check health endpoint
			token, err := state.GetToken()
			if err != nil {
				return fmt.Errorf("daemon has incompatible state format, run: muxagent daemon stop and follow its output")
			}

			req, err := http.NewRequestWithContext(context.Background(), http.MethodGet, fmt.Sprintf("http://%s/health", state.Address), nil)
			if err != nil {
				return err
			}
			req.Header.Set("Authorization", "Bearer "+token)
			client := &http.Client{Timeout: 5 * time.Second}
			resp, err := client.Do(req)
			if err != nil {
				fmt.Fprintf(cmd.OutOrStdout(), "Daemon is not responding (pid %d)\n", state.PID)
				return nil
			}
			defer resp.Body.Close()

			var health struct {
				Transport  string `json:"transport"`
				Desktop    string `json:"codex_desktop"`
				RelayState string `json:"relay_state"`
				PhoneState string `json:"phone_state"`
			}
			_ = json.NewDecoder(resp.Body).Decode(&health)
			// Calculate uptime
			uptime := ""
			if state.StartTime != "" {
				startTime, err := time.Parse(time.RFC3339, state.StartTime)
				if err == nil {
					uptime = formatDuration(time.Since(startTime))
				}
			}

			fmt.Fprintln(cmd.OutOrStdout(), "Daemon is running")
			fmt.Fprintf(cmd.OutOrStdout(), "  Address: %s\n", state.Address)
			if health.Desktop != "" {
				fmt.Fprintf(cmd.OutOrStdout(), "  Codex Desktop: %s\n", health.Desktop)
			}
			if state.RelayURL != "" {
				fmt.Fprintf(cmd.OutOrStdout(), "  Relay URL: %s\n  Relay source: %s\n  Relay signing key source: %s\n", state.RelayURL, state.RelaySource, state.RelayKeySource)
			}
			if health.RelayState != "" {
				fmt.Fprintf(cmd.OutOrStdout(), "  Relay: %s\n", health.RelayState)
				if health.RelayState == "revoked" {
					fmt.Fprintln(cmd.OutOrStdout(), "  Run muxagent daemon stop, then muxagent daemon start to pair again.")
				}
			}
			if health.PhoneState != "" {
				fmt.Fprintf(cmd.OutOrStdout(), "  Phone state: %s\n", health.PhoneState)
			}
			if health.Transport != "" {
				fmt.Fprintf(cmd.OutOrStdout(), "  Phone:   %s\n", health.Transport)
			}
			if state.PID > 0 {
				fmt.Fprintf(cmd.OutOrStdout(), "  PID:     %d\n", state.PID)
			}
			if uptime != "" {
				fmt.Fprintf(cmd.OutOrStdout(), "  Uptime:  %s\n", uptime)
			}
			if state.StartedWithCLIVersion != "" {
				fmt.Fprintf(cmd.OutOrStdout(), "  Version: %s\n", state.StartedWithCLIVersion)
			}
			return nil
		},
	}
}

func isProcessAlive(pid int) bool { return config.ProcessAlive(pid) }

func formatDuration(d time.Duration) string {
	days := int(d.Hours() / 24)
	hours := int(d.Hours()) % 24
	minutes := int(d.Minutes()) % 60
	seconds := int(d.Seconds()) % 60

	if days > 0 {
		return fmt.Sprintf("%dd %dh %dm", days, hours, minutes)
	}
	if hours > 0 {
		return fmt.Sprintf("%dh %dm %ds", hours, minutes, seconds)
	}
	if minutes > 0 {
		return fmt.Sprintf("%dm %ds", minutes, seconds)
	}
	return fmt.Sprintf("%ds", seconds)
}
