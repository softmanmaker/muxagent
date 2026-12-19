package middleware

import (
	"log/slog"
	"time"

	"github.com/LaLanMo/muxagent/relay/internal/logging"
	"github.com/gin-gonic/gin"
)

func AccessLog() gin.HandlerFunc {
	return func(c *gin.Context) {
		clientIP := c.ClientIP()
		c.Request = c.Request.WithContext(logging.WithClientIP(c.Request.Context(), clientIP))

		start := time.Now()
		c.Next()

		attrs := make([]slog.Attr, 0, 2)
		if masterID := c.Param("master_id"); masterID != "" {
			attrs = append(attrs, slog.String("master_id", masterID))
		}
		logging.HTTPAccess(
			c.Request.Context(),
			c.Request.Method,
			c.FullPath(),
			c.Writer.Status(),
			time.Since(start),
			attrs...,
		)
	}
}
