package daemon

import (
	"context"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/LaLanMo/muxagent/cli/internal/auth"
	"github.com/LaLanMo/muxagent/cli/internal/crypto"
	"github.com/LaLanMo/muxagent/cli/internal/relayws"
	"github.com/LaLanMo/muxagent/cli/internal/testsupport/testhome"
	"github.com/google/uuid"
	"github.com/gorilla/websocket"
	"github.com/stretchr/testify/require"
)

var restartLauncher = func(ctx context.Context, bin string) *exec.Cmd {
	return exec.CommandContext(ctx, bin, "daemon", "start")
}

// The job builds a real CLI. Never execute the test binary as a daemon or
// use a developer's OS keychain. The file backend is selected at process init.
func TestDaemonPairingRestart(t *testing.T) {
	bin := os.Getenv("MUXAGENT_RESTART_TEST_EXE")
	if bin == "" {
		t.Skip("requires separately built muxagent executable")
	}
	key := os.Getenv("MUXAGENT_LOCALKEY_FILE")
	require.True(t, filepath.IsAbs(key))
	require.NoFileExists(t, key)
	home := t.TempDir()
	testhome.Set(t, home)
	id := uuid.NewString()
	pub, priv, err := crypto.GenerateEd25519KeyPair()
	require.NoError(t, err)
	enc, secret, err := crypto.GenerateX25519KeyPair()
	require.NoError(t, err)
	master := uuid.NewString()
	creds, err := auth.NewCredentials(id, master, auth.KeyringState{MasterID: master}, pub, enc)
	require.NoError(t, err)
	require.NoError(t, auth.SaveCredentials(creds, priv.Seed(), secret[:]))
	var revoked atomic.Bool
	var logins atomic.Int32
	online := make(chan string, 4)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/v1/auth/request":
			logins.Add(1)
			// Stop before producing a QR or touching the host clipboard.
			http.Error(w, "test pairing requested", http.StatusBadRequest)
			return
		case "/ws":
			upgrader := websocket.Upgrader{}
			conn, err := upgrader.Upgrade(w, r, nil)
			if err != nil {
				return
			}
			defer conn.Close()
			_ = conn.SetReadDeadline(time.Now().Add(15 * time.Second))
			var reg relayws.RegisterMessage
			if conn.ReadJSON(&reg) != nil {
				return
			}
			if revoked.Load() {
				_ = conn.WriteJSON(relayws.ErrorMessage{Type: relayws.MessageTypeError, Error: "machine revoked"})
				return
			}
			_ = conn.WriteJSON(relayws.ChallengeMessage{Type: relayws.MessageTypeChallenge, Nonce: "fixture"})
			var answer relayws.ChallengeResponseMessage
			if conn.ReadJSON(&answer) != nil {
				return
			}
			if answer.Signature != crypto.SignBase64(crypto.BuildMachineAuthMessage(id, "fixture"), priv) {
				return
			}
			_ = conn.WriteJSON(relayws.RegisteredMessage{Type: relayws.MessageTypeRegistered, MachineID: id})
			online <- reg.MachineID
			for {
				if _, _, err := conn.ReadMessage(); err != nil {
					return
				}
			}
		default:
			http.Error(w, "test keyring unavailable", http.StatusUnauthorized)
		}
	}))
	defer srv.Close()
	t.Setenv("MUXAGENT_RELAY_URL", "ws"+strings.TrimPrefix(srv.URL, "http")+"/ws")
	t.Setenv("MUXAGENT_RELAY_SIGNING_PUBLIC_KEY", "")
	run := func(action string) (string, error) {
		ctx, cancel := context.WithTimeout(context.Background(), 16*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, bin, "daemon", action)
		if action == "start" {
			cmd = restartLauncher(ctx, bin)
		}
		cmd.Dir = home
		out, err := cmd.CombinedOutput()
		return string(out), err
	}
	defer func() { _, _ = run("stop") }()
	for range 2 {
		out, err := run("start")
		require.NoError(t, err, out)
		select {
		case got := <-online:
			require.Equal(t, id, got)
		case <-time.After(8 * time.Second):
			t.Fatal("daemon never registered")
		}
		out, err = run("status")
		require.NoError(t, err, out)
		require.Contains(t, out, "Relay: registered")
		out, err = run("stop")
		require.NoError(t, err, out)
		require.Contains(t, out, "Daemon stopped")
	}
	require.Zero(t, logins.Load())
	revoked.Store(true)
	out, err := run("start")
	require.Error(t, err)
	require.Contains(t, out, "Machine pairing revoked")
	require.Equal(t, int32(1), logins.Load())
	old, _, _, err := auth.LoadCredentials()
	require.NoError(t, err)
	require.Equal(t, id, old.MachineID)
}
