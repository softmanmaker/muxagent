package manager

import (
	"context"
	"path/filepath"
	"testing"

	"github.com/LaLanMo/muxagent/cli/internal/config"
	"github.com/LaLanMo/muxagent/cli/internal/domain"
	"github.com/stretchr/testify/require"
)

type archiveList []string

func (a archiveList) ArchivedSessions(context.Context) ([]string, error) { return a, nil }

func TestArchiveCatalogAndRestore(t *testing.T) {
	path := filepath.Join(t.TempDir(), "snapshots.json")
	store := newSessionSnapshotStore(path)
	m := &Manager{snapshotStore: store, sessionRuntime: make(map[string]config.RuntimeID)}
	require.NoError(t, store.Put("codex", "s", sessionSnapshot{Title: "stale"}))
	require.Empty(t, m.catalogResult(context.Background(), archiveList{"s"}, nil, config.RuntimeCodex))
	require.NoError(t, store.Load())
	require.Equal(t, []string{"s"}, m.RemovedSessions("codex"))
	require.NoError(t, m.DeleteSession(context.Background(), "codex", "s"))
	require.Empty(t, m.mergeResolvedSessionsWithSnapshots(nil, config.RuntimeCodex, []string{"s"}))
	restored := []domain.SessionSummary{{SessionID: "s", Title: "restored", Runtime: "codex"}}
	require.Len(t, m.catalogResult(context.Background(), archiveList{}, restored, config.RuntimeCodex), 1)
	require.Empty(t, m.RemovedSessions("codex"))
	require.NoError(t, m.DeleteSession(context.Background(), string(config.RuntimeClaudeCode), "missing"))
	require.Empty(t, m.mergeListedSessionsWithSnapshots([]domain.SessionSummary{{SessionID: "missing"}}, config.RuntimeClaudeCode))
}
