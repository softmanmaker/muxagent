package main

import (
	"context"
	"fmt"
	"os"
	"os/signal"
	"syscall"

	"github.com/LaLanMo/muxagent/cli/cmd/muxagent/daemon"
	"github.com/LaLanMo/muxagent/cli/cmd/muxagent/update"
	"github.com/LaLanMo/muxagent/cli/internal/codexbridge"
)

func main() {
	if cli := os.Getenv(codexbridge.RealCLI); cli != "" {
		ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
		defer cancel()
		if err := codexbridge.Run(ctx, cli, os.Args[1:], daemon.WatchForDesktop); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		return
	}
	update.CleanupUpdatedBackup()
	Execute()
}
