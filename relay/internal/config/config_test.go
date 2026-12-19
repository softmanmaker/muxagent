package config

import (
	"testing"

	"github.com/stretchr/testify/require"
)

func TestValidateIngress(t *testing.T) {
	var cfg Config
	cfg.Relay.PublicBaseURL = "http://127.0.0.1:8080"
	cfg.Relay.ListenAddr = ":8080"
	require.Error(t, cfg.Validate())
	cfg.Relay.ListenAddr = "127.0.0.1:8080"
	require.NoError(t, cfg.Validate())
	cfg.Relay.PublicBaseURL = "https://relay.example.com"
	require.Error(t, cfg.Validate())
	for _, proxy := range []string{"0.0.0.0/0", "::/0", "bad", "10.1.1.1/24", "::ffff:192.0.2.1"} {
		cfg.RateLimit.TrustedProxies = []string{proxy}
		require.Error(t, cfg.Validate(), proxy)
	}
	cfg.RateLimit.TrustedProxies = []string{"127.0.0.1", "10.1.1.0/24"}
	require.NoError(t, cfg.Validate())
	cfg.Relay.PublicBaseURL = "http://relay.example.com"
	require.Error(t, cfg.Validate())
}
