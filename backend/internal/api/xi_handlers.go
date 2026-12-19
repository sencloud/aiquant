package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
	"github.com/go-chi/chi/v5"

	"github.com/sencloud/finme-backend/internal/platform"
	"github.com/sencloud/finme-backend/internal/xi"
)

// mountXiLong 挂载无 60s 全局超时的长连接路由：
//   - 桌面端 WebSocket（自有 machine_token 鉴权）
//   - 手机端 SSE 事件流（受 JWT 保护）
func mountXiLong(r chi.Router, d *Deps) {
	// 桌面端 WebSocket（自有 machine_token 鉴权，不走用户 JWT）。
	r.Get("/xi/desktop/ws", handleXiDesktopWS(d))

	// 手机端 SSE 实时事件流（JWT 保护）。
	r.Group(func(r chi.Router) {
		r.Use(JWTMiddleware(d.Auth))
		r.Get("/xi/sessions/{id}/events", handleXiSessionEventsSSE(d))
	})
}

// mountXiPublic 挂载桌面端配对与桌面文件传输路由（免用户 JWT）。
func mountXiPublic(r chi.Router, d *Deps) {
	r.Post("/xi/pair/request", handleXiPairRequest(d))
	r.Get("/xi/pair/poll", handleXiPairPoll(d))
	r.Post("/xi/desktop/files", handleXiDesktopFileUpload(d))
	r.Get("/xi/desktop/files/{id}", handleXiDesktopFileDownload(d))
}

// mountXiPrivate 挂载手机端受 JWT 保护的业务路由。
func mountXiPrivate(r chi.Router, d *Deps) {
	r.Post("/xi/pair/claim", handleXiPairClaim(d))
	r.Get("/xi/machines", handleXiListMachines(d))
	r.Delete("/xi/machines/{id}", handleXiDeleteMachine(d))
	r.Post("/xi/machines/{id}/rpc", handleXiMachineRPC(d))

	r.Get("/xi/sessions", handleXiListSessions(d))
	r.Post("/xi/sessions", handleXiCreateSession(d))
	r.Patch("/xi/sessions/{id}", handleXiUpdateSession(d))
	r.Delete("/xi/sessions/{id}", handleXiDeleteSession(d))

	r.Post("/xi/sessions/{id}/tasks", handleXiDispatchTask(d))
	r.Post("/xi/sessions/{id}/cancel", handleXiCancelTask(d))
	r.Get("/xi/sessions/{id}/history", handleXiListEvents(d))

	r.Post("/xi/files", handleXiUserFileUpload(d))
	r.Get("/xi/files/{id}", handleXiUserFileDownload(d))
}

// ── 桌面端 WebSocket 适配器（Adapter Pattern）─────────────────────────

type wsDesktopSender struct {
	conn *websocket.Conn
	mu   sync.Mutex
}

func (s *wsDesktopSender) SendFrame(ctx context.Context, frame xi.WSFrame) error {
	b, err := json.Marshal(frame)
	if err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	wctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	return s.conn.Write(wctx, websocket.MessageText, b)
}

func (s *wsDesktopSender) Close() error {
	return s.conn.Close(websocket.StatusNormalClosure, "replaced or disconnected")
}

