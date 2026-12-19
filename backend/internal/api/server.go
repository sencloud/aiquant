// Package api 装载 HTTP 路由 / 中间件 / handler。
package api

import (
	"context"
	"encoding/json"
	"net/http"
	"time"

	"github.com/go-chi/chi/v5"
	"github.com/go-chi/chi/v5/middleware"
	"github.com/go-chi/cors"
	"github.com/rs/zerolog"

	"github.com/sencloud/finme-backend/internal/ai/chat"
	"github.com/sencloud/finme-backend/internal/ai/qwen"
	"github.com/sencloud/finme-backend/internal/auth"
	"github.com/sencloud/finme-backend/internal/billing"
	"github.com/sencloud/finme-backend/internal/brief"
	"github.com/sencloud/finme-backend/internal/devices"
	"github.com/sencloud/finme-backend/internal/ding"
	"github.com/sencloud/finme-backend/internal/falsification"
	"github.com/sencloud/finme-backend/internal/fishing"
	"github.com/sencloud/finme-backend/internal/ingest"
	"github.com/sencloud/finme-backend/internal/invite"
	"github.com/sencloud/finme-backend/internal/live"
	"github.com/sencloud/finme-backend/internal/miniapp"
	"github.com/sencloud/finme-backend/internal/onboarding"
	"github.com/sencloud/finme-backend/internal/platform"
	"github.com/sencloud/finme-backend/internal/predict"
	"github.com/sencloud/finme-backend/internal/share"
	"github.com/sencloud/finme-backend/internal/shell"
	"github.com/sencloud/finme-backend/internal/store"
	"github.com/sencloud/finme-backend/internal/story"
	"github.com/sencloud/finme-backend/internal/strategy"
	"github.com/sencloud/finme-backend/internal/trade_review"
	"github.com/sencloud/finme-backend/internal/users"
	"github.com/sencloud/finme-backend/internal/xi"
)

// Deps 是 HTTP 层用到的所有依赖。
type Deps struct {
	Config     *platform.Config
	Logger     zerolog.Logger
	Store      *store.Store
	Auth       *auth.Service
	Users      *users.Service
	Devices    *devices.Service
	Billing    *billing.Service
	Ding       *ding.Service
	Live       *live.Service
	Onboarding *onboarding.Service
	Chat       *chat.Service
	Qwen       *qwen.VisionClient
	Share      *share.Repo
	Shell      *shell.Repo
	Predict    *predict.Service
	Invite     *invite.Service
	// Brief 首页「今天想聊点什么」的读写（由 scheduler 定时生成）。
	Brief *brief.Service
	// Strategy 主策略快照（由 scheduler 定时从外部策略站抓取）。
	Strategy *strategy.Service
	// Falsification 证伪档案（公开读取 + 解锁 + 跑一次证伪）。
	Falsification *falsification.Service
	// Fishing 喜爱钓鱼：出钓指数、禁渔提示、拍照识鱼、渔获日记 / 私人钓点。
	Fishing *fishing.Service
	// MiniApps 对话生成的小应用（发现页）；nil 时接口返回 503。
	MiniApps *miniapp.Service
	// Story 《天亮以前》试用版：进度 / 结局 / AI 自由聊天。
	Story *story.Service
	// TradeReviews 是登录用户的成交复盘历史与云端分析。
	TradeReviews *trade_review.Service
	// Ingest 是本机采集端推上来的行情缓存（补生产出口拿不到的内盘期货实时）。
	Ingest *ingest.Registry
	// Realtime 是行情首页使用的公开实时快照源；nil 时接口返回 503。
	Realtime MarketQuoteSource
	// Xi 是「嘻」远程超级 Agent 中继服务（手机 ↔ Rust 桌面端）。
	Xi *xi.Service
}

