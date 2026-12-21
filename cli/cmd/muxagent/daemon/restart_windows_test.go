package daemon

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"testing"

	"github.com/stretchr/testify/require"
	"golang.org/x/sys/windows"
)

// Start through a fresh CMD console, then let it exit before the parent
// checks daemon status. Scope the executable lookup to the test binary.
func init() {
	restartLauncher = func(ctx context.Context, bin string) *exec.Cmd {
		cmd := exec.CommandContext(ctx, "cmd.exe", "/d", "/c", filepath.Base(bin), "daemon", "start")
		cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: windows.CREATE_NEW_CONSOLE, HideWindow: true}
		cmd.Env = append(os.Environ(), "PATH="+filepath.Dir(bin)+";"+os.Getenv("PATH"))
		return cmd
	}
}

func TestDaemonDetachedFromConsole(t *testing.T) {
	flags := daemonSysProcAttr().CreationFlags
	require.NotZero(t, flags&windows.CREATE_NO_WINDOW)
	require.Zero(t, flags&(windows.CREATE_NEW_CONSOLE|windows.DETACHED_PROCESS))
}