func handleXiDesktopWS(d *Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if d.Xi == nil {
			WriteError(w, r, platform.ErrUnavailable("XI.NOT_CONFIGURED", errors.New("xi service disabled")))
			return
		}
		tok := extractBearerOrQueryToken(r)
		machine, err := d.Xi.AuthenticateMachine(r.Context(), tok)
		if err != nil {
			WriteError(w, r, platform.ErrUnauthorized("XI.MACHINE_UNAUTHORIZED", "invalid machine token"))
			return
		}

		// 清空 http.Server 默认读写超时，交由 WebSocket 心跳维持存活。
		rc := http.NewResponseController(w)
		_ = rc.SetWriteDeadline(time.Time{})
		_ = rc.SetReadDeadline(time.Time{})

		conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{
			InsecureSkipVerify: true, // Tauri 桌面客户端 Origin 可能是 tauri://localhost
		})
		if err != nil {
			d.Logger.Warn().Str("machine_id", machine.ID).Err(err).Msg("xi desktop ws accept failed")
			return
		}
		conn.SetReadLimit(4 << 20) // 单帧上限 4 MB

		sender := &wsDesktopSender{conn: conn}
		connID := d.Xi.Hub().RegisterDesktop(machine.ID, sender)
		defer func() {
			d.Xi.Hub().UnregisterDesktop(machine.ID, connID)
			_ = conn.Close(websocket.StatusNormalClosure, "bye")
		}()

		d.Logger.Info().Str("machine_id", machine.ID).Str("name", machine.Name).Msg("xi desktop connected")

		ctx := r.Context()
		for {
			_, raw, err := conn.Read(ctx)
			if err != nil {
				d.Logger.Info().Str("machine_id", machine.ID).Err(err).Msg("xi desktop disconnected")
				return
			}
			var frame xi.WSFrame
			if err := json.Unmarshal(raw, &frame); err != nil {
				continue
			}
			switch frame.Type {
			case xi.FramePing:
				_ = d.Xi.HandleDesktopPing(ctx, machine.ID)
				_ = sender.SendFrame(ctx, xi.WSFrame{Type: xi.FramePong, ID: frame.ID})
			case xi.FrameHello:
				var p xi.HelloPayload
				if json.Unmarshal(frame.Payload, &p) == nil {
					_ = d.Xi.HandleDesktopHello(ctx, machine.ID, p)
				}
			case xi.FrameSessionBound:
				var p xi.SessionBoundPayload
				if json.Unmarshal(frame.Payload, &p) == nil {
					_ = d.Xi.HandleSessionBound(ctx, machine.ID, p)
				}
			case xi.FrameTaskEvent:
				var p xi.TaskEventPayload
				if json.Unmarshal(frame.Payload, &p) == nil {
					_ = d.Xi.HandleDesktopEvent(ctx, machine.ID, p)
				}
			case xi.FrameRPCResult:
				var p xi.RPCResultPayload
				if json.Unmarshal(frame.Payload, &p) == nil {
					d.Xi.Hub().ResolveRPC(p)
				}
			}
		}
	}
}

// ── 手机端 SSE 实时事件流 ──────────────────────────────────────────────

func handleXiSessionEventsSSE(d *Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if d.Xi == nil {
			WriteError(w, r, platform.ErrUnavailable("XI.NOT_CONFIGURED", errors.New("xi service disabled")))
			return
		}
		uc := MustUser(r)
		sessionID := chi.URLParam(r, "id")
		if _, err := d.Xi.GetOwnedSession(r.Context(), uc.UserID, sessionID); err != nil {
			writeXiError(w, r, err)
			return
		}

		afterSeq, _ := strconv.ParseInt(strings.TrimSpace(r.URL.Query().Get("after_seq")), 10, 64)
		flusher, ok := w.(http.Flusher)
		if !ok {
			WriteError(w, r, platform.ErrInternal("SSE.NO_FLUSHER", errors.New("response writer is not a flusher")))
			return
		}

		// 先订阅、后查库，按 seq 去重，确保零漏事件。
		subCh, unsub := d.Xi.Hub().Subscribe(sessionID)
		defer unsub()

		backlog, err := d.Xi.ListEventsAfter(r.Context(), uc.UserID, sessionID, afterSeq, 500)
		if err != nil {
			writeXiError(w, r, err)
			return
		}

		rc := http.NewResponseController(w)
		_ = rc.SetWriteDeadline(time.Time{})
		_ = rc.SetReadDeadline(time.Time{})

		w.Header().Set("Content-Type", "text/event-stream")
		w.Header().Set("Cache-Control", "no-cache, no-transform")
		w.Header().Set("Connection", "keep-alive")
		w.Header().Set("X-Accel-Buffering", "no")
		w.WriteHeader(http.StatusOK)

		lastSeq := afterSeq
		writeSSE := func(ev xi.Event) bool {
			if ev.Seq <= lastSeq {
				return true
			}
			b, err := json.Marshal(ev)
			if err != nil {
				return true
			}
			if _, err := fmt.Fprintf(w, "id: %d\nevent: %s\ndata: %s\n\n", ev.Seq, ev.Kind, b); err != nil {
				return false
			}
			lastSeq = ev.Seq
			flusher.Flush()
			return true
		}

		for _, ev := range backlog {
			if !writeSSE(ev) {
				return
			}
		}
		_, _ = fmt.Fprint(w, ": ready\n\n")
		flusher.Flush()

		ticker := time.NewTicker(sseHeartbeatInterval)
		defer ticker.Stop()
		for {
			select {
			case <-r.Context().Done():
				return
			case ev := <-subCh:
				if !writeSSE(ev) {
					return
				}
			case <-ticker.C:
				if _, err := fmt.Fprint(w, ": ping\n\n"); err != nil {
					return
				}
				flusher.Flush()
			}
		}
	}
}

