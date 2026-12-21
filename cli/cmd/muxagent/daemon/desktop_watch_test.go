package daemon

import (
	"context"
	"github.com/LaLanMo/muxagent/cli/internal/config"
	"github.com/stretchr/testify/require"
	"os"
	"testing"
	"time"
)

func TestWatchDaemonRestartAfterCrashOnly(t *testing.T) {
	starts, checks := 0, 0
	watchDaemon(context.Background(), func() (config.DaemonState, error) {
		checks++
		switch checks {
		case 1:
			return config.DaemonState{PID: 11}, nil
		case 2:
			return config.DaemonState{PID: 12}, nil
		default:
			return config.DaemonState{}, os.ErrNotExist
		}
	}, func(pid int) bool { return pid == 11 }, func() error { starts++; return nil }, func(context.Context, time.Duration) bool { return checks < 5 })
	require.Equal(t, 2, starts)
	require.Equal(t, 3, checks)
}
func TestWatchDaemonBackoff(t *testing.T) {
	var delays []time.Duration
	watchDaemon(context.Background(), config.LoadState, isPIDAlive, func() error { return os.ErrPermission }, func(_ context.Context, d time.Duration) bool {
		delays = append(delays, d)
		return len(delays) < 7
	})
	require.Equal(t, []time.Duration{time.Second, 2 * time.Second, 4 * time.Second, 8 * time.Second, 16 * time.Second, 30 * time.Second, 30 * time.Second}, delays)
}
