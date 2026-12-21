package relayws

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
	"github.com/stretchr/testify/require"
)

func TestPairingProbe(t *testing.T) {
	for _, tc := range []struct {
		name           string
		reply          any
		revoked, valid bool
	}{
		{"retained", ChallengeMessage{Type: MessageTypeChallenge, Nonce: "test"}, false, true},
		{"revoked", ErrorMessage{Type: MessageTypeError, Error: "machine revoked"}, true, false},
		{"transient", ErrorMessage{Type: MessageTypeError, Error: "registration refused"}, false, false},
		{"unknown", ErrorMessage{Type: MessageTypeError, Error: "unknown machine"}, false, false},
		{"malformed", ChallengeMessage{Type: MessageTypeChallenge}, false, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			checked := make(chan error, 1)
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				upgrader := websocket.Upgrader{}
				conn, err := upgrader.Upgrade(w, r, nil)
				if err != nil {
					checked <- err
					return
				}
				defer conn.Close()
				_ = conn.SetReadDeadline(time.Now().Add(time.Second))
				var reg RegisterMessage
				if err = conn.ReadJSON(&reg); err != nil || reg.Type != MessageTypeRegister || reg.Role != RoleMachine || reg.MachineID != "fixture" {
					checked <- errors.New("unexpected registration")
					return
				}
				if err = conn.WriteJSON(tc.reply); err != nil {
					checked <- err
					return
				}
				if _, _, err = conn.ReadMessage(); err == nil {
					checked <- errors.New("probe must not finish registration")
					return
				}
				checked <- nil
			}))
			defer server.Close()
			err := CheckPairing(context.Background(), "ws"+strings.TrimPrefix(server.URL, "http"), "fixture")
			require.Equal(t, tc.revoked, errors.Is(err, ErrMachineRevoked))
			require.Equal(t, tc.valid, err == nil)
			select {
			case err := <-checked:
				require.NoError(t, err)
			case <-time.After(2 * time.Second):
				t.Fatal("probe did not close")
			}
		})
	}
}
