package service

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"testing"
	"time"

	"github.com/LaLanMo/muxagent/relay/internal/domain"
	"github.com/google/uuid"
	"github.com/stretchr/testify/require"
)

func (m *machineRepoMock) Revoke(ctx context.Context, id, master uuid.UUID) error {
	return m.revokeFn(ctx, id, master)
}
func TestRevokeMachine(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	require.NoError(t, err)
	master, id := uuid.New(), uuid.New()
	claims := ConnectTokenClaims{MasterID: master}
	calls := 0
	m := domain.Machine{MasterID: master}
	s := &wsServiceImpl{hub: NewWSHub(), sessions: NewSessionRegistry(),
		masterKeys: &masterKeyRepoStub{findByMasterFingerprintFn: func(context.Context, uuid.UUID, string) (domain.MasterKey, error) {
			return domain.MasterKey{MasterSignPub: pub}, nil
		}},
		machines: &machineRepoMock{findFn: func(context.Context, uuid.UUID) (domain.Machine, error) { return m, nil }, revokeFn: func(_ context.Context, got, owner uuid.UUID) error {
			require.Equal(t, id, got)
			require.Equal(t, master, owner)
			calls++
			now := time.Now()
			m.RevokedAt = &now
			return nil
		}},
	}
	req := revokeRequest{MachineID: id.String(), Expires: time.Now().Unix() + 120}
	sign := func() { req.Signature = base64.StdEncoding.EncodeToString(ed25519.Sign(priv, []byte(req.payload()))) }
	ctx := context.Background()
	require.Error(t, s.revokeMachine(ctx, claims, req))
	sign()
	require.Error(t, s.revokeMachine(ctx, ConnectTokenClaims{MasterID: uuid.New()}, req))
	req.Expires -= 300
	sign()
	require.Error(t, s.revokeMachine(ctx, claims, req))
	require.Zero(t, calls)
	req.Expires += 300
	sign()
	require.NoError(t, s.sessions.BeginSession(id, uuid.New(), "key", false))
	require.NoError(t, s.revokeMachine(ctx, claims, req))
	_, exists := s.sessions.GetSessionClient(id)
	require.False(t, exists)
	require.NoError(t, s.revokeMachine(ctx, claims, req))
	require.Equal(t, 1, calls)
}
