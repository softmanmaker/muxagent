package scripts

import (
	"crypto/sha256"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

// Copies of this test executable simulate both versions in a private directory.
// Never call the installed CLI or touch the user's daemon.
func TestMain(m *testing.M) {
	exe, _ := os.Executable()
	base := filepath.Base(exe)
	if base != "muxagent.exe" && base != "upgrade.exe" {
		os.Exit(m.Run())
	}
	dir := filepath.Dir(exe)
	read := func(name string) string {
		data, _ := os.ReadFile(filepath.Join(dir, name))
		return string(data)
	}
	version := "old"
	if strings.HasSuffix(read(base), "new-version") {
		version = "new"
	}
	cmd := strings.Join(os.Args[1:], " ")
	f, err := os.OpenFile(filepath.Join(dir, "calls"), os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		os.Exit(2)
	}
	fmt.Fprintln(f, version, cmd)
	f.Close()
	switch cmd {
	case "--version":
		fmt.Println("muxagent version", version)
	case "daemon stop":
		if read("scenario") == "timeout" {
			fmt.Println("Daemon acknowledged stop but process did not exit")
		} else {
			fmt.Println("Daemon stopped")
		}
	case "daemon ensure":
		if version == "new" && read("scenario") == "rollback" {
			os.Exit(1)
		}
		fmt.Println("private-response")
	case "daemon status":
		fmt.Println("Daemon is running")
		if strings.Contains(read("calls"), "new desktop-test") {
			fmt.Println("  Codex Desktop: shared")
		}
	case "desktop-test":
		return
	case "hold":
		time.Sleep(30 * time.Second)
	default:
		os.Exit(3)
	}
	os.Exit(0)
}

func TestWindowsUpgrade(t *testing.T) {
	exe, err := os.Executable()
	require.NoError(t, err)
	data, err := os.ReadFile(exe)
	require.NoError(t, err)
	script, err := filepath.Abs("upgrade.ps1")
	require.NoError(t, err)
	for _, scenario := range []string{"success", "rollback", "timeout", "desktop", "manual", "missing", "mismatch", "changed", "same"} {
		t.Run(scenario, func(t *testing.T) {
			dir := filepath.Join(t.TempDir(), "升级 test")
			require.NoError(t, os.Mkdir(dir, 0o755))
			old := filepath.Join(dir, "muxagent.exe")
			newPath := filepath.Join(dir, "upgrade.exe")
			require.NoError(t, os.WriteFile(old, data, 0o755))
			payload := append(data, []byte("new-version")...)
			if scenario == "same" {
				payload = data
			}
			require.NoError(t, os.WriteFile(newPath, payload, 0o755))
			mark := newPath + ":Zone.Identifier"
			if scenario != "rollback" && scenario != "timeout" && scenario != "manual" {
				require.NoError(t, os.WriteFile(mark, []byte("[ZoneTransfer]\r\nZoneId=3\r\n"), 0o600))
			}
			require.NoError(t, os.WriteFile(filepath.Join(dir, "scenario"), []byte(scenario), 0o600))
			if scenario == "success" {
				holder := exec.Command(old, "hold")
				require.NoError(t, holder.Start())
				defer func() { holder.Process.Kill(); holder.Wait() }()
			}
			cmd := exec.Command("powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "RemoteSigned", "-File", script, "-InstallDir", dir, "-DelaySeconds", "2")
			desktop := scenario == "desktop" || scenario == "manual"
			switch scenario {
			case "success", "changed":
				cmd.Args = append(cmd.Args, "-ExpectedSha256", fmt.Sprintf("%x", sha256.Sum256(payload)))
			case "mismatch":
				cmd.Args = append(cmd.Args, "-ExpectedSha256", strings.Repeat("0", 64))
			}
			if desktop {
				cmd = exec.Command("powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "RemoteSigned", "-File", "testdata/desktop-upgrade.ps1", script, dir, fmt.Sprintf("%x", sha256.Sum256(payload)))
				if scenario == "manual" {
					cmd.Args = append(cmd.Args, "-Manual")
				}
			}
			output, err := cmd.CombinedOutput()
			if scenario == "missing" || scenario == "mismatch" {
				require.Error(t, err)
				require.Contains(t, strings.ToLower(string(output)), "sha256")
				require.NoFileExists(t, filepath.Join(dir, "calls"))
				_, err = os.ReadFile(mark)
				require.NoError(t, err)
				return
			}
			require.NoError(t, err, string(output))
			if scenario == "changed" {
				require.NoError(t, os.WriteFile(newPath, data, 0o755))
			}
			read := func(name string) string { b, _ := os.ReadFile(filepath.Join(dir, name)); return string(b) }
			if !desktop {
				require.NotContains(t, read("calls"), "daemon stop")
			}
			require.Eventually(t, func() bool {
				log := read("upgrade.log")
				return strings.Contains(log, "Upgrade successful") || strings.Contains(log, "ERROR:")
			}, 20*time.Second, 100*time.Millisecond, "launcher: %s", output)
			log, calls := read("upgrade.log"), read("calls")
			require.NotContains(t, log, "private-response")
			if scenario == "success" || scenario == "same" {
				require.Contains(t, log, "Removed download mark")
				_, err = os.ReadFile(old + ":Zone.Identifier")
				require.ErrorIs(t, err, os.ErrNotExist)
			}
			switch scenario {
			case "changed":
				require.Contains(t, log, "SHA256 mismatch")
				require.Empty(t, calls)
			case "same":
				require.Contains(t, log, "Upgrade successful")
			case "desktop", "manual":
				require.Contains(t, log, "Codex Desktop: shared", log)
				require.Contains(t, calls, "old daemon stop\nnew daemon ensure\nnew daemon status\nnew desktop-test\nnew daemon status")
			case "success":
				require.Contains(t, log, "Upgrade successful", log)
				require.Contains(t, calls, "old daemon stop\nnew daemon ensure\nnew daemon status")
				require.NoFileExists(t, newPath)
			case "rollback":
				require.Contains(t, log, "Previous daemon restored", log)
				require.Contains(t, calls, "old daemon ensure\nold daemon status")
				require.FileExists(t, newPath)
			case "timeout":
				require.Contains(t, log, "shutdown not confirmed", log)
				require.NotContains(t, calls, "daemon ensure")
				require.FileExists(t, newPath)
			}
		})
	}
}
