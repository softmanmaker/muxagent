package middleware

import (
	"net/http"
	"net/http/httptest"
	"net/netip"
	"testing"

	"github.com/gin-gonic/gin"
	"github.com/stretchr/testify/require"
)

func TestRequireHTTPSProxy(t *testing.T) {
	router := gin.New()
	router.Use(RequireHTTPSProxy([]netip.Prefix{netip.MustParsePrefix("10.1.1.0/24"), netip.MustParsePrefix("::1/128")}))
	router.GET("/ws", func(c *gin.Context) { c.Status(http.StatusNoContent) })
	for _, tc := range []struct {
		name, peer string
		proto      []string
		want       int
	}{
		{"proxy", "10.1.1.5:443", []string{"https"}, 204},
		{"IPv6", "[::1]:443", []string{"https"}, 204},
		{"direct", "192.0.2.1:443", []string{"https"}, 403},
		{"missing", "10.1.1.5:443", nil, 403},
		{"cleartext", "10.1.1.5:443", []string{"http"}, 403},
		{"list", "10.1.1.5:443", []string{"https,http"}, 403},
		{"duplicate", "10.1.1.5:443", []string{"https", "https"}, 403},
	} {
		t.Run(tc.name, func(t *testing.T) {
			req := httptest.NewRequest(http.MethodGet, "/ws", nil)
			req.RemoteAddr = tc.peer
			req.Header.Set("X-Forwarded-For", "10.1.1.5")
			for _, v := range tc.proto {
				req.Header.Add("X-Forwarded-Proto", v)
			}
			w := httptest.NewRecorder()
			router.ServeHTTP(w, req)
			require.Equal(t, tc.want, w.Code)
		})
	}
}