// ── 配对与设备管理 Handlers ───────────────────────────────────────────

func handleXiPairRequest(d *Deps) http.HandlerFunc {
	type reqBody struct {
		MachineName string `json:"machine_name"`
		OS          string `json:"os"`
		Arch        string `json:"arch"`
	}
	return func(w http.ResponseWriter, r *http.Request) {
		if d.Xi == nil {
			WriteError(w, r, platform.ErrUnavailable("XI.NOT_CONFIGURED", errors.New("xi service disabled")))
			return
		}
		var body reqBody
		if err := DecodeJSON(r, &body); err != nil {
			WriteError(w, r, err)
			return
		}
		res, err := d.Xi.RequestPair(r.Context(), body.MachineName, body.OS, body.Arch)
		if err != nil {
			writeXiError(w, r, err)
			return
		}
		WriteJSON(w, http.StatusOK, res)
	}
}

func handleXiPairPoll(d *Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if d.Xi == nil {
			WriteError(w, r, platform.ErrUnavailable("XI.NOT_CONFIGURED", errors.New("xi service disabled")))
			return
		}
		code := r.URL.Query().Get("code")
		secret := r.URL.Query().Get("secret")
		res, err := d.Xi.PollPair(r.Context(), code, secret)
		if err != nil {
			writeXiError(w, r, err)
			return
		}
		WriteJSON(w, http.StatusOK, res)
	}
}

func handleXiPairClaim(d *Deps) http.HandlerFunc {
	type reqBody struct {
		Code string `json:"code"`
		Name string `json:"name,omitempty"`
	}
	return func(w http.ResponseWriter, r *http.Request) {
		if d.Xi == nil {
			WriteError(w, r, platform.ErrUnavailable("XI.NOT_CONFIGURED", errors.New("xi service disabled")))
			return
		}
		uc := MustUser(r)
		var body reqBody
		if err := DecodeJSON(r, &body); err != nil {
			WriteError(w, r, err)
			return
		}
		m, err := d.Xi.ClaimPair(r.Context(), uc.UserID, body.Code, body.Name)
		if err != nil {
			writeXiError(w, r, err)
			return
		}
		WriteJSON(w, http.StatusOK, map[string]any{"machine": m})
	}
}

func handleXiListMachines(d *Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if d.Xi == nil {
			WriteError(w, r, platform.ErrUnavailable("XI.NOT_CONFIGURED", errors.New("xi service disabled")))
			return
		}
		uc := MustUser(r)
		list, err := d.Xi.ListMachines(r.Context(), uc.UserID)
		if err != nil {
			writeXiError(w, r, err)
			return
		}
		WriteJSON(w, http.StatusOK, map[string]any{"machines": list})
	}
}

