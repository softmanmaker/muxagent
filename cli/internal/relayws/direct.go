package relayws

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"log"
	"net"
	"sync"
	"time"

	"github.com/pion/webrtc/v4"
	"golang.org/x/time/rate"
)

const (
	directOfferMethod  = "transport.webrtc.offer"
	directChannelLabel = "muxagent-v1"
	directChannelID    = 0
	directFrameLimit   = 16 * 1024
	directMessageLimit = 5 * 1024 * 1024
	directBufferLimit  = 256 * 1024
	directTimeout      = 8 * time.Second
)

type directPeer struct {
	mu      sync.Mutex
	pc      *webrtc.PeerConnection
	channel *webrtc.DataChannel
	closed  bool
	route   string
	onClose func()
}

func (p *directPeer) close() { p.closeWithNotice(false) }

// Stop accepting work immediately. A detached peer may have lost its
// relay socket and can only learn why it was disconnected via SCTP.
func (p *directPeer) closeWithNotice(superseded bool) {
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return
	}
	p.closed = true
	p.route = ""
	notify := p.onClose
	pc := p.pc
	channel := p.channel
	p.pc = nil
	p.channel = nil
	p.mu.Unlock()
	if notify != nil {
		go notify()
	}
	if pc != nil {
		go func() {
			if superseded && channel != nil && channel.ReadyState() == webrtc.DataChannelStateOpen {
				// Let the ordered control frame leave before tearing down SCTP.
				// Bound cleanup independently of the new session's handshake.
				fallback := time.AfterFunc(time.Second, func() { _ = pc.Close() })
				if channel.SendText("muxagent-superseded") == nil {
					time.Sleep(200 * time.Millisecond)
				}
				fallback.Stop()
			}
			_ = pc.Close()
		}()
	}
}

func (p *directPeer) path() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.route
}

// Only a selected on-link host pair is shown as LAN. A successful STUN
// negotiation alone says nothing about the path actually carrying data.
func selectedPath(pair *webrtc.ICECandidatePair, interfaces []net.Addr) string {
	if pair != nil && pair.Local != nil && pair.Remote != nil &&
		(pair.Local.Typ == webrtc.ICECandidateTypeRelay || pair.Remote.Typ == webrtc.ICECandidateTypeRelay) {
		return "TURN"
	}
	if pair == nil || pair.Local == nil || pair.Remote == nil || pair.Local.Typ != webrtc.ICECandidateTypeHost || pair.Remote.Typ != webrtc.ICECandidateTypeHost {
		return "WebRTC"
	}
	local, remote := net.ParseIP(pair.Local.Address), net.ParseIP(pair.Remote.Address)
	for _, addr := range interfaces {
		if n, ok := addr.(*net.IPNet); ok && n.IP.Equal(local) && n.Contains(remote) {
			return "LAN"
		}
	}
	return "WebRTC"
}

func (p *directPeer) reportRoute(pc *webrtc.PeerConnection) {
	pair, err := pc.SCTP().Transport().ICETransport().GetSelectedCandidatePair()
	if err != nil || pair == nil {
		return
	}
	interfaces, _ := net.InterfaceAddrs()
	path := selectedPath(pair, interfaces)
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed || p.channel == nil || p.channel.ReadyState() != webrtc.DataChannelStateOpen || p.route == path {
		return
	}
	if err := p.channel.SendText("muxagent-path:" + path); err == nil {
		p.route = path
		log.Printf("phone transport %s", path)
	}
}

// One writer per ordered channel. Binary fragments carry one flag byte
// (0 = more, 1 = final). Small envelopes remain a single UTF-8 message.
func (p *directPeer) send(message EncryptedMessage) bool {
	p.mu.Lock()
	channel := p.channel
	ready := p.route != "" && channel != nil
	p.mu.Unlock()
	if !ready {
		return false
	}
	raw, err := json.Marshal(message)
	if err != nil || len(raw) > directMessageLimit {
		return false
	}
	deadline := time.Now().Add(10 * time.Second)
	fragmented := len(raw) > directFrameLimit
	for len(raw) > 0 {
		for channel.BufferedAmount() >= directBufferLimit {
			if time.Now().After(deadline) || p.path() == "" {
				p.close()
				return false
			}
			time.Sleep(5 * time.Millisecond)
		}
		if !fragmented {
			err = channel.SendText(string(raw))
			raw = nil
		} else {
			n := min(directFrameLimit-1, len(raw))
			frame := make([]byte, n+1)
			copy(frame[1:], raw[:n])
			raw = raw[n:]
			if len(raw) == 0 {
				frame[0] = 1
			}
			err = channel.Send(frame)
		}
		if err != nil {
			p.close()
			return false
		}
	}
	return true
}

