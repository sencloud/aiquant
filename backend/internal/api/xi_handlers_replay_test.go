package api

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/go-chi/chi/v5"
	"github.com/google/uuid"
	"github.com/rs/zerolog"

	"github.com/sencloud/finme-backend/internal/platform"
	"github.com/sencloud/finme-backend/internal/store"
	"github.com/sencloud/finme-backend/internal/xi"
)

func xiStreamFixture(t *testing.T) (*Deps, *xi.Session, string, *httptest.Server) {
	t.Helper()
	st, err := store.Open(platform.DBConfig{Path: filepath.Join(t.TempDir(), "stream.db"), BusyTimeoutMs: 5000, MaxIdleConns: 4})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })
	res, err := st.DB.Exec(`INSERT INTO users (uuid, nickname, created_at, updated_at) VALUES ('u', '测试', 1, 1)`)
	if err != nil {
		t.Fatal(err)
	}
	uid, _ := res.LastInsertId()
	ctx := context.Background()
	svc := xi.NewService(xi.NewSQLiteRepo(st), xi.NewHub(), t.TempDir())
	pair, err := svc.RequestPair(ctx, "PC", "windows", "x64")
	if err != nil {
		t.Fatal(err)
	}
	machine, err := svc.ClaimPair(ctx, uid, pair.Code, "")
	if err != nil {
		t.Fatal(err)
	}
	poll, err := svc.PollPair(ctx, pair.Code, pair.PollSecret)
	if err != nil {
		t.Fatal(err)
	}
	sess, err := svc.CreateSession(ctx, uid, xi.CreateSessionInput{MachineID: machine.ID})
	if err != nil {
		t.Fatal(err)
	}
	d := &Deps{Xi: svc, Store: st, Logger: zerolog.Nop()}
	router := chi.NewRouter()
	router.Use(func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			next.ServeHTTP(w, r.WithContext(context.WithValue(r.Context(), userCtxKey{}, UserContext{UserID: uid})))
		})
	})
	router.Get("/ws", handleXiDesktopWS(d))
	router.Get("/{id}/events", xiSessionEventsSSE(d, 100*time.Millisecond))
	router.Post("/{id}/cancel", handleXiCancelTask(d))
	srv := httptest.NewServer(router)
	t.Cleanup(srv.Close)
	return d, sess, poll.MachineToken, srv
}

