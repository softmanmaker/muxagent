package relayws

import (
	"context"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

func TestRPCBudgetSharedAcrossTransports(t *testing.T) {
	socket, relay, cleanup := newWSPair(t)
	defer cleanup()
	session := newSession("machine", [32]byte{}, 1)
	c := &Client{machineID: "machine", conn: socket, connEpoch: 1, session: session, activeSession: session}
	for i := 0; i < maxRPCs; i++ {
		release, ok := c.rpcBudget.acquire("session.prompt")
		require.True(t, ok)
		defer release()
	}
	for _, direct := range []bool{true, false} {
		msg := encryptRPC(t, session, "machine", "id", "echo", map[string]any{"message": "hello"})
		c.handleSessionRPC(session, msg, direct)
		resp := decryptResponse(t, session, readEncryptedMessage(t, relay))
		require.Equal(t, "rpc capacity exceeded", resp["error"])
	}
	for _, method := range []string{"session.cancel", "approval.reply"} {
		release, ok := c.rpcBudget.acquire(method)
		require.True(t, ok)
		defer release()
	}
	_, ok := c.rpcBudget.acquire("session.cancel")
	require.False(t, ok)
}

func TestRelayLossClosesSessionWithoutReadyPeer(t *testing.T) {
	socket, relay, cleanup := newWSPair(t)
	defer cleanup()
	session := newSession("machine", [32]byte{}, 1)
	c := &Client{machineID: "machine", conn: socket, connEpoch: 1, session: session, activeSession: session}
	done := make(chan error, 1)
	go func() { done <- c.Run(context.Background()) }()
	require.NoError(t, relay.Close())
	select {
	case err := <-done:
		require.Error(t, err)
	case <-time.After(2 * time.Second):
		t.Fatal("read loop failed to stop")
	}
	require.Nil(t, c.currentActiveSession())
	require.True(t, session.peer().closed)
}
