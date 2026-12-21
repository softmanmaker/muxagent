package daemon

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"time"

	"github.com/LaLanMo/muxagent/cli/internal/config"
)

// WatchForDesktop runs only in the initialized desktop bridge. The normal
// ensure command serializes launches and reuses an already healthy daemon.
// Never write its JSON (which includes a control token) to desktop stdio.
func WatchForDesktop(ctx context.Context) {
	watchDaemon(ctx, config.LoadState, isPIDAlive, func() error {
		cmd := newEnsureCmd()
		cmd.SetOut(io.Discard)
		cmd.SetErr(io.Discard)
		cmd.SetContext(ctx)
		return cmd.RunE(cmd, nil)
	}, func(ctx context.Context, delay time.Duration) bool {
		timer := time.NewTimer(delay)
		defer timer.Stop()
		select {
		case <-ctx.Done():
			return false
		case <-timer.C:
			return true
		}
	})
}

func watchDaemon(ctx context.Context, load func() (config.DaemonState, error), alive func(int) bool, ensure func() error, wait func(context.Context, time.Duration) bool) {
	watching := false
	delay := time.Second
	for ctx.Err() == nil {
		if watching {
			state, err := load()
			// Clean shutdown removes the state file. A crash leaves a dead PID.
			if errors.Is(err, os.ErrNotExist) {
				return
			}
			if err != nil || alive(state.PID) {
				if !wait(ctx, 5*time.Second) {
					return
				}
				continue
			}
		}
		watching = false
		if err := ensure(); err != nil {
			fmt.Fprintf(os.Stderr, "MuxAgent daemon unavailable: %v (retry in %s)\n", err, delay)
			if !wait(ctx, delay) {
				return
			}
			delay = min(30*time.Second, delay*2)
			continue
		}
		watching = true
		delay = time.Second
		if !wait(ctx, 5*time.Second) {
			return
		}
	}
}