func TestXiWSReplayAndCancelContract(t *testing.T) {
	d, s, token, srv := xiStreamFixture(t)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	var conn *websocket.Conn
	send := func(kind xi.FrameType, id string, payload any) {
		t.Helper()
		raw, err := json.Marshal(map[string]any{"type": kind, "id": id, "payload": payload})
		if err != nil {
			t.Fatal(err)
		}
		if err := conn.Write(ctx, websocket.MessageText, raw); err != nil {
			t.Fatal(err)
		}
	}
	expect := func(kind xi.FrameType, id string) {
		t.Helper()
		_, raw, err := conn.Read(ctx)
		if err != nil {
			t.Fatal(err)
		}
		var f xi.WSFrame
		if json.Unmarshal(raw, &f) != nil || f.Type != kind || f.ID != id || (kind == xi.FrameTaskAck && len(f.Payload) != 0) {
			t.Fatalf("want %s %s, got %s", kind, id, raw)
		}
	}
	barrier := func() {
		send(xi.FramePing, "ping", nil)
		expect(xi.FramePong, "ping")
	}
	connect := func() {
		t.Helper()
		ws, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(srv.URL, "http")+"/ws?token="+token, nil)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = ws.CloseNow() })
		conn = ws
		barrier()
	}
	dispatch := func() string {
		t.Helper()
		res, err := d.Xi.DispatchTask(ctx, s.UserID, s.ID, xi.DispatchTaskInput{Prompt: "run"})
		if err != nil {
			t.Fatal(err)
		}
		expect(xi.FrameRunTask, res.TaskID)
		return res.TaskID
	}
	connect()
	a := dispatch()
	artifactID, doneID := uuid.NewString(), uuid.NewString()
	artifact := xi.TaskEventPayload{SessionID: s.ID, TaskID: a, Kind: xi.EventArtifact, Data: json.RawMessage(`{"delivery_error":"timeout","retry_id":"r1"}`)}
	done := xi.TaskEventPayload{SessionID: s.ID, TaskID: a, Kind: xi.EventTaskDone}
	send(xi.FrameTaskEvent, artifactID, artifact)
	expect(xi.FrameTaskAck, artifactID)
	// 强制写入失败：不能 ACK 或允许后续 sync 越过失败的终态。
	if _, err := d.Store.DB.Exec(`CREATE TRIGGER fail_done BEFORE INSERT ON xi_events BEGIN SELECT RAISE(ABORT, 'fail'); END`); err != nil {
		t.Fatal(err)
	}
	send(xi.FrameTaskEvent, doneID, done)
	if _, raw, err := conn.Read(ctx); err == nil || ctx.Err() != nil {
		t.Fatalf("want disconnect on write failure, got %s err=%v", raw, err)
	}
	if _, err := d.Store.DB.Exec(`DROP TRIGGER fail_done`); err != nil {
		t.Fatal(err)
	}
	connect()
	send(xi.FrameTaskEvent, artifactID, artifact)
	send(xi.FrameTaskEvent, doneID, done)
	send(xi.FrameTaskEvent, doneID, done)
	expect(xi.FrameTaskAck, artifactID)
	expect(xi.FrameTaskAck, doneID)
	expect(xi.FrameTaskAck, doneID)
	b := dispatch()
	send(xi.FrameTaskSync, "", xi.TaskSyncPayload{Tasks: []xi.TaskRef{}})
	send(xi.FrameTaskEvent, uuid.Nil.String(), artifact)
	expect(xi.FrameTaskAck, uuid.Nil.String())
	// 旧桌面没有 frame id，不回 ACK，两个相同的增量也不合并。
	for i := 0; i < 2; i++ {
		send(xi.FrameTaskEvent, "", xi.TaskEventPayload{SessionID: s.ID, TaskID: b, Kind: xi.EventTextDelta})
	}
	barrier()
	events, err := d.Xi.ListEventsAfter(ctx, s.UserID, s.ID, 0, 50)
	if err != nil || len(events) != 6 || events[1].Kind != xi.EventArtifact || string(events[1].Data) != string(artifact.Data) ||
		events[2].Kind != xi.EventTaskDone || events[3].TaskID != b || events[5].Kind != xi.EventTextDelta {
		t.Fatalf("unexpected replay: %+v err=%v", events, err)
	}
	for i, id := range []string{a, b, b} {
		resp, err := srv.Client().Post(srv.URL+"/"+s.ID+"/cancel", "application/json", strings.NewReader(`{"task_id":"`+id+`"}`))
		if err != nil {
			t.Fatal(err)
		}
		var result struct {
			OK         bool      `json:"ok"`
			CancelSent *bool     `json:"cancel_sent"`
			Event      *xi.Event `json:"event"`
		}
		err = json.NewDecoder(resp.Body).Decode(&result)
		resp.Body.Close()
		if err != nil || resp.StatusCode != 200 || !result.OK || result.CancelSent == nil || *result.CancelSent != (i == 1) ||
			result.Event == nil || result.Event.TaskID != id || !result.Event.Kind.IsTerminal() {
			t.Fatalf("cancel %d: %+v err=%v", i, result, err)
		}
		if i == 1 {
			expect(xi.FrameCancelTask, b)
		}
	}
	barrier()
}

func TestXiSSEPagesWakeupAndHeartbeat(t *testing.T) {
	d, s, _, srv := xiStreamFixture(t)
	insert := func(n int) {
		t.Helper()
		_, err := d.Store.DB.Exec(`
			WITH RECURSIVE nums(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM nums WHERE n < ?)
			INSERT INTO xi_events (session_id, task_id, kind, payload_json, created_at)
			SELECT ?, 'task', 'text_delta', '{}', n FROM nums`, n, s.ID)
		if err != nil {
			t.Fatal(err)
		}
	}
	insert(1203)
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, "GET", srv.URL+"/"+s.ID+"/events?after_seq=7", nil)
	if err != nil {
		t.Fatal(err)
	}
	resp, err := srv.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	scanner := bufio.NewScanner(resp.Body)
	next := func() string {
		t.Helper()
		if !scanner.Scan() {
			t.Fatalf("unexpected SSE end: %v", scanner.Err())
		}
		return scanner.Text()
	}
	readIDs := func(first, last int) {
		t.Helper()
		for want := first; want <= last; want++ {
			line := next()
			for strings.HasPrefix(line, ": ping") {
				next()
				line = next()
			}
			if line != fmt.Sprintf("id: %d", want) || next() != "event: text_delta" || !strings.HasPrefix(next(), "data: ") || next() != "" {
				t.Fatalf("expected seq %d, got %q", want, line)
			}
		}
	}
	readIDs(8, 1203)
	if next() != ": ready" || next() != "" {
		t.Fatal("ready must follow the full backlog")
	}
	insert(1000)
	// 通知 seq 故意乱序且远超实际值，不能直接用作 SSE 游标。
	for seq := int64(9999); seq > 9800; seq-- {
		d.Xi.Hub().PublishEvent(xi.Event{SessionID: s.ID, Seq: seq})
	}
	readIDs(1204, 2203)
	// 完全丢失最后一条通知时，心跳仍会从数据库读到事件。
	for next() != ": ping" {
		t.Fatal("expected heartbeat")
	}
	next()
	insert(1)
	readIDs(2204, 2204)
}
