package appserver

import (
	"bytes"
	"context"
	"io"
	"path/filepath"
	"testing"

	"github.com/LaLanMo/muxagent/cli/internal/testsupport/testhome"
)

func TestNewCmdDoesNotExposeLegacyWorkDirFlag(t *testing.T) {
	cmd := NewCmd()
	if flag := cmd.Flags().Lookup("workdir"); flag != nil {
		t.Fatalf("workdir flag unexpectedly present")
	}
}

func TestNewCmdKeepsHiddenStateDirFlag(t *testing.T) {
	cmd := NewCmd()
	flag := cmd.PersistentFlags().Lookup("state-dir")
	if flag == nil {
		t.Fatalf("state-dir flag missing")
	}
	if !flag.Hidden {
		t.Fatalf("state-dir flag should stay hidden")
	}
}

func TestNewCmdRunsV2WithStateDirAndEOF(t *testing.T) {
	testhome.Set(t, t.TempDir())
	// The real daemon launcher re-execs os.Executable(), which here would
	// launch another copy of this test suite instead of the CLI.
	ensureCalls := 0
	cmd := newCmd(func(context.Context, io.Writer) { ensureCalls++ })
	cmd.SetArgs([]string{"--state-dir", filepath.Join(t.TempDir(), "appserver")})
	cmd.SetIn(bytes.NewReader(nil))
	cmd.SetOut(io.Discard)

	if err := cmd.Execute(); err != nil {
		t.Fatalf("execute: %v", err)
	}
	if ensureCalls != 1 {
		t.Fatalf("daemon ensure called %d times, want once", ensureCalls)
	}
}
