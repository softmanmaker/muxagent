package ioc

import (
	"fmt"
	"log/slog"
	"net/http"
	"os"

	"github.com/LaLanMo/muxagent/relay/internal/api"
	"github.com/LaLanMo/muxagent/relay/internal/config"
	"github.com/LaLanMo/muxagent/relay/internal/middleware"
	"github.com/gin-gonic/gin"
	"gorm.io/gorm"
)

func SetupRouter(
	authHandler *api.AuthHandler,
	keyringHandler *api.KeyringHandler,
	wsHandler *api.WSHandler,
	deviceHandler *api.DeviceHandler,
	tokenAuth *middleware.TokenAuthMiddleware,
	cfg *config.Config,
	db *gorm.DB,
) (*gin.Engine, error) {
	sqlDB, err := db.DB()
	if err != nil {
		return nil, fmt.Errorf("failed to access sql db handle: %w", err)
	}

	router := gin.New()
	router.Use(gin.CustomRecoveryWithWriter(nil, func(c *gin.Context, _ any) {
		slog.Error("request failed", "route", c.FullPath())
		c.AbortWithStatus(http.StatusInternalServerError)
	}))
	router.Use(middleware.AccessLog())

	rl := cfg.RateLimit.WithDefaults()

	// TrustedProxies: nil → trust no proxy (secure default).
	if err := router.SetTrustedProxies(rl.TrustedProxies); err != nil {
		return nil, fmt.Errorf("invalid trusted_proxies: %w", err)
	}

	authCreateRL := middleware.NewIPRateLimiter(rl.AuthCreatePerIPPerMin)
	readRL := middleware.NewIPRateLimiter(rl.ReadPerIPPerMin)
	writeRL := middleware.NewIPRateLimiter(rl.WritePerIPPerMin)
	wsUpgradeRL := middleware.NewIPRateLimiter(rl.WSUpgradePerIPPerMin)
	healthHandler := api.NewHealthHandler(sqlDB.PingContext)

	router.GET("/health", readRL.Middleware(), healthHandler.Handle)

	if cfg.PublicIngress() {
		networks, err := cfg.TrustedProxyNetworks()
		if err != nil {
			return nil, err
		}
		router.Use(middleware.RequireHTTPSProxy(networks))
	}

	v1 := router.Group("/v1")
	v1.Use(middleware.LimitRequestBody(cfg.HTTP.MaxJSONBodyBytes))

	token := os.Getenv("MUXAGENT_TURN_TOKEN")
	secret := os.Getenv("MUXAGENT_TURN_SECRET")
	if token != "" || secret != "" {
		if !cfg.PublicIngress() || len(token) < 32 || len(secret) < 32 || token == secret {
			return nil, fmt.Errorf("TURN requires public HTTPS and two distinct secrets of at least 32 bytes")
		}
		v1.POST("/turn", authCreateRL.Middleware(), api.TURNHandler(token, secret))
	}

	// Auth routes
	auth := v1.Group("/auth")
	auth.POST("/request", authCreateRL.Middleware(), authHandler.AuthRequest)
	auth.GET(":id", readRL.Middleware(), authHandler.AuthStatus)
	auth.POST(":id/approve", writeRL.Middleware(), authHandler.ApproveAuth)

	// Keyring routes
	keyring := v1.Group("/keyring")
	keyring.GET(":master_id", readRL.Middleware(), tokenAuth.RequireMasterAccess(), keyringHandler.Get)
	keyring.GET(":master_id/updates", readRL.Middleware(), tokenAuth.RequireMasterAccess(), keyringHandler.ListUpdates)
	keyring.POST(":master_id/update", writeRL.Middleware(), tokenAuth.RequireMasterAccess(), keyringHandler.Update)

	// Device routes
	device := v1.Group("/device")
	device.PUT("/token", writeRL.Middleware(), deviceHandler.UpsertToken)
	device.DELETE("/token", writeRL.Middleware(), deviceHandler.DeleteToken)

	// WebSocket
	router.GET("/ws", wsUpgradeRL.Middleware(), wsHandler.HandleWS)

	return router, nil
}
