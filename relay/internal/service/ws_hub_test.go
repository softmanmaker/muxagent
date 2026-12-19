package service

import (
	"testing"

	"github.com/google/uuid"
	"github.com/gorilla/websocket"
	"github.com/stretchr/testify/assert"
)

func TestWSHub_RegisterGetUnregister(t *testing.T) {
	tests := []struct {
		name string
		run  func(t *testing.T, hub *WSHub)
	}{
		{
			name: "client lifecycle",
			run: func(t *testing.T, hub *WSHub) {
				clientID := uuid.New()
				masterID := uuid.New()
				hub.RegisterClient(clientID, masterID, "fp", &lockedConn{conn: &websocket.Conn{}}, WSServiceConfig{}, 0)
				client, ok := hub.GetClient(clientID)
				assert.True(t, ok)
				assert.Equal(t, clientID, client.ID)
				hub.UnregisterClient(clientID)
				_, ok = hub.GetClient(clientID)
				assert.False(t, ok)
			},
		},
		{
			name: "machine lifecycle",
			run: func(t *testing.T, hub *WSHub) {
				machineID := uuid.New()
				masterID := uuid.New()
				hub.RegisterMachine(machineID, masterID, "host", &lockedConn{conn: &websocket.Conn{}}, 0)
				machine, ok := hub.GetMachine(machineID)
				assert.True(t, ok)
				assert.Equal(t, machineID, machine.ID)
				hub.UnregisterMachine(machineID)
				_, ok = hub.GetMachine(machineID)
				assert.False(t, ok)
			},
		},
	}

	for _, tt := range tests {
		tt := tt
		t.Run(tt.name, func(t *testing.T) {
			hub := NewWSHub()
			tt.run(t, hub)
		})
	}
}

func TestHubAccountLimitAndReplacement(t *testing.T) {
	h := NewWSHub()
	master, client, machine := uuid.New(), uuid.New(), uuid.New()
	old, next := &lockedConn{}, &lockedConn{}
	assert.True(t, h.RegisterClient(client, master, "fp", old, WSServiceConfig{MaxConnsPerMaster: 2}, 0))
	_, ok := h.RegisterMachine(machine, master, "host", old, 2)
	assert.True(t, ok)
	assert.False(t, h.RegisterClient(uuid.New(), master, "fp", old, WSServiceConfig{MaxConnsPerMaster: 2}, 0))
	_, ok = h.RegisterMachine(uuid.New(), master, "another", old, 2)
	assert.False(t, ok)
	assert.True(t, h.RegisterClient(uuid.New(), uuid.New(), "fp2", old, WSServiceConfig{MaxConnsPerMaster: 2}, 0))
	previous, ok := h.RegisterMachine(machine, master, "host", next, 2)
	assert.True(t, ok)
	assert.Same(t, old, previous.conn)
	_, ok = h.UnregisterMachineIfCurrent(machine, old)
	assert.False(t, ok)
	assert.Equal(t, 2, h.counts[master])
	h.UnregisterClient(client)
	h.UnregisterClient(client)
	assert.Equal(t, 1, h.counts[master])
	h.UnregisterMachineIfCurrent(machine, next)
	assert.NotContains(t, h.counts, master)
}

func TestHubRejectsAdmissionAcrossRevocation(t *testing.T) {
	h := NewWSHub()
	master := uuid.New()
	version := h.revocationVersion()
	h.DisconnectKey(master, "fp")
	assert.False(t, h.RegisterClient(uuid.New(), master, "fp", &lockedConn{}, WSServiceConfig{MaxConnsPerMaster: 2}, version))
}

func TestHubPerKeyLimit(t *testing.T) {
	h := NewWSHub()
	cfg := WSServiceConfig{MaxConnsPerKey: 1}
	master, client := uuid.New(), uuid.New()
	assert.True(t, h.RegisterClient(client, master, "key", &lockedConn{}, cfg, 0))
	assert.False(t, h.RegisterClient(uuid.New(), master, "key", &lockedConn{}, cfg, 0))
	assert.True(t, h.RegisterClient(uuid.New(), master, "other", &lockedConn{}, cfg, 0))
	h.UnregisterClient(client)
	assert.True(t, h.RegisterClient(uuid.New(), master, "key", &lockedConn{}, cfg, 0))
}
