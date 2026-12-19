package api

import (
	"crypto/hmac"
	"crypto/sha1"
	"encoding/base64"
	"fmt"
	"net/http"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/google/uuid"
)

// TURN REST credentials are short-lived. A public relay allows self-pairing,
// so registration alone must never grant access to the operator's bandwidth.
func TURNHandler(token, secret string) gin.HandlerFunc {
	return func(c *gin.Context) {
		c.Header("Cache-Control", "no-store")
		if len(token) < 32 || len(secret) < 32 ||
			!hmac.Equal([]byte(c.GetHeader("Authorization")), []byte("Bearer "+token)) {
			c.AbortWithStatus(http.StatusUnauthorized)
			return
		}
		username := fmt.Sprintf("%d:%s", time.Now().Add(time.Hour).Unix(), uuid.NewString())
		// HMAC-SHA1 is the interoperable coturn use-auth-secret format.
		mac := hmac.New(sha1.New, []byte(secret))
		mac.Write([]byte(username))
		c.JSON(http.StatusOK, gin.H{
			"username":   username,
			"credential": base64.StdEncoding.EncodeToString(mac.Sum(nil)),
		})
	}
}
