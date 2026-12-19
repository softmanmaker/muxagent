package relayws

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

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
	clientFrames := make(chan string, 1)
	channel.OnMessage(func(message webrtc.DataChannelMessage) {
		clientFrames <- string(message.Data)
	})

	machineSocket, relaySocket, closeSockets := newWSPair(t)
	t.Cleanup(closeSockets)
	session := newSession("machine", [32]byte{}, 1)
	t.Cleanup(session.direct.close)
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
	answer, err := session.direct.answer(config, offerer.LocalDescription().SDP,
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
	require.Eventually(t, func() bool {
		session.direct.mu.Lock()
		defer session.direct.mu.Unlock()
		return session.direct.channel != nil &&
			session.direct.channel.ReadyState() == webrtc.DataChannelStateOpen
	}, time.Second, time.Millisecond)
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

	frame.Ciphertext = strings.Repeat("a", directFrameLimit)
	require.NoError(t, machine.writeForSession(session, frame, false))
	require.Equal(t, frame, readEncryptedMessage(t, relaySocket))

	frame.Ciphertext = ""
	if !endSession {
		require.NoError(t, channel.Close())
		require.Eventually(t, func() bool {
			session.direct.mu.Lock()
			defer session.direct.mu.Unlock()
			return session.direct.closed
		}, 3*time.Second, 10*time.Millisecond)
		require.NoError(t, machine.writeForSession(session, frame, false))
		require.Equal(t, frame, readEncryptedMessage(t, relaySocket))
		return
	}
	machine.handleSessionEnd(1, SessionEndMessage{MachineID: "machine"})
	require.Nil(t, machine.currentActiveSession())
	require.ErrorIs(t, machine.writeForSession(session, frame, false), ErrNoActiveSession)
	require.Eventually(t, func() bool { return channel.ReadyState() == webrtc.DataChannelStateClosed }, 3*time.Second, 10*time.Millisecond)
}
