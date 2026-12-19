package middleware

import (
	"net/http"
	"net/netip"
	"strings"

	"github.com/gin-gonic/gin"
)

// RequireHTTPSProxy checks the actual peer before trusting TLS termination metadata.
func RequireHTTPSProxy(networks []netip.Prefix) gin.HandlerFunc {
	return func(c *gin.Context) {
		peer, err := netip.ParseAddrPort(c.Request.RemoteAddr)
		proto := c.Request.Header.Values("X-Forwarded-Proto")
		if err == nil && len(proto) == 1 && strings.EqualFold(proto[0], "https") {
			for _, network := range networks {
				if network.Contains(peer.Addr().Unmap()) {
					c.Next()
					return
				}
			}
		}
		c.AbortWithStatus(http.StatusForbidden)
	}
}
