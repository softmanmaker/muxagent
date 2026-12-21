package manager

import (
	"context"
	"errors"
	"log"

	"github.com/LaLanMo/muxagent/cli/internal/config"
	"github.com/LaLanMo/muxagent/cli/internal/domain"
	"github.com/google/uuid"
)

// Keep only an explicit removal marker, never the old title, path or options.
func (s *sessionSnapshotStore) markRemoved(runtime, id string, removed bool) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	rows := s.ensureRuntimeSnapshotsLocked(runtime)
	old, exists := rows[id]
	if removed {
		rows[id] = sessionSnapshot{Removed: true}
	} else {
		delete(rows, id)
	}
	if err := s.saveLocked(); err != nil {
		if exists {
			rows[id] = old
		} else {
			delete(rows, id)
		}
		return err
	}
	return nil
}

func (m *Manager) RemovedSessions(runtime string) []string {
	if m.snapshotStore == nil {
		return nil
	}
	var ids []string
	m.snapshotStore.mu.RLock()
	defer m.snapshotStore.mu.RUnlock()
	for name, rows := range m.snapshotStore.snapshots {
		if runtime != "" && runtime != name {
			continue
		}
		for id, row := range rows {
			if row.Removed {
				ids = append(ids, id)
			}
		}
	}
	return ids
}

func (m *Manager) DeleteSession(ctx context.Context, runtime, id string) error {
	rid := config.RuntimeID(runtime)
	if rid == config.RuntimeCodex {
		m.catalogMu.Lock()
		defer m.catalogMu.Unlock()
	}
	if m.snapshotStore == nil || id == "" || !supportsManagedRuntime(rid) {
		return errors.New("session storage unavailable")
	}
	if old, ok := m.snapshotStore.Get(runtime, id); ok && old.Removed {
		return nil
	}
	if known := m.resolveRuntimeID(id, ""); known != "" && known != rid {
		return errors.New("session runtime mismatch")
	}
	// Only native UUIDs can identify an archivable Codex thread. Legacy or
	// synthetic records can still be removed from MuxAgent without calling Codex.
	if _, parseErr := uuid.Parse(id); rid == config.RuntimeCodex && parseErr == nil {
		client, _, err := m.ensureRuntime(ctx, runtime, "")
		if err != nil {
			return err
		}
		archiver, ok := client.(interface {
			ArchiveSession(context.Context, string) error
		})
		if !ok {
			return errors.New("Codex archive unavailable")
		}
		if err = archiver.ArchiveSession(ctx, id); err != nil {
			return err
		}
	}
	if err := m.snapshotStore.markRemoved(runtime, id, true); err != nil {
		return err
	}
	m.mu.Lock()
	delete(m.sessionRuntime, id)
	m.mu.Unlock()
	return nil
}

// Missing list entries alone are not evidence of deletion. Only trust
// explicit archived IDs, and never hide a concurrently restored active row.
func (m *Manager) catalogResult(ctx context.Context, client any, rows []domain.SessionSummary, rid config.RuntimeID) []domain.SessionSummary {
	if c, ok := client.(interface {
		ArchivedSessions(context.Context) ([]string, error)
	}); ok && rid == config.RuntimeCodex && m.snapshotStore != nil {
		ids, err := c.ArchivedSessions(ctx)
		if err == nil {
			active := make(map[string]bool, len(rows))
			for _, row := range rows {
				active[row.SessionID] = true
			}
			err = m.snapshotStore.recordArchives(string(rid), ids, active)
		}
		if err != nil {
			log.Printf("[runtime] archive sync failed: %v", err)
		}
	}
	return m.mergeListedSessionsWithSnapshots(rows, rid)
}

func (s *sessionSnapshotStore) recordArchives(runtime string, ids []string, active map[string]bool) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	rows := s.ensureRuntimeSnapshotsLocked(runtime)
	changed := false
	for _, id := range ids {
		if id != "" && !active[id] && !rows[id].Removed {
			rows[id] = sessionSnapshot{Removed: true}
			changed = true
		}
	}
	if changed {
		return s.saveLocked()
	}
	return nil
}
