package service

import (
	"sync"
	"time"

	"github.com/google/uuid"
)

const pendingSessionTTL = 30 * time.Second

type SessionRegistry struct {
	mu              sync.RWMutex
	machineToClient map[uuid.UUID]sessionEntry
}

func NewSessionRegistry() *SessionRegistry {
	return &SessionRegistry{
		machineToClient: make(map[uuid.UUID]sessionEntry),
	}
}

func (r *SessionRegistry) BeginSession(machineID uuid.UUID, clientID uuid.UUID, clientEphemeral string, force bool) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	entry, exists := r.machineToClient[machineID]
	if exists {
		if r.isExpired(entry) || force {
			delete(r.machineToClient, machineID)
		} else {
			return ErrMachineBusy
		}
	}
	r.machineToClient[machineID] = sessionEntry{clientID: clientID, clientEphemeral: clientEphemeral, state: sessionStatePending, createdAt: time.Now()}
	return nil
}

func (r *SessionRegistry) ActivateSession(machineID uuid.UUID, clientEphemeral string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	entry, exists := r.machineToClient[machineID]
	if !exists {
		return ErrUnauthorizedSession
	}
	if r.isExpired(entry) {
		delete(r.machineToClient, machineID)
		return ErrUnauthorizedSession
	}
	// Older CLIs omit this echo. Updated peers correlate the ACK with the
	// pending handshake so a delayed ACK cannot activate its replacement.
	if entry.state != sessionStatePending || (clientEphemeral != "" && entry.clientEphemeral != clientEphemeral) {
		return ErrUnauthorizedSession
	}
	entry.state = sessionStateActive
	r.machineToClient[machineID] = entry
	return nil
}

func (r *SessionRegistry) EndSession(machineID uuid.UUID) {
	r.mu.Lock()
	delete(r.machineToClient, machineID)
	r.mu.Unlock()
}

func (r *SessionRegistry) MachinesForClient(clientID uuid.UUID) []uuid.UUID {
	r.mu.RLock()
	defer r.mu.RUnlock()
	var ids []uuid.UUID
	for id, entry := range r.machineToClient {
		if entry.clientID == clientID {
			ids = append(ids, id)
		}
	}
	return ids
}

// ClientEphemeral identifies a single connection attempt, even across
// WebSocket changes. It is never used as a credential.
func (r *SessionRegistry) ClientEphemeral(id uuid.UUID) string {
	r.mu.RLock()
	defer r.mu.RUnlock()
	return r.machineToClient[id].clientEphemeral
}

func (r *SessionRegistry) GetSessionClient(machineID uuid.UUID) (uuid.UUID, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	entry, ok := r.machineToClient[machineID]
	if !ok {
		return uuid.UUID{}, false
	}
	if r.isExpired(entry) {
		delete(r.machineToClient, machineID)
		return uuid.UUID{}, false
	}
	return entry.clientID, true
}

func (r *SessionRegistry) GetActiveSessionClient(machineID uuid.UUID) (uuid.UUID, bool) {
	r.mu.RLock()
	entry, ok := r.machineToClient[machineID]
	r.mu.RUnlock()
	if !ok || entry.state != sessionStateActive {
		return uuid.UUID{}, false
	}
	return entry.clientID, true
}

func (r *SessionRegistry) isExpired(entry sessionEntry) bool {
	if entry.state != sessionStatePending {
		return false
	}
	return time.Since(entry.createdAt) > pendingSessionTTL
}

type sessionState int

const (
	sessionStatePending sessionState = iota
	sessionStateActive
)

type sessionEntry struct {
	clientEphemeral string
	clientID        uuid.UUID
	state           sessionState
	createdAt       time.Time
}
