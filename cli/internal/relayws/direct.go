package relayws

import (
	"context"
	"encoding/json"
	"errors"
	"sync"
	"time"

	"github.com/pion/webrtc/v4"
	"golang.org/x/time/rate"
)

const (
	directOfferMethod  = "transport.webrtc.offer"
	directChannelLabel = "muxagent-v1"
	directChannelID    = 0
	directFrameLimit   = 32 * 1024
	directBufferLimit  = 256 * 1024
	directTimeout      = 8 * time.Second
)

type directPeer struct {
	mu      sync.Mutex
	pc      *webrtc.PeerConnection
	channel *webrtc.DataChannel
	closed  bool
}

func (p *directPeer) close() {
	p.mu.Lock()
	p.closed = true
	pc := p.pc
	p.pc = nil
	p.channel = nil
	p.mu.Unlock()
	if pc != nil {
		go func() { _ = pc.Close() }()
	}
}

func (p *directPeer) send(message EncryptedMessage) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	channel := p.channel
	if p.pc == nil || p.pc.ConnectionState() != webrtc.PeerConnectionStateConnected ||
		channel == nil || channel.ReadyState() != webrtc.DataChannelStateOpen ||
		channel.BufferedAmount() >= directBufferLimit {
		return false
	}
	raw, err := json.Marshal(message)
	return err == nil && len(raw) <= directFrameLimit && channel.SendText(string(raw)) == nil
}

func (p *directPeer) answer(config webrtc.Configuration, offer string, onMessage func(webrtc.DataChannelMessage)) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), directTimeout)
	defer cancel()

	pc, err := webrtc.NewPeerConnection(config)
	if err != nil {
		return "", err
	}
	p.mu.Lock()
	if p.closed || p.pc != nil {
		p.mu.Unlock()
		_ = pc.Close()
		return "", errors.New("direct transport already negotiated or closed")
	}
	p.pc = pc
	p.mu.Unlock()

	// Both endpoints create the same negotiated SCTP channel.
	negotiated, channelID := true, uint16(directChannelID)
	channel, err := pc.CreateDataChannel(directChannelLabel, &webrtc.DataChannelInit{
		Negotiated: &negotiated,
		ID:         &channelID,
	})
	if err != nil {
		p.close()
		return "", err
	}
	ready := make(chan struct{})
	channel.OnMessage(onMessage)
	channel.OnClose(p.close)
	channel.OnOpen(func() { close(ready) })
	p.mu.Lock()
	if !p.closed {
		p.channel = channel
	}
	p.mu.Unlock()

	pc.OnConnectionStateChange(func(state webrtc.PeerConnectionState) {
		if state == webrtc.PeerConnectionStateFailed || state == webrtc.PeerConnectionStateClosed {
			p.close()
		}
	})

	answer, err := gatherAnswer(ctx, pc, offer)
	if err != nil {
		p.close()
		return "", err
	}
	go func() {
		timer := time.NewTimer(directTimeout)
		defer timer.Stop()
		select {
		case <-ready:
		case <-timer.C:
			p.close()
		}
	}()
	return answer, nil
}

func gatherAnswer(ctx context.Context, pc *webrtc.PeerConnection, offer string) (string, error) {
	if offer == "" || len(offer) > directFrameLimit {
		return "", errors.New("invalid WebRTC offer")
	}
	if err := pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeOffer, SDP: offer}); err != nil {
		return "", err
	}
	answer, err := pc.CreateAnswer(nil)
	if err != nil {
		return "", err
	}
	gathered := webrtc.GatheringCompletePromise(pc)
	if err := pc.SetLocalDescription(answer); err != nil {
		return "", err
	}
	select {
	case <-gathered:
		return pc.LocalDescription().SDP, nil
	case <-ctx.Done():
		return "", ctx.Err()
	}
}

func (c *Client) answerDirectOffer(session *Session, params json.RawMessage) (any, string) {
	var offer struct {
		SDP string `json:"sdp"`
	}
	if err := json.Unmarshal(params, &offer); err != nil {
		return nil, "invalid WebRTC offer"
	}
	config := webrtc.Configuration{
		ICEServers: []webrtc.ICEServer{{URLs: []string{"stun:stun.l.google.com:19302"}}},
	}
	// Match the default relay ingress budgets before decoding data channel frames.
	messages := rate.NewLimiter(200, 400)
	bandwidth := rate.NewLimiter(rate.Limit(50*1024*1024.0/60), 5*1024*1024)
	answer, err := session.direct.answer(config, offer.SDP, func(message webrtc.DataChannelMessage) {
		if !messages.Allow() || !bandwidth.AllowN(time.Now(), len(message.Data)) {
			session.direct.close()
			return
		}
		if !message.IsString || len(message.Data) > directFrameLimit || c.currentSession() != session {
			return
		}
		var enc EncryptedMessage
		if json.Unmarshal(message.Data, &enc) != nil || enc.MachineID != c.machineID {
			return
		}
		switch enc.Type {
		case MessageTypeRPC:
			c.handleSessionRPC(session, enc, true)
		case MessageTypeResponse:
			c.handleResponse(enc)
		}
	})
	if err != nil {
		return nil, "WebRTC negotiation failed"
	}
	return map[string]string{"sdp": answer}, ""
}