type directReader struct{ pending []byte }

func (r *directReader) read(msg webrtc.DataChannelMessage) ([]byte, error) {
	data := msg.Data
	if len(data) == 0 || len(data) > directFrameLimit {
		return nil, errors.New("invalid direct frame size")
	}
	if msg.IsString {
		if len(r.pending) > 0 {
			return nil, errors.New("interleaved direct message")
		}
		return data, nil
	}
	if len(data) < 2 || data[0] > 1 || len(r.pending)+len(data)-1 > directMessageLimit {
		return nil, errors.New("invalid direct fragment")
	}
	r.pending = append(r.pending, data[1:]...)
	if data[0] == 0 {
		return nil, nil
	}
	raw := r.pending
	r.pending = nil
	return raw, nil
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
	channel.OnOpen(func() { close(ready); p.reportRoute(pc) })
	pc.SCTP().Transport().ICETransport().OnSelectedCandidatePairChange(func(_ *webrtc.ICECandidatePair) { go p.reportRoute(pc) })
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
	if offer == "" || len(offer) > 64*1024 {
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
		Mode string `json:"mode"`
		SDP  string `json:"sdp"`
	}
	if err := json.Unmarshal(params, &offer); err != nil {
		return nil, "invalid WebRTC offer"
	}
	config := webrtc.Configuration{}
	switch offer.Mode {
	case "lan":
	case "webrtc":
		config.ICEServers = []webrtc.ICEServer{c.turn.stun()}
	case "turn-config", "turn":
		if c.turn == nil {
			return nil, "TURN unavailable"
		}
		credentials, err := c.turn.issue(session.ctx)
		if err != nil {
			return nil, "TURN unavailable"
		}
		if offer.Mode == "turn-config" {
			// Only the paired phone receives temporary credentials, via encrypted RPC.
			return credentials, ""
		}
		config.ICEServers = []webrtc.ICEServer{c.turn.stun(), {
			URLs:       []string{"turn:" + c.turn.address + "?transport=udp"},
			Username:   credentials.Username,
			Credential: credentials.Credential,
		}}
	default:
		return nil, "unsupported direct protocol"
	}
	peer := &directPeer{}
	peer.onClose = func() {
		if session.peer() == peer && session.detached.Load() {
			c.clearSession(session)
		}
	}
	c.lockWriteState()
	if c.activeSession != session || session.detached.Load() {
		c.unlockWriteState()
		return nil, "inactive session"
	}
	old := session.link.Swap(peer)
	c.unlockWriteState()
	if old != nil {
		old.close()
	}
	var reader directReader
	// Match the default relay ingress budgets before decoding data channel frames.
	messages := rate.NewLimiter(200, 400)
	bandwidth := rate.NewLimiter(rate.Limit(50*1024*1024.0/60), 5*1024*1024)
	answer, err := peer.answer(config, offer.SDP, func(message webrtc.DataChannelMessage) {
		if session.peer() != peer || c.currentActiveSession() != session {
			return
		}
		if !bandwidth.AllowN(time.Now(), len(message.Data)) {
			peer.close()
			return
		}
		const ackPrefix = "muxagent-received:"
		if message.IsString && len(message.Data) == len(ackPrefix)+36 && bytes.HasPrefix(message.Data, []byte(ackPrefix)) {
			c.acknowledgeNotification(session, string(message.Data[len(ackPrefix):]))
			return
		}
		if message.IsString && string(message.Data) == "muxagent-end" {
			c.clearSession(session)
			return
		}
		raw, err := reader.read(message)
		if err != nil {
			peer.close()
			return
		}
		if raw == nil {
			return
		}
		if !messages.Allow() {
			peer.close()
			return
		}
		var enc EncryptedMessage
		if json.Unmarshal(raw, &enc) != nil || enc.MachineID != c.machineID {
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
