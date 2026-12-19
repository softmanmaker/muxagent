package api

import (
	"crypto/hmac"
	"crypto/sha1"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/gin-gonic/gin"
	"github.com/stretchr/testify/require"
)

func TestTURNRequiresOperatorToken(t *testing.T) {
	token := strings.Repeat("a", 64)
	secret := strings.Repeat("b", 64)
	router := gin.New()
	router.POST("/turn", TURNHandler(token, secret))
	fetch := func(auth string) *httptest.ResponseRecorder {
		r := httptest.NewRequest(http.MethodPost, "/turn", nil)
		r.Header.Set("Authorization", auth)
		w := httptest.NewRecorder()
		router.ServeHTTP(w, r)
		return w
	}
	for _, auth := range []string{"", token, "Bearer " + secret} {
		require.Equal(t, 401, fetch(auth).Code)
	}
	w := fetch("Bearer " + token)
	require.Equal(t, 200, w.Code)
	require.Equal(t, "no-store", w.Header().Get("Cache-Control"))
	var out map[string]string
	require.NoError(t, json.Unmarshal(w.Body.Bytes(), &out))
	require.Len(t, out, 2)
	expiry, err := strconv.ParseInt(strings.Split(out["username"], ":")[0], 10, 64)
	require.NoError(t, err)
	require.WithinDuration(t, time.Now().Add(time.Hour), time.Unix(expiry, 0), 5*time.Second)
	mac := hmac.New(sha1.New, []byte(secret))
	mac.Write([]byte(out["username"]))
	require.Equal(t, base64.StdEncoding.EncodeToString(mac.Sum(nil)), out["credential"])
	require.NotContains(t, fetch("Bearer "+token).Body.String(), out["username"])
}
