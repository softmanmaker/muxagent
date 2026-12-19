package service

import (
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/gorilla/websocket"
)

// lockedConn serialises all data-frame writes to a single websocket.Conn.
// gorilla/websocket requires that at most one goroutine calls WriteMessage /
// WriteJSON at a time.  Control frames (WriteControl) are explicitly safe for
// concurrent use and bypass this lock.
type lockedConn struct {
	mu   sync.Mutex
	conn *websocket.Conn
}

func (lc *lockedConn) WriteMessage(messageType int, data []byte) error {
	lc.mu.Lock()
	defer lc.mu.Unlock()
	_ = lc.conn.SetWriteDeadline(time.Now().Add(writeWait))
	err := lc.conn.WriteMessage(messageType, data)
	if err != nil {
		_ = lc.Close()
	}
	return err
}

func (lc *lockedConn) WriteJSON(v any) error {
	lc.mu.Lock()
	defer lc.mu.Unlock()
	_ = lc.conn.SetWriteDeadline(time.Now().Add(writeWait))
	err := lc.conn.WriteJSON(v)
	if err != nil {
		_ = lc.Close()
	}
	return err
}

func (lc *lockedConn) Close() error {
	return lc.conn.Close()
}

type clientConn struct {
	ID                       uuid.UUID
	MasterID                 uuid.UUID
	MasterSignKeyFingerprint string
	conn                     *lockedConn
}

type machineConn struct {
	ID       uuid.UUID
	MasterID uuid.UUID
	Hostname string
	conn     *lockedConn
}

type WSHub struct {
	// A revocation committed during token verification requires a fresh check.
	revocations uint64
	counts      map[uuid.UUID]int
	keyCounts   map[string]int
	mu          sync.RWMutex
	clients     map[uuid.UUID]*clientConn
	machines    map[uuid.UUID]*machineConn
}

func NewWSHub() *WSHub {
	return &WSHub{
		counts:    make(map[uuid.UUID]int),
		keyCounts: make(map[string]int),
		clients:   make(map[uuid.UUID]*clientConn),
		machines:  make(map[uuid.UUID]*machineConn),
	}
}

func (h *WSHub) RegisterClient(id uuid.UUID, masterID uuid.UUID, fingerprint string, conn *lockedConn, cfg WSServiceConfig, version uint64) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	if version != h.revocations || h.clients[id] != nil ||
		(cfg.MaxConnsPerMaster > 0 && h.counts[masterID] >= cfg.MaxConnsPerMaster) ||
		(cfg.MaxConnsPerKey > 0 && h.keyCounts[fingerprint] >= cfg.MaxConnsPerKey) {
		return false
	}
	h.counts[masterID]++
	h.keyCounts[fingerprint]++
	h.clients[id] = &clientConn{
		ID:                       id,
		MasterID:                 masterID,
		MasterSignKeyFingerprint: fingerprint,
		conn:                     conn,
	}
	return true
}

func (h *WSHub) release(masterID uuid.UUID) {
	h.counts[masterID]--
	if h.counts[masterID] <= 0 {
		delete(h.counts, masterID)
	}
}

func (h *WSHub) UnregisterClient(id uuid.UUID) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.unregisterClientLocked(id)
}

func (h *WSHub) unregisterClientLocked(id uuid.UUID) {
	if c := h.clients[id]; c != nil {
		fp := c.MasterSignKeyFingerprint
		h.keyCounts[fp]--
		if h.keyCounts[fp] == 0 {
			delete(h.keyCounts, fp)
		}
		h.release(c.MasterID)
		delete(h.clients, id)
	}
}

func (h *WSHub) RegisterMachine(id uuid.UUID, masterID uuid.UUID, hostname string, conn *lockedConn, limit int) (*machineConn, bool) {
	h.mu.Lock()
	defer h.mu.Unlock()

	previous := h.machines[id]
	if previous == nil {
		if limit > 0 && h.counts[masterID] >= limit {
			return nil, false
		}
		h.counts[masterID]++
	} else if previous.MasterID != masterID {
		return nil, false
	}
	h.machines[id] = &machineConn{
		ID:       id,
		MasterID: masterID,
		Hostname: hostname,
		conn:     conn,
	}
	return previous, true
}

func (h *WSHub) UnregisterMachine(id uuid.UUID) {
	h.mu.Lock()
	if m := h.machines[id]; m != nil {
		h.release(m.MasterID)
		delete(h.machines, id)
	}
	h.mu.Unlock()
}

func (h *WSHub) UnregisterMachineIfCurrent(id uuid.UUID, conn *lockedConn) (*machineConn, bool) {
	h.mu.Lock()
	defer h.mu.Unlock()

	current, ok := h.machines[id]
	if !ok || current.conn != conn {
		return nil, false
	}
	h.release(current.MasterID)
	delete(h.machines, id)
	return current, true
}

func (h *WSHub) GetClient(id uuid.UUID) (*clientConn, bool) {
	h.mu.RLock()
	defer h.mu.RUnlock()
	conn, ok := h.clients[id]
	return conn, ok
}

func (h *WSHub) GetMachine(id uuid.UUID) (*machineConn, bool) {
	h.mu.RLock()
	defer h.mu.RUnlock()
	conn, ok := h.machines[id]
	return conn, ok
}

func (h *WSHub) GetClientsByMasterID(masterID uuid.UUID) []*clientConn {
	h.mu.RLock()
	defer h.mu.RUnlock()
	var result []*clientConn
	for _, c := range h.clients {
		if c.MasterID == masterID {
			result = append(result, c)
		}
	}
	return result
}

func (h *WSHub) revocationVersion() uint64 {
	h.mu.RLock()
	defer h.mu.RUnlock()
	return h.revocations
}

func (h *WSHub) DisconnectKey(masterID uuid.UUID, fingerprint string) {
	h.mu.Lock()
	h.revocations++
	var targets, machines []*lockedConn
	for _, m := range h.machines {
		if m.MasterID == masterID {
			machines = append(machines, m.conn)
		}
	}
	for _, c := range h.clients {
		if c.MasterID == masterID && c.MasterSignKeyFingerprint == fingerprint {
			h.unregisterClientLocked(c.ID)
			targets = append(targets, c.conn)
		}
	}
	h.mu.Unlock()
	// Notify machines even if a direct phone has already lost its relay socket.
	for _, mc := range machines {
		_ = mc.WriteJSON(map[string]string{"type": "key-revoked", "fingerprint": fingerprint})
	}
	for _, conn := range targets {
		_ = conn.Close()
	}
}
