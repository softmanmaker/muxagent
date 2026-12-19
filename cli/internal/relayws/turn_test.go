package relayws

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/pion/webrtc/v4"
	"github.com/stretchr/testify/require"
)

func TestTURNAccessBoundToConfiguredRelay(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	dir := filepath.Join(home, ".muxagent")
	require.NoError(t, os.Mkdir(dir, 0o755))
	relay := "wss://relay.example.org/ws"
	require.Nil(t, loadTURNAccess(relay))
	token := strings.Repeat("a", 64)
	data, err := json.Marshal(turnAccess{RelayURL: relay, Token: token})
	require.NoError(t, err)
	require.NoError(t, os.WriteFile(filepath.Join(dir, "turn.json"), data, 0o600))
	require.Nil(t, loadTURNAccess("wss://another.example.org/ws"))
	a := loadTURNAccess(relay)
	require.NotNil(t, a)
	require.Equal(t, []string{"stun:relay.example.org:3478"}, a.stun().URLs)

	redirect := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Error("redirect should not be followed")
	}))
	defer redirect.Close()
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+token || r.Method != "POST" || r.URL.Path != "/v1/turn" {
			t.Error("incorrect request")
		}
		http.Redirect(w, r, redirect.URL, http.StatusTemporaryRedirect)
	}))
	defer server.Close()
	a.RelayURL = server.URL + "/ws"
	_, err = a.issue(context.Background())
	require.Error(t, err)
}

func TestTURNSelectedOnEitherSide(t *testing.T) {
	host := &webrtc.ICECandidate{Typ: webrtc.ICECandidateTypeHost}
	relay := &webrtc.ICECandidate{Typ: webrtc.ICECandidateTypeRelay}
	require.Equal(t, "TURN", selectedPath(&webrtc.ICECandidatePair{Local: host, Remote: relay}, nil))
	require.Equal(t, "TURN", selectedPath(&webrtc.ICECandidatePair{Local: relay, Remote: host}, nil))
}

// Exercise a real coturn allocation through Docker's published UDP port.
func TestDockerTURNAllocation(t *testing.T) {
	file := os.Getenv("MUXAGENT_TEST_TURN_JSON")
	if file == "" {
		t.Skip("requires the Compose smoke test")
	}
	raw, err := os.ReadFile(file)
	require.NoError(t, err)
	var access turnAccess
	require.NoError(t, json.Unmarshal(raw, &access))
	req, err := http.NewRequest("POST", "http://127.0.0.1:18080/v1/turn", nil)
	require.NoError(t, err)
	req.Header.Set("X-Forwarded-Proto", "https")
	req.Header.Set("Authorization", "Bearer "+access.Token)
	resp, err := http.DefaultClient.Do(req)
	require.NoError(t, err)
	defer resp.Body.Close()
	require.Equal(t, 200, resp.StatusCode)
	var credentials turnCredentials
	require.NoError(t, json.NewDecoder(resp.Body).Decode(&credentials))
	pc, err := webrtc.NewPeerConnection(webrtc.Configuration{
		ICETransportPolicy: webrtc.ICETransportPolicyRelay,
		ICEServers: []webrtc.ICEServer{{
			URLs:       []string{"turn:127.0.0.1:3478?transport=udp"},
			Username:   credentials.Username,
			Credential: credentials.Credential,
		}},
	})
	require.NoError(t, err)
	defer pc.Close()
	_, err = pc.CreateDataChannel("test", nil)
	require.NoError(t, err)
	offer, err := pc.CreateOffer(nil)
	require.NoError(t, err)
	done := webrtc.GatheringCompletePromise(pc)
	require.NoError(t, pc.SetLocalDescription(offer))
	select {
	case <-done:
	case <-time.After(15 * time.Second):
		t.Fatal("TURN allocation timed out")
	}
	require.Regexp(t, ` 1\.2\.3\.4 (491[6-9][0-9]|49200) typ relay `, pc.LocalDescription().SDP)
}
