package localkey

import (
	"testing"

	"github.com/google/uuid"
	"github.com/stretchr/testify/require"
)

func TestWindowsCredentialManager(t *testing.T) {
	t.Setenv(fileBackendEnv, "")
	b := defaultBackend().(osKeychainBackend)
	b.service = "muxagent-test-" + uuid.NewString()
	_, err := b.Get()
	require.True(t, b.IsNotFound(err), "unexpected Credential Manager result: %v", err)
	t.Cleanup(func() {
		if err := b.Delete(); err != nil && !b.IsNotFound(err) {
			t.Errorf("remove test credential: %v", err)
		}
	})
	t.Cleanup(setBackendForTesting(b))
	first, err := DeriveKey("test")
	require.NoError(t, err)
	ResetCachedKey()
	second, err := DeriveKey("test")
	require.NoError(t, err)
	require.True(t, *first == *second, "key changed after reloading from Credential Manager")
	require.NoError(t, DeleteMasterKey())
	_, err = b.Get()
	require.True(t, b.IsNotFound(err))
}