func handleXiDeleteMachine(d *Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if d.Xi == nil {
			WriteError(w, r, platform.ErrUnavailable("XI.NOT_CONFIGURED", errors.New("xi service disabled")))
			return
		}
		uc := MustUser(r)
		if err := d.Xi.DeleteMachine(r.Context(), uc.UserID, chi.URLParam(r, "id")); err != nil {
			writeXiError(w, r, err)
			return
		}
		WriteJSON(w, http.StatusOK, map[string]any{"ok": true})
	}
}

func handleXiMachineRPC(d *Deps) http.HandlerFunc {
	type reqBody struct {
		Method string          `json:"method"`
		Params json.RawMessage `json:"params,omitempty"`
	}
	return func(w http.ResponseWriter, r *http.Request) {
		if d.Xi == nil {
			WriteError(w, r, platform.ErrUnavailable("XI.NOT_CONFIGURED", errors.New("xi service disabled")))
			return
		}
		uc := MustUser(r)
		var body reqBody
		if err := DecodeJSON(r, &body); err != nil {
			WriteError(w, r, err)
			return
		}
		res, err := d.Xi.CallMachineRPC(r.Context(), uc.UserID, chi.URLParam(r, "id"), body.Method, body.Params)
		if err != nil {
			writeXiError(w, r, err)
			return
		}
		WriteJSON(w, http.StatusOK, res)
	}
}

// ── 会话与任务 Handlers ───────────────────────────────────────────────

func handleXiListSessions(d *Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if d.Xi == nil {
			WriteError(w, r, platform.ErrUnavailable("XI.NOT_CONFIGURED", errors.New("xi service disabled")))
			return
		}
		uc := MustUser(r)
		list, err := d.Xi.ListSessions(r.Context(), uc.UserID, 50)
		if err != nil {
			writeXiError(w, r, err)
			return
		}
		WriteJSON(w, http.StatusOK, map[string]any{"sessions": list})
	}
}

func handleXiCreateSession(d *Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if d.Xi == nil {
			WriteError(w, r, platform.ErrUnavailable("XI.NOT_CONFIGURED", errors.New("xi service disabled")))
			return
		}
		uc := MustUser(r)
		var body xi.CreateSessionInput
		if err := DecodeJSON(r, &body); err != nil {
			WriteError(w, r, err)
			return
		}
		sess, err := d.Xi.CreateSession(r.Context(), uc.UserID, body)
		if err != nil {
			writeXiError(w, r, err)
			return
		}
		WriteJSON(w, http.StatusOK, map[string]any{"session": sess})
	}
}

func handleXiUpdateSession(d *Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if d.Xi == nil {
			WriteError(w, r, platform.ErrUnavailable("XI.NOT_CONFIGURED", errors.New("xi service disabled")))
			return
		}
		uc := MustUser(r)
		var body xi.UpdateSessionInput
		if err := DecodeJSON(r, &body); err != nil {
			WriteError(w, r, err)
			return
		}
		sess, err := d.Xi.UpdateSession(r.Context(), uc.UserID, chi.URLParam(r, "id"), body)
		if err != nil {
			writeXiError(w, r, err)
			return
		}
		WriteJSON(w, http.StatusOK, map[string]any{"session": sess})
	}
}

func handleXiDeleteSession(d *Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if d.Xi == nil {
			WriteError(w, r, platform.ErrUnavailable("XI.NOT_CONFIGURED", errors.New("xi service disabled")))
			return
		}
		uc := MustUser(r)
		if err := d.Xi.DeleteSession(r.Context(), uc.UserID, chi.URLParam(r, "id")); err != nil {
			writeXiError(w, r, err)
			return
		}
		WriteJSON(w, http.StatusOK, map[string]any{"ok": true})
	}
}

