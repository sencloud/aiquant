package xi_test

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"sync"
	"testing"

	"github.com/sencloud/finme-backend/internal/store"
	"github.com/sencloud/finme-backend/internal/xi"
)

func taskFixture(t *testing.T) (*xi.Service, *store.Store, *xi.Session, *memDesktopSender) {
	t.Helper()
	ctx := context.Background()
	svc, st, uid := newTestService(t)
	pair, err := svc.RequestPair(ctx, "PC", "windows", "x64")
	if err != nil {
		t.Fatal(err)
	}
	m, err := svc.ClaimPair(ctx, uid, pair.Code, "")
	if err != nil {
		t.Fatal(err)
	}
	sender := &memDesktopSender{}
	svc.Hub().RegisterDesktop(m.ID, sender)
	sess, err := svc.CreateSession(ctx, uid, xi.CreateSessionInput{MachineID: m.ID})
	if err != nil {
		t.Fatal(err)
	}
	return svc, st, sess, sender
}

func dispatch(t *testing.T, svc *xi.Service, sess *xi.Session) string {
	t.Helper()
	task, err := svc.DispatchTask(context.Background(), sess.UserID, sess.ID, xi.DispatchTaskInput{Prompt: "run"})
	if err != nil {
		t.Fatal(err)
	}
	return task.TaskID
}

func TestConcurrentTaskCAS(t *testing.T) {
	ctx := context.Background()
	svc, st, sess, sender := taskFixture(t)
	// 独立 Hub 共用数据库，确保不是进程内锁掩盖了 SQL 竞态。
	const n = 12
	start := make(chan struct{})
	var wg sync.WaitGroup
	for i := 0; i < n; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			other := xi.NewService(xi.NewSQLiteRepo(st), xi.NewHub(), "")
			other.Hub().RegisterDesktop(sess.MachineID, sender)
			<-start
			_, err := other.DispatchTask(ctx, sess.UserID, sess.ID, xi.DispatchTaskInput{Prompt: "concurrent"})
			if err != nil && !errors.Is(err, xi.ErrSessionBusy) {
				t.Errorf("dispatch: %v", err)
			}
		}()
	}
	close(start)
	wg.Wait()
	if len(sender.frames) != 1 || sender.frames[0].Type != xi.FrameRunTask {
		t.Fatalf("dispatch frames: %+v", sender.frames)
	}
	id := sender.frames[0].ID
	replies := make(chan *xi.CancelTaskResult, n)
	start = make(chan struct{})
	for i := 0; i < n; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			<-start
			if i%2 == 0 {
				res, err := svc.CancelTask(ctx, sess.UserID, sess.ID, id)
				if err != nil {
					t.Errorf("cancel: %v", err)
					return
				}
				replies <- res
				return
			}
			err := svc.HandleDesktopEvent(ctx, sess.MachineID, xi.TaskEventPayload{
				SessionID: sess.ID, TaskID: id, Kind: xi.EventTaskDone,
			})
			if err != nil {
				t.Errorf("done: %v", err)
			}
		}()
	}
	close(start)
	wg.Wait()
	close(replies)
	events, err := svc.ListEventsAfter(ctx, sess.UserID, sess.ID, 0, 50)
	if err != nil || len(events) != 2 || !events[1].Kind.IsTerminal() {
		t.Fatalf("events=%+v err=%v", events, err)
	}
	for res := range replies {
		if !res.OK || res.Event == nil || res.Event.Seq != events[1].Seq || res.Event.Kind != events[1].Kind {
			t.Fatalf("cancel did not return authoritative event: %+v", res)
		}
	}
	wantFrames := 1
	if events[1].Kind == xi.EventTaskCancelled {
		wantFrames++
	}
	if len(sender.frames) != wantFrames {
		t.Fatalf("unexpected cancel frames: %+v", sender.frames)
	}
}

