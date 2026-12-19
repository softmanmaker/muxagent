package relayws

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"time"

	"github.com/pion/webrtc/v4"
)

type turnAccess struct {
	RelayURL string `json:"relay_url"`
	Token    string `json:"turn_token"`
	address  string
}

type turnCredentials struct {
	Username   string `json:"username"`
	Credential string `json:"credential"`
}

// Keep the operator token out of project config and config show. Never send
// it to a relay selected by a project override or an HTTP redirect.
func loadTURNAccess(relayURL string) *turnAccess {
	home, err := os.UserHomeDir()
	if err != nil {
		return nil
	}
	raw, err := os.ReadFile(filepath.Join(home, ".muxagent", "turn.json"))
	var access turnAccess
	if err != nil || json.Unmarshal(raw, &access) != nil || access.RelayURL != relayURL || len(access.Token) < 32 {
		return nil
	}
	u, err := url.Parse(relayURL)
	if err != nil || u.Scheme != "wss" || u.Hostname() == "" || u.User != nil || u.Path != "/ws" || u.RawQuery != "" || u.Fragment != "" {
		return nil
	}
	access.address = net.JoinHostPort(u.Hostname(), "3478")
	return &access
}

func (a *turnAccess) stun() webrtc.ICEServer {
	if a == nil {
		return webrtc.ICEServer{URLs: []string{"stun:stun.l.google.com:19302"}}
	}
	return webrtc.ICEServer{URLs: []string{"stun:" + a.address}}
}

func (a *turnAccess) issue(ctx context.Context) (turnCredentials, error) {
	var out turnCredentials
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, HTTPURLFromWS(a.RelayURL)+"/v1/turn", nil)
	if err != nil {
		return out, err
	}
	req.Header.Set("Authorization", "Bearer "+a.Token)
	client := &http.Client{
		Timeout: 4 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	resp, err := client.Do(req)
	if err != nil {
		return out, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK || json.NewDecoder(io.LimitReader(resp.Body, 4096)).Decode(&out) != nil ||
		out.Username == "" || out.Credential == "" {
		return turnCredentials{}, errors.New("TURN credentials unavailable")
	}
	return out, nil
}