func handleXiDispatchTask(d *Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if d.Xi == nil {
			WriteError(w, r, platform.ErrUnavailable("XI.NOT_CONFIGURED", errors.New("xi service disabled")))
			return
		}
		uc := MustUser(r)
		var body xi.DispatchTaskInput
		if err := DecodeJSON(r, &body); err != nil {
			WriteError(w, r, err)
			return
		}
		res, err := d.Xi.DispatchTask(r.Context(), uc.UserID, chi.URLParam(r, "id"), body)
		if err != nil {
			writeXiError(w, r, err)
			return
		}
		WriteJSON(w, http.StatusOK, res)
	}
}

func handleXiCancelTask(d *Deps) http.HandlerFunc {
	type reqBody struct {
		TaskID string `json:"task_id,omitempty"`
	}
	return func(w http.ResponseWriter, r *http.Request) {
		if d.Xi == nil {
			WriteError(w, r, platform.ErrUnavailable("XI.NOT_CONFIGURED", errors.New("xi service disabled")))
			return
		}
		uc := MustUser(r)
		var body reqBody
		_ = DecodeJSON(r, &body)
		if err := d.Xi.CancelTask(r.Context(), uc.UserID, chi.URLParam(r, "id"), body.TaskID); err != nil {
			writeXiError(w, r, err)
			return
		}
		WriteJSON(w, http.StatusOK, map[string]any{"ok": true})
	}
}

func handleXiListEvents(d *Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if d.Xi == nil {
			WriteError(w, r, platform.ErrUnavailable("XI.NOT_CONFIGURED", errors.New("xi service disabled")))
			return
		}
		uc := MustUser(r)
		afterSeq, _ := strconv.ParseInt(strings.TrimSpace(r.URL.Query().Get("after_seq")), 10, 64)
		list, err := d.Xi.ListEventsAfter(r.Context(), uc.UserID, chi.URLParam(r, "id"), afterSeq, 500)
		if err != nil {
			writeXiError(w, r, err)
			return
		}
		WriteJSON(w, http.StatusOK, map[string]any{"events": list})
	}
}

// ── 文件中转 Handlers（手机 ↔ 电脑共享）────────────────────────────────

func handleXiUserFileUpload(d *Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if d.Xi == nil {
			WriteError(w, r, platform.ErrUnavailable("XI.NOT_CONFIGURED", errors.New("xi service disabled")))
			return
		}
		uc := MustUser(r)
		handleFileUploadCommon(w, r, d, uc.UserID)
	}
}

func handleXiDesktopFileUpload(d *Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if d.Xi == nil {
			WriteError(w, r, platform.ErrUnavailable("XI.NOT_CONFIGURED", errors.New("xi service disabled")))
			return
		}
		m, err := d.Xi.AuthenticateMachine(r.Context(), extractBearerOrQueryToken(r))
		if err != nil {
			WriteError(w, r, platform.ErrUnauthorized("XI.MACHINE_UNAUTHORIZED", "invalid machine token"))
			return
		}
		handleFileUploadCommon(w, r, d, m.UserID)
	}
}

func handleFileUploadCommon(w http.ResponseWriter, r *http.Request, d *Deps, userID int64) {
	if err := r.ParseMultipartForm(24 << 20); err != nil {
		WriteError(w, r, platform.ErrBadRequest("XI.FILE_MULTIPART", "invalid multipart upload", err))
		return
	}
	f, header, err := r.FormFile("file")
	if err != nil {
		WriteError(w, r, platform.ErrBadRequest("XI.FILE_MISSING", "missing form field 'file'", err))
		return
	}
	defer f.Close()

	sessionID := strings.TrimSpace(r.FormValue("session_id"))
	mimeType := header.Header.Get("Content-Type")
	rec, err := d.Xi.SaveFile(r.Context(), userID, sessionID, header.Filename, mimeType, f)
	if err != nil {
		writeXiError(w, r, err)
		return
	}
	WriteJSON(w, http.StatusOK, map[string]any{"file": rec})
}