func TestLateEventsBindingsAndOfflineCancel(t *testing.T) {
	ctx := context.Background()
	svc, _, sess, _ := taskFixture(t)
	a := dispatch(t, svc, sess)
	svc.Hub().DisconnectDesktop(sess.MachineID)
	res, err := svc.CancelTask(ctx, sess.UserID, sess.ID, a)
	if err != nil || res.CancelSent || res.Event == nil || strings.Contains(string(res.Event.Data), "已停止") {
		t.Fatalf("offline cancel: %+v err=%v", res, err)
	}
	sender := &memDesktopSender{}
	connection, err := svc.RegisterDesktop(ctx, sess.MachineID, sender)
	if err != nil {
		t.Fatal(err)
	}
	defer connection.Unregister()
	b := dispatch(t, svc, sess)
	if err := connection.Sync(ctx, xi.TaskSyncPayload{Tasks: []xi.TaskRef{{SessionID: sess.ID, TaskID: a}}}); err != nil {
		t.Fatal(err)
	}
	again, err := svc.CancelTask(ctx, sess.UserID, sess.ID, a)
	if err != nil || again.CancelSent || again.Event == nil || again.Event.Seq != res.Event.Seq {
		t.Fatalf("repeated cancel: %+v err=%v", again, err)
	}
	if len(sender.frames) != 2 || sender.frames[1].Type != xi.FrameCancelTask || sender.frames[1].ID != a {
		t.Fatalf("expected precise offline cancel: %+v", sender.frames)
	}
	for _, id := range []string{b, a} {
		err := svc.HandleSessionBound(ctx, sess.MachineID, xi.SessionBoundPayload{SessionID: sess.ID, TaskID: id, EngineChatID: "chat-" + id})
		if err != nil {
			t.Fatal(err)
		}
	}
	for _, id := range []string{a, ""} {
		for _, kind := range []xi.EventKind{xi.EventTextDelta, xi.EventThinking, xi.EventToolStart, xi.EventToolEnd, xi.EventArtifact, xi.EventTaskDone, xi.EventTaskError, xi.EventTaskCancelled} {
			err := svc.HandleDesktopEvent(ctx, sess.MachineID, xi.TaskEventPayload{SessionID: sess.ID, TaskID: id, Kind: kind})
			if err != nil {
				t.Fatal(err)
			}
		}
	}
	current, err := svc.GetOwnedSession(ctx, sess.UserID, sess.ID)
	if err != nil || current.ActiveTaskID != b || current.Status != xi.SessionRunning || current.EngineChatID != "chat-"+b {
		t.Fatalf("new task overwritten: %+v err=%v", current, err)
	}
	events, err := svc.ListEventsAfter(ctx, sess.UserID, sess.ID, 0, 50)
	if err != nil || len(events) != 3 {
		t.Fatalf("late events leaked: %+v err=%v", events, err)
	}
	if err := svc.HandleDesktopEvent(ctx, sess.MachineID, xi.TaskEventPayload{
		SessionID: sess.ID, TaskID: b, Kind: xi.EventArtifact,
		Data: json.RawMessage(`{"filename":"报告.docx","delivery_error":"timeout","retry_id":"r1"}`),
	}); err != nil {
		t.Fatal(err)
	}
	if err := svc.HandleDesktopEvent(ctx, sess.MachineID, xi.TaskEventPayload{
		SessionID: sess.ID, TaskID: b, Kind: xi.EventTaskDone,
	}); err != nil {
		t.Fatal(err)
	}
	file, err := svc.SaveFile(ctx, sess.UserID, sess.ID, "报告.docx", "", strings.NewReader("report"))
	if err != nil {
		t.Fatal(err)
	}
	result, _ := json.Marshal(map[string]any{"file": file})
	sender.onSend = func(f xi.WSFrame) {
		var call xi.RPCCallPayload
		if json.Unmarshal(f.Payload, &call) != nil || call.Method != "retry_artifact" {
			t.Errorf("unexpected RPC %s", f.Payload)
		}
		svc.Hub().ResolveRPC(xi.RPCResultPayload{CallID: f.ID, OK: true, Result: result})
	}
	params, _ := json.Marshal(map[string]string{"retry_id": "r1", "task_id": b, "session_id": sess.ID})
	for i := 0; i < 2; i++ {
		if _, err := svc.CallMachineRPC(ctx, sess.UserID, sess.MachineID, "retry_artifact", params); err != nil {
			t.Fatal(err)
		}
	}
	events, err = svc.ListEventsAfter(ctx, sess.UserID, sess.ID, 0, 50)
	if err != nil || len(events) != 5 || events[4].Kind != xi.EventTaskDone || !strings.Contains(string(events[3].Data), file.ID) {
		t.Fatalf("retry not persisted or changed terminal: %+v err=%v", events, err)
	}
}

func TestTaskWriteFailuresRollBack(t *testing.T) {
	ctx := context.Background()
	svc, st, sess, sender := taskFixture(t)
	exec := func(q string) {
		t.Helper()
		if _, err := st.DB.Exec(q); err != nil {
			t.Fatal(err)
		}
	}
	exec(`CREATE TRIGGER no_msg BEFORE INSERT ON xi_events BEGIN SELECT RAISE(ABORT, 'failed message'); END`)
	_, err := svc.DispatchTask(ctx, sess.UserID, sess.ID, xi.DispatchTaskInput{Prompt: "do not save"})
	if err == nil || !strings.Contains(err.Error(), "failed message") || len(sender.frames) != 0 {
		t.Fatalf("dispatch should fail: %v", err)
	}
	after, err := svc.GetOwnedSession(ctx, sess.UserID, sess.ID)
	if err != nil || after.Status != xi.SessionIdle || after.Title != sess.Title {
		t.Fatalf("dispatch not rolled back: %+v err=%v", after, err)
	}
	exec("DROP TRIGGER no_msg")
	task := dispatch(t, svc, sess)
	exec(`CREATE TRIGGER no_unlock BEFORE UPDATE OF status ON xi_sessions BEGIN SELECT RAISE(ABORT, 'failed unlock'); END`)
	if _, err := svc.CancelTask(ctx, sess.UserID, sess.ID, task); err == nil || !strings.Contains(err.Error(), "failed unlock") {
		t.Fatalf("cancel should fail: %v", err)
	}
	events, err := svc.ListEventsAfter(ctx, sess.UserID, sess.ID, 0, 50)
	if err != nil || len(events) != 1 || len(sender.frames) != 1 {
		t.Fatalf("cancel not rolled back: %+v err=%v", events, err)
	}
	exec("DROP TRIGGER no_unlock")
	conn, err := svc.RegisterDesktop(ctx, sess.MachineID, &memDesktopSender{})
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Unregister()
	// 旧桌面未发 sync 时不得自动判错，显式空快照才结单。
	after, err = svc.GetOwnedSession(ctx, sess.UserID, sess.ID)
	if err != nil || after.ActiveTaskID != task {
		t.Fatalf("premature interruption: %+v err=%v", after, err)
	}
	if err := conn.Sync(ctx, xi.TaskSyncPayload{Tasks: []xi.TaskRef{}}); err != nil {
		t.Fatal(err)
	}
	res, err := svc.CancelTask(ctx, sess.UserID, sess.ID, task)
	if err != nil || res.CancelSent || res.Event == nil || res.Event.Kind != xi.EventTaskError {
		t.Fatalf("missing interruption: %+v err=%v", res, err)
	}
}
