package daemon

import (
	"context"
	"fmt"
	"github.com/LaLanMo/muxagent/cli/internal/auth"
	"github.com/LaLanMo/muxagent/cli/internal/keyring"
	"github.com/stretchr/testify/require"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestReconnectGeneratesKeyringTokenPerRequest(t *testing.T) {
	seen := make(chan string, 2)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seen <- r.Header.Get("Authorization")
		w.WriteHeader(http.StatusUnauthorized)
	}))
	defer server.Close()
	calls := 0
	a := &relayAdapter{keyring: keyring.NewManager(auth.KeyringState{MasterID: "test"}), relayHTTPURL: server.URL, accessToken: func() string { calls++; return fmt.Sprintf("test-%d", calls) }}
	d := New("")
	d.syncRelayKeyring(context.Background(), a)
	d.syncRelayKeyring(context.Background(), a)
	require.Len(t, seen, 2)
	require.Equal(t, "Bearer test-1", <-seen)
	require.Equal(t, "Bearer test-2", <-seen)
}