func handleXiUserFileDownload(d *Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if d.Xi == nil {
			WriteError(w, r, platform.ErrUnavailable("XI.NOT_CONFIGURED", errors.New("xi service disabled")))
			return
		}
		uc := MustUser(r)
		serveXiFile(w, r, d, uc.UserID, chi.URLParam(r, "id"))
	}
}

func handleXiDesktopFileDownload(d *Deps) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if d.Xi == nil {
			WriteError(w, r, platform.ErrUnavailable("XI.NOT_CONFIGURED", errors.New("xi service disabled")))
			return
		}
		m, err := d.Xi.AuthenticateMachine(r.Context(), extractBearerOrQueryToken(r))
		if err != nil {
			WriteError(w, r, platform.ErrUnauthorized("XI.MACHINE_UNAUTHORIZED", "invalid machine token"))
			return
		}
		serveXiFile(w, r, d, m.UserID, chi.URLParam(r, "id"))
	}
}

func serveXiFile(w http.ResponseWriter, r *http.Request, d *Deps, userID int64, fileID string) {
	rec, err := d.Xi.GetFileForUser(r.Context(), userID, fileID)
	if err != nil {
		writeXiError(w, r, err)
		return
	}
	f, err := os.Open(rec.DiskPath)
	if err != nil {
		WriteError(w, r, platform.ErrNotFound("XI.FILE_MISSING", "file expired or deleted"))
		return
	}
	defer f.Close()
	w.Header().Set("Content-Type", rec.MimeType)
	escaped := url.PathEscape(filepath.Base(rec.Filename))
	w.Header().Set("Content-Disposition", fmt.Sprintf(`inline; filename="%s"; filename*=UTF-8''%s`, escaped, escaped))
	http.ServeContent(w, r, rec.Filename, time.UnixMilli(rec.CreatedAt), f)
}

// ── 辅助函数 ──────────────────────────────────────────────────────────

func extractBearerOrQueryToken(r *http.Request) string {
	h := r.Header.Get("Authorization")
	if strings.HasPrefix(h, "Bearer ") {
		return strings.TrimSpace(strings.TrimPrefix(h, "Bearer "))
	}
	return strings.TrimSpace(r.URL.Query().Get("token"))
}

func writeXiError(w http.ResponseWriter, r *http.Request, err error) {
	switch {
	case errors.Is(err, xi.ErrNotFound):
		WriteError(w, r, platform.ErrNotFound("XI.NOT_FOUND", "资源不存在"))
	case errors.Is(err, xi.ErrForbidden):
		WriteError(w, r, platform.ErrForbidden("XI.FORBIDDEN", "无权访问该资源"))
	case errors.Is(err, xi.ErrInvalidInput):
		WriteError(w, r, platform.ErrBadRequest("XI.INVALID_INPUT", "请求参数不合法", err))
	case errors.Is(err, xi.ErrPairExpired):
		WriteError(w, r, platform.ErrBadRequest("XI.PAIR_EXPIRED", "配对码已过期，请在电脑端刷新", err))
	case errors.Is(err, xi.ErrPairAlreadyUsed):
		WriteError(w, r, platform.ErrConflict("XI.PAIR_USED", "配对码已被使用"))
	case errors.Is(err, xi.ErrMachineOffline):
		WriteError(w, r, platform.ErrConflict("XI.MACHINE_OFFLINE", "电脑当前离线，请检查桌面应用是否运行"))
	case errors.Is(err, xi.ErrMachinePaused):
		WriteError(w, r, platform.ErrConflict("XI.MACHINE_PAUSED", "电脑已开启暂停接单"))
	case errors.Is(err, xi.ErrSessionBusy):
		WriteError(w, r, platform.ErrConflict("XI.SESSION_BUSY", "当前会话有任务正在执行，请等待完成或先停止"))
	case errors.Is(err, xi.ErrRPCTimeout):
		WriteError(w, r, platform.ErrUnavailable("XI.RPC_TIMEOUT", err))
	default:
		WriteError(w, r, platform.ErrInternal("XI.INTERNAL", err))
	}
}
