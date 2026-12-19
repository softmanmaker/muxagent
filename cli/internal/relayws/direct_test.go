package relayws

import (
	"encoding/json"
	"net"
	"strings"
	"testing"
	"time"

	"github.com/LaLanMo/muxagent/cli/internal/appwire"
	"github.com/google/uuid"
	"github.com/pion/webrtc/v4"
	"github.com/stretchr/testify/require"
)

func TestDirectPeerExchangesFramesAndFallsBackWhenUnavailable(t *testing.T) {
	t.Run("channel loss falls back to relay", func(t *testing.T) { exerciseDirectPeer(t, false) })
	t.Run("session end closes both paths", func(t *testing.T) { exerciseDirectPeer(t, true) })
}

func exerciseDirectPeer(t *testing.T, endSession bool) {
	config := webrtc.Configuration{}
	offerer, err := webrtc.NewPeerConnection(config)
	require.NoError(t, err)
	t.Cleanup(func() { _ = offerer.Close() })

	negotiated, channelID := true, uint16(directChannelID)
	channel, err := offerer.CreateDataChannel(directChannelLabel, &webrtc.DataChannelInit{
		Negotiated: &negotiated,
		ID:         &channelID,
	})
	require.NoError(t, err)
	opened := make(chan struct{})
	channel.OnOpen(func() { close(opened) })
	clientFrames := make(chan string, 4)
	var reader directReader
	channel.OnMessage(func(message webrtc.DataChannelMessage) {
		raw, err := reader.read(message)
		if err == nil && raw != nil {
			clientFrames <- string(raw)
		}
	})

	machineSocket, relaySocket, closeSockets := newWSPair(t)
	t.Cleanup(closeSockets)
	session := newSession("machine", [32]byte{}, 1)
	t.Cleanup(session.peer().close)
	machine := &Client{machineID: "machine", conn: machineSocket, connEpoch: 1, session: session, activeSession: session}
	frame := EncryptedMessage{Type: MessageTypeResponse, MsgID: "test"}

	require.NoError(t, machine.writeForSession(session, frame, false))
	require.Equal(t, frame, readEncryptedMessage(t, relaySocket))

	offer, err := offerer.CreateOffer(nil)
	require.NoError(t, err)
	gathered := webrtc.GatheringCompletePromise(offerer)
	require.NoError(t, offerer.SetLocalDescription(offer))
	select {
	case <-gathered:
	case <-time.After(directTimeout):
		t.Fatal("host candidate gathering timed out")
	}

	machineFrames := make(chan string, 1)
	answer, err := session.peer().answer(config, offerer.LocalDescription().SDP,
		func(message webrtc.DataChannelMessage) { machineFrames <- string(message.Data) })
	require.NoError(t, err)
	require.NoError(t, offerer.SetRemoteDescription(webrtc.SessionDescription{
		Type: webrtc.SDPTypeAnswer, SDP: answer,
	}))
	select {
	case <-opened:
	case <-time.After(directTimeout):
		t.Fatal("data channel did not open")
	}
	select {
	case path := <-clientFrames:
		require.Equal(t, "muxagent-path:"+machine.Transport(), path)
	case <-time.After(3 * time.Second):
		t.Fatal("no route announced")
	}
	require.NoError(t, machine.writeForSession(session, frame, false))
	select {
	case raw := <-clientFrames:
		var received EncryptedMessage
		require.NoError(t, json.Unmarshal([]byte(raw), &received))
		require.Equal(t, frame, received)
	case <-time.After(time.Second):
		t.Fatal("client did not receive direct response")
	}

	require.NoError(t, channel.SendText("request"))
	select {
	case raw := <-machineFrames:
		require.Equal(t, "request", raw)
	case <-time.After(time.Second):
		t.Fatal("machine did not receive direct request")
	}

	// A successful SCTP write is not a foreground receipt. Send two events,
	// acknowledge only the first one and inspect what actually reached WSS.
	machine.eventBuf = NewEventBuffer(8)
	stop := machine.startNotifications(machineSocket)
	defer stop()
	ids := []string{}
	for i := 0; i < 2; i++ {
		require.NoError(t, machine.SendEvent(appwire.Event{
			Type: appwire.EventRunFailed, SessionID: "private-session", At: time.Now(),
			RunFailed: &appwire.RunFailedEvent{App: appwire.RunFailedEventApp{Error: appwire.SessionError{Code: "test", Message: "private error"}}},
		}))
		select {
		case raw := <-clientFrames:
			var event EncryptedMessage
			require.NoError(t, json.Unmarshal([]byte(raw), &event))
			plain := decryptResponse(t, session, event)
			id := plain["notificationId"].(string)
			_, err := uuid.Parse(id)
			require.NoError(t, err)
			ids = append(ids, id)
			if i == 0 {
				machine.acknowledgeNotification(session, id)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("missing notification event on peer")
		}
	}
	require.NotEqual(t, ids[0], ids[1])
	require.NoError(t, relaySocket.SetReadDeadline(time.Now().Add(5*time.Second)))
	var notice map[string]string
	require.NoError(t, relaySocket.ReadJSON(&notice))
	require.Len(t, notice, 4)
	require.Equal(t, "run.failed", notice["event"])
	require.Equal(t, "notify", notice["type"])
	plaintext, err := session.decrypt("notify", "", notice["nonce"], notice["ciphertext"])
	require.NoError(t, err)
	require.Equal(t, ids[1], string(plaintext))
	replay := machine.eventBuf.ReplaySince(machine.eventBuf.StreamEpoch(), 0)
	require.Len(t, replay.Events, 2)
	require.Equal(t, ids[1], replay.Events[1].NotificationID)
	require.Equal(t, notice["nonce"]+"."+notice["ciphertext"], replay.Events[1].NotificationRef)
	if endSession {
		machine.relayLost(1)
		require.True(t, session.detached.Load())
		require.NoError(t, relaySocket.Close())
		require.NoError(t, machine.detachForReconnect().Close())
	}
	frame.Ciphertext = strings.Repeat("a", directFrameLimit*20)
	frame.Hint = &EventHint{Event: "run.finished"}
	require.NoError(t, machine.writeEncryptedForActiveSession(func(*Session) (EncryptedMessage, error) { return frame, nil }))
	select {
	case raw := <-clientFrames:
		var received EncryptedMessage
		require.NoError(t, json.Unmarshal([]byte(raw), &received))
		require.Equal(t, frame, received)
	case <-time.After(5 * time.Second):
		t.Fatal("missing fragmented message")
	}
	frame.Hint = nil
	frame.Ciphertext = ""
	if !endSession {
		require.NoError(t, channel.Close())
		require.Eventually(t, func() bool {
			session.peer().mu.Lock()
			defer session.peer().mu.Unlock()
			return session.peer().closed
		}, 3*time.Second, 10*time.Millisecond)
		require.NoError(t, machine.writeForSession(session, frame, false))
		require.Equal(t, frame, readEncryptedMessage(t, relaySocket))
		return
	}
	machine.handleSessionEnd(2, SessionEndMessage{MachineID: "machine", Reason: "superseded"})
	select {
	case raw := <-clientFrames:
		require.Equal(t, "muxagent-superseded", raw)
	case <-time.After(3 * time.Second):
		t.Fatal("detached phone did not receive takeover notice")
	}
	require.Nil(t, machine.currentActiveSession())
	require.Error(t, machine.writeForSession(session, frame, false))
	require.Eventually(t, func() bool { return channel.ReadyState() == webrtc.DataChannelStateClosed }, 3*time.Second, 10*time.Millisecond)
}

func TestSelectedPathRequiresOnLinkHostPair(t *testing.T) {
	local := net.ParseIP("192.168.1.11")
	networks := []net.Addr{&net.IPNet{IP: local, Mask: net.CIDRMask(24, 32)}}
	pair := &webrtc.ICECandidatePair{
		Local:  &webrtc.ICECandidate{Typ: webrtc.ICECandidateTypeHost, Address: local.String()},
		Remote: &webrtc.ICECandidate{Typ: webrtc.ICECandidateTypeHost, Address: "192.168.1.18"},
	}
	require.Equal(t, "LAN", selectedPath(pair, networks))
	pair.Remote.Address = "192.168.2.18"
	require.Equal(t, "WebRTC", selectedPath(pair, networks))
	pair.Remote.Address = "192.168.1.18"
	pair.Remote.Typ = webrtc.ICECandidateTypeSrflx
	require.Equal(t, "WebRTC", selectedPath(pair, networks))
}

func TestReplacementCancelsPendingSessionWithoutWaitingForWriter(t *testing.T) {
	socket, _, cleanup := newWSPair(t)
	defer cleanup()
	old := newSession("pc", [32]byte{}, 1)
	client := &Client{machineID: "pc", conn: socket, connEpoch: 1, session: old, activeSession: old}
	old.syncing.Store(true)
	require.Equal(t, "syncing", client.PhoneState())
	next := newSession("pc", [32]byte{}, 1)
	done := make(chan error, 1)
	client.writeMu.Lock()
	go func() { done <- client.installSession(next) }()
	select {
	case <-old.ctx.Done():
	case <-time.After(time.Second):
		client.writeMu.Unlock()
		t.Fatal("blocked on prior session")
	}
	client.writeMu.Unlock()
	require.NoError(t, <-done)
	require.Equal(t, "connecting", client.PhoneState())
	require.NoError(t, client.activateSession(next))
	client.clearSession(old)
	require.Equal(t, "connected", client.PhoneState())
	require.Equal(t, "Relay", client.Transport())
	client.clearSession(next)
	require.Equal(t, "offline", client.PhoneState())
}
