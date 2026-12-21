package service

import (
	"context"
	"encoding/base64"
	"fmt"
	"time"

	"github.com/LaLanMo/muxagent/relay/internal/infra/crypto"
	"github.com/google/uuid"
)

type revokeRequest struct {
	MachineID string `json:"machine_id"`
	Expires   int64  `json:"expires"`
	Signature string `json:"signature"`
}

func (r revokeRequest) payload() string {
	return fmt.Sprintf("muxagent-machine-revoke-v1|%s|%d", r.MachineID, r.Expires)
}

// Revocation requires a fresh, purpose-specific signature even on an
// authenticated socket. Repeating a committed request is safe after ACK loss.
func (s *wsServiceImpl) revokeMachine(ctx context.Context, claims ConnectTokenClaims, r revokeRequest) error {
	id, err := uuid.Parse(r.MachineID)
	now := time.Now().Unix()
	if err != nil || id.String() != r.MachineID || r.Expires <= now || r.Expires > now+300 || len(r.Signature) > 128 {
		return ErrUnauthorizedMachine
	}
	sig, err := base64.StdEncoding.DecodeString(r.Signature)
	if err != nil {
		return ErrUnauthorizedMachine
	}
	key, err := s.masterKeys.FindByMasterAndFingerprint(ctx, claims.MasterID, claims.MasterSignKeyFingerprint)
	if err != nil || key.RevokedAt != nil || !crypto.VerifySignature(key.MasterSignPub, []byte(r.payload()), sig) {
		return ErrUnauthorizedMachine
	}
	defer s.lockMachine(id)()
	m, err := s.machines.FindByID(ctx, id)
	if err != nil || m.MasterID != claims.MasterID {
		return ErrUnauthorizedMachine
	}
	if m.RevokedAt == nil {
		if err = s.machines.Revoke(ctx, id, claims.MasterID); err != nil {
			return err
		}
	}
	if mc, ok := s.hub.GetMachine(id); ok {
		s.hub.UnregisterMachineIfCurrent(id, mc.conn)
		_ = mc.conn.WriteJSON(map[string]string{"type": "machine-revoked", "machine_id": r.MachineID})
		_ = mc.conn.Close()
	}
	s.endMachineSession(id, "revoked")
	for _, client := range s.hub.GetClientsByMasterID(claims.MasterID) {
		_ = client.conn.WriteJSON(map[string]string{"type": "machine-revoked", "machine_id": r.MachineID})
	}
	return nil
}