// NewRouter 装配业务路由。
func NewRouter(d *Deps) http.Handler {
	r := chi.NewRouter()

	r.Use(middleware.RealIP)
	r.Use(requestIDMiddleware)
	r.Use(loggerMiddleware(d.Logger))
	r.Use(middleware.Recoverer)
	r.Use(cors.Handler(cors.Options{
		AllowedOrigins:   []string{"*"}, // 上线前替换为白名单
		AllowedMethods:   []string{"GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"},
		AllowedHeaders:   []string{"*"},
		ExposedHeaders:   []string{"X-Request-Id"},
		AllowCredentials: false,
		MaxAge:           300,
	}))
	r.Use(metricsMiddleware)

	r.Get("/healthz", handleHealthz(d))
	r.Get("/readyz", handleReadyz(d))
	r.Get("/metrics", handleMetrics(d))

	// 公开分享页：无需登录，浏览器 / 微信直接打开 https://<host>/s/{id}。
	r.Get("/s/{id}", handleSharePage(d))

	// SSE 子路由：JWT + audit，但不挂 middleware.Timeout —— chi 的 timeout
	// 用 http.TimeoutHandler 包了 ResponseWriter，会让 SSE handler 拿不到
	// http.Flusher，且 60s 强制 cancel ctx 切断长流。
	r.Route("/v1", func(r chi.Router) {
		mountXiLong(r, d)
		r.Group(func(r chi.Router) {
			r.Use(JWTMiddleware(d.Auth))
			r.Use(auditMiddleware(d.Store))
			mountAIChat(r, d)
			mountDingLong(r, d)
			mountStory(r, d)
		})

		// 其余路由统一加全局 60s 超时
		r.Group(func(r chi.Router) {
			r.Use(middleware.Timeout(d.Config.Server.WriteTimeout()))

			// 客户端错误上报：不挂 audit middleware（handler 自身已经写一条
			// action='client.error' 的 audit_log，避免重复）。
			mountClientError(r, d)

			r.Group(func(r chi.Router) {
				r.Use(auditMiddleware(d.Store))
				mountAuth(r, d)
				mountBillingPublic(r, d)
			})
			// 鹦鹉螺：市场浏览公开（未登录可看），管理端走 X-Admin-Key。
			mountNautilusPublic(r, d)
			mountNautilusAdmin(r, d)
			mountStoryAdmin(r, d)
			// 本机采集端推送入口：X-Ingest-Key 鉴权，不走用户 JWT。
			mountIngest(r, d)
			// 首页内容（今天想聊点什么）公开：无用户数据，未登录也能看。
			mountAIHomePublic(r, d)
			// 行情首页实时快照：公开只读行情，不涉及用户数据。
			mountMarketRealtimePublic(r, d)
			// 证伪档案公开：获客内容，免登录（不含 report_url，付费字段按解锁状态下发）。
			mountFalsificationPublic(r, d)
			// 喜爱钓鱼公开：出钓指数 / 禁渔提示（无用户数据）。
			mountFishingPublic(r, d)
			// 小应用官方模板：未登录可浏览 / 试运行。
			mountMiniAppsPublic(r, d)
			// 试用版开关：公开读取，客户端据此决定是否显示入口 / 分享。
			mountStoryPublic(r, d)
			// 嘻桌面端配对与文件中转（自有配对秘钥 / machine_token 鉴权）。
			mountXiPublic(r, d)
			r.Group(func(r chi.Router) {
				r.Use(JWTMiddleware(d.Auth))
				r.Use(auditMiddleware(d.Store))
				mountMe(r, d)
				mountDevices(r, d)
				mountBillingPrivate(r, d)
				mountDing(r, d)
				mountLive(r, d)
				mountPortfolioParse(r, d)
				mountTradeReview(r, d)
				mountAIShare(r, d)
				mountNautilus(r, d)
				mountStrategy(r, d)
				mountInvite(r, d)
				mountFalsificationPrivate(r, d)
				mountFishingPrivate(r, d)
				mountMiniAppsPrivate(r, d)
				mountXiPrivate(r, d)
			})
		})
	})

	return r
}

// 简单的 GET /healthz：进程存活。
func handleHealthz(_ *Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		WriteJSON(w, http.StatusOK, map[string]any{
			"status":    "ok",
			"timestamp": time.Now().UnixMilli(),
		})
	}
}

// /readyz：进程 + DB 都正常。
func handleReadyz(d *Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
		defer cancel()
		if err := d.Store.DB.PingContext(ctx); err != nil {
			WriteError(w, r, platform.ErrInternal("DB.PING", err))
			return
		}
		WriteJSON(w, http.StatusOK, map[string]any{"status": "ok"})
	}
}

// WriteJSON 写 JSON 响应（统一的小工具）。
func WriteJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

// WriteError 把任意 error 序列化成 {code,message,request_id}。
func WriteError(w http.ResponseWriter, r *http.Request, err error) {
	apiErr := platform.AsAPIError(err)
	if apiErr.Status >= 500 {
		platform.LoggerFrom(r.Context()).Error().
			Err(apiErr.Internal).
			Str("code", apiErr.Code).
			Msg("server error")
	} else {
		platform.LoggerFrom(r.Context()).Debug().
			Err(apiErr.Internal).
			Str("code", apiErr.Code).
			Msg("client error")
	}
	WriteJSON(w, apiErr.Status, map[string]any{
		"code":       apiErr.Code,
		"message":    apiErr.Message,
		"request_id": middleware.GetReqID(r.Context()),
	})
}

// DecodeJSON 严格 JSON 解码 + 大小限制（256KB，业务请求都够了）。
func DecodeJSON(r *http.Request, dst any) error {
	r.Body = http.MaxBytesReader(nil, r.Body, 256*1024)
	dec := json.NewDecoder(r.Body)
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		return platform.ErrBadRequest("REQUEST.INVALID_JSON", "invalid json body", err)
	}
	if dec.More() {
		return platform.ErrBadRequest("REQUEST.INVALID_JSON", "multiple json values", nil)
	}
	return nil
}

// requestIDMiddleware 用 chi 自带的 RequestID。
var requestIDMiddleware = middleware.RequestID

// loggerMiddleware 把 logger 注入 ctx，并在响应后输出一条访问日志。
func loggerMiddleware(base zerolog.Logger) func(http.Handler) http.Handler {
	return func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			start := time.Now()
			rid := middleware.GetReqID(r.Context())
			l := base.With().Str("request_id", rid).Logger()
			ctx := platform.WithLogger(r.Context(), &l)
			ww := middleware.NewWrapResponseWriter(w, r.ProtoMajor)
			next.ServeHTTP(ww, r.WithContext(ctx))
			l.Info().
				Str("method", r.Method).
				Str("path", r.URL.Path).
				Int("status", ww.Status()).
				Int("size", ww.BytesWritten()).
				Dur("dur", time.Since(start)).
				Str("ip", r.RemoteAddr).
				Msg("request")
		})
	}
}
