package service

import (
	"context"
	"errors"
	"time"

	"github.com/google/uuid"
)

// Retry once if a key was revoked while the token was being verified.
// This lets unrelated clients finish registration without trusting stale claims.
func (s *wsServiceImpl) registerClient(ctx context.Context, id uuid.UUID, token string, lc *lockedConn) (ConnectTokenClaims, error) {
	for attempt := 0; attempt < 2; attempt++ {
		version := s.hub.revocationVersion()
		claims, err := s.tokenService.VerifyConnectToken(ctx, token)
		if err != nil {
			return ConnectTokenClaims{}, err
		}
		if s.hub.RegisterClient(id, claims.MasterID, claims.MasterSignKeyFingerprint, lc, s.cfg, version) {
			return claims, nil
		}
		if version == s.hub.revocationVersion() {
			break
		}
	}
	return ConnectTokenClaims{}, errors.New("registration refused")
}

// Order transitions and their notifications for a given machine. Stripes
// keep memory bounded and avoid holding a global hub lock across WS writes.
func (s *wsServiceImpl) lockMachine(id uuid.UUID) func() {
	mu := &s.lifecycle[id[0]]
	mu.Lock()
	return mu.Unlock
}

func (s *wsServiceImpl) disconnectClient(id uuid.UUID) {
	s.hub.UnregisterClient(id)
	for _, machineID := range s.sessions.MachinesForClient(id) {
		unlock := s.lockMachine(machineID)
		// A new owner may have taken over since the snapshot.
		if owner, ok := s.sessions.GetSessionClient(machineID); ok && owner == id {
			s.sessions.EndSession(machineID)
			if mc, ok := s.hub.GetMachine(machineID); ok {
				_ = mc.conn.WriteJSON(sessionEndMessage{Type: WSTypeSessionEnd, MachineID: machineID.String(), Reason: "transport-lost"})
			}
		}
		unlock()
	}
}

func (s *wsServiceImpl) endMachineSession(id uuid.UUID, reason string) {
	owner, ok := s.sessions.GetSessionClient(id)
	s.sessions.EndSession(id)
	if ok {
		if cc, ok := s.hub.GetClient(owner); ok {
			_ = cc.conn.WriteJSON(sessionEndMessage{Type: WSTypeSessionEnd, MachineID: id.String(), Reason: reason})
		}
	}
}

func (s *wsServiceImpl) registerMachine(ctx context.Context, id, master uuid.UUID, hostname string, lc *lockedConn) bool {
	defer s.lockMachine(id)()
	// A revocation may have committed after the challenge was sent.
	machine, err := s.machines.FindByID(ctx, id)
	if err != nil || machine.MasterID != master || machine.RevokedAt != nil {
		return false
	}
	previous, ok := s.hub.RegisterMachine(id, master, hostname, lc, s.cfg.MaxConnsPerMaster)
	if !ok {
		return false
	}
	if previous != nil {
		_ = previous.conn.Close()
		s.endMachineSession(id, "replaced")
	}
	// Snapshot subscribers before acknowledging registration so a phone
	// joining afterwards cannot receive a stale machine-online notification.
	clients := s.hub.GetClientsByMasterID(master)
	// Write the registration acknowledgement before any session-init can arrive.
	if err := lc.WriteJSON(registeredMessage{Type: WSTypeRegistered, MachineID: id.String()}); err != nil {
		s.hub.UnregisterMachineIfCurrent(id, lc)
		return false
	}
	for _, cc := range clients {
		_ = cc.conn.WriteJSON(machineStatusMessage{Type: WSTypeMachineOnline, MachineID: id.String(), Hostname: hostname})
	}
	return true
}

func (s *wsServiceImpl) disconnectMachine(id uuid.UUID, lc *lockedConn) {
	unlock := s.lockMachine(id)
	mc, ok := s.hub.UnregisterMachineIfCurrent(id, lc)
	if ok {
		s.endMachineSession(id, "transport-lost")
	}
	unlock()
	if ok {
		s.notifyMachineStatus(mc.MasterID, id, mc.Hostname, false)
	}
}

// Check persistent state as a backstop for changes on another relay instance.
// The connect token is used only for admission. Fail closed on lookup failure.
func (s *wsServiceImpl) watchRegistration(ctx context.Context, done <-chan struct{}, lc *lockedConn, masterID, machineID uuid.UUID, fingerprint string) {
	ticker := time.NewTicker(time.Minute)
	defer ticker.Stop()
	for {
		select {
		case <-done:
			return
		case <-ctx.Done():
			return
		case <-ticker.C:
			check, cancel := context.WithTimeout(ctx, writeWait)
			var valid bool
			if machineID != uuid.Nil {
				machine, err := s.machines.FindByID(check, machineID)
				valid = err == nil && machine.MasterID == masterID && machine.RevokedAt == nil
			} else {
				key, err := s.masterKeys.FindByMasterAndFingerprint(check, masterID, fingerprint)
				valid = err == nil && key.RevokedAt == nil
				if err == nil && key.RevokedAt != nil {
					s.hub.DisconnectKey(masterID, fingerprint)
				}
			}
			cancel()
			if !valid {
				_ = lc.Close()
				return
			}
		}
	}
}
