package api

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/rs/zerolog"

	"github.com/sencloud/finme-backend/internal/platform"
	"github.com/sencloud/finme-backend/internal/store"
	"github.com/sencloud/finme-backend/internal/xi"
)

// TestXiDesktopWSThroughFullRouter 验证经由完整 NewRouter（含 loggerMiddleware 与
// metricsMiddleware）时，/v1/xi/desktop/ws 能完成真实 HTTP 101 WebSocket 握手并收发 ping/pong。
func TestXiDesktopWSThroughFullRouter(t *testing.T) {
	ctx := context.Background()
	st, err := store.Open(platform.DBConfig{Path: filepath.Join(t.TempDir(), "ws.db")})
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer func() { _ = st.Close() }()

	now := time.Now().UnixMilli()
	res, err := st.DB.Exec(`INSERT INTO users (uuid, nickname, created_at, updated_at) VALUES ('u-ws', 'WS测试', ?, ?)`, now, now)
	if err != nil {
		t.Fatalf("seed user: %v", err)
	}
	uid, _ := res.LastInsertId()

	xiSvc := xi.NewService(xi.NewSQLiteRepo(st), xi.NewHub(), filepath.Join(t.TempDir(), "files"))
	pair, err := xiSvc.RequestPair(ctx, "TestPC", "windows", "x86_64")
	if err != nil {
		t.Fatalf("RequestPair: %v", err)
	}
	machine, err := xiSvc.ClaimPair(ctx, uid, pair.Code, "")
	if err != nil {
		t.Fatalf("ClaimPair: %v", err)
	}
	poll, err := xiSvc.PollPair(ctx, pair.Code, pair.PollSecret)
	if err != nil || poll.MachineToken == "" {
		t.Fatalf("PollPair: %+v err=%v", poll, err)
	}

	cfg := &platform.Config{}
	router := NewRouter(&Deps{
		Config: cfg,
		Logger: zerolog.Nop(),
		Store:  st,
		Xi:     xiSvc,
	})
	srv := httptest.NewServer(router)
	defer srv.Close()

	wsURL := "ws" + strings.TrimPrefix(srv.URL, "http") + "/v1/xi/desktop/ws"
	conn, resp, err := websocket.Dial(ctx, wsURL, &websocket.DialOptions{
		HTTPHeader: http.Header{
			"Authorization": []string{"Bearer " + poll.MachineToken},
		},
	})
	if err != nil {
		t.Fatalf("websocket dial failed (resp=%+v): %v", resp, err)
	}
	defer conn.Close(websocket.StatusNormalClosure, "done")

	// 发 ping 期望收到 pong，且 Hub 显示在线
	pingBytes, _ := json.Marshal(xi.WSFrame{Type: xi.FramePing, ID: "p1"})
	if err := conn.Write(ctx, websocket.MessageText, pingBytes); err != nil {
		t.Fatalf("write ping: %v", err)
	}
	_, raw, err := conn.Read(ctx)
	if err != nil {
		t.Fatalf("read pong: %v", err)
	}
	var pong xi.WSFrame
	if err := json.Unmarshal(raw, &pong); err != nil || pong.Type != xi.FramePong || pong.ID != "p1" {
		t.Fatalf("unexpected pong frame: %s", string(raw))
	}
	if !xiSvc.Hub().IsOnline(machine.ID) {
		t.Fatal("expected machine to be online in hub")
	}
}
