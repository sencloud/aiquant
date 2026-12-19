package xi_test

import (
	"bytes"
	"context"
	"encoding/json"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/sencloud/finme-backend/internal/platform"
	"github.com/sencloud/finme-backend/internal/store"
	"github.com/sencloud/finme-backend/internal/xi"
)

// memDesktopSender 是测试专用的内存 DesktopSender 替身（Test Double）。
type memDesktopSender struct {
	mu     sync.Mutex
	frames []xi.WSFrame
	closed bool
	onSend func(xi.WSFrame)
}

func (m *memDesktopSender) SendFrame(_ context.Context, frame xi.WSFrame) error {
	m.mu.Lock()
	m.frames = append(m.frames, frame)
	cb := m.onSend
	m.mu.Unlock()
	if cb != nil {
		cb(frame)
	}
	return nil
}

func (m *memDesktopSender) Close() error {
	m.mu.Lock()
	m.closed = true
	m.mu.Unlock()
	return nil
}

func newTestService(t *testing.T) (*xi.Service, *store.Store, int64) {
	t.Helper()
	dbPath := filepath.Join(t.TempDir(), "test.db")
	st, err := store.Open(platform.DBConfig{Path: dbPath, BusyTimeoutMs: 5000, MaxOpenConns: 8, MaxIdleConns: 4})
	if err != nil {
		t.Fatalf("open test store: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })

	now := time.Now().UnixMilli()
	res, err := st.DB.Exec(`
		INSERT INTO users (uuid, nickname, created_at, updated_at)
		VALUES ('u-test-1', '测试用户', ?, ?)
	`, now, now)
	if err != nil {
		t.Fatalf("seed user: %v", err)
	}
	uid, _ := res.LastInsertId()

	repo := xi.NewSQLiteRepo(st)
	hub := xi.NewHub()
	svc := xi.NewService(repo, hub, filepath.Join(t.TempDir(), "files"))
	return svc, st, uid
}

func TestEndToEndPairDispatchStreamAndRPC(t *testing.T) {
	ctx := context.Background()
	svc, _, uid := newTestService(t)

	// 1. 桌面端申请配对码
	pairReq, err := svc.RequestPair(ctx, "Plan9-Win", "windows", "x86_64")
	if err != nil {
		t.Fatalf("RequestPair: %v", err)
	}
	if len(pairReq.Code) != 6 {
		t.Fatalf("expected 6-char code, got %q", pairReq.Code)
	}

	// 未认领前轮询返回 pending
	poll1, err := svc.PollPair(ctx, pairReq.Code, pairReq.PollSecret)
	if err != nil || poll1.Status != "pending" {
		t.Fatalf("expected pending, got %+v err=%v", poll1, err)
	}

	// 2. 手机端认领配对码
	machine, err := svc.ClaimPair(ctx, uid, pairReq.Code, "")
	if err != nil {
		t.Fatalf("ClaimPair: %v", err)
	}

	// 桌面端轮询拿到一次性 machine_token
	poll2, err := svc.PollPair(ctx, pairReq.Code, pairReq.PollSecret)
	if err != nil || poll2.Status != "claimed" || poll2.MachineToken == "" {
		t.Fatalf("expected claimed with token, got %+v err=%v", poll2, err)
	}

	// 验证 token 鉴权
	authMachine, err := svc.AuthenticateMachine(ctx, poll2.MachineToken)
	if err != nil || authMachine.ID != machine.ID {
		t.Fatalf("AuthenticateMachine failed: %+v err=%v", authMachine, err)
	}

	// 3. 桌面端上线 + Hello
	sender := &memDesktopSender{}
	connID := svc.Hub().RegisterDesktop(machine.ID, sender)
	defer svc.Hub().UnregisterDesktop(machine.ID, connID)

	if err := svc.HandleDesktopHello(ctx, machine.ID, xi.HelloPayload{
		Name:       "Plan9-Win",
		OS:         "windows",
		Arch:       "x86_64",
		DefaultCwd: `D:\GitHub\aiquant`,
		Workspaces: []string{`D:\GitHub\aiquant`},
		Models:     []string{"auto", "composer-2.5"},
	}); err != nil {
		t.Fatalf("HandleDesktopHello: %v", err)
	}

	// 4. 创建会话并订阅实时事件流
	sess, err := svc.CreateSession(ctx, uid, xi.CreateSessionInput{
		MachineID: machine.ID,
		Mode:      xi.ModeAgent,
	})
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	if sess.WorkspacePath != `D:\GitHub\aiquant` {
		t.Fatalf("expected default workspace, got %q", sess.WorkspacePath)
	}

	subCh, unsub := svc.Hub().Subscribe(sess.ID)
	defer unsub()

	// 5. 手机下发任务
	dispatch, err := svc.DispatchTask(ctx, uid, sess.ID, xi.DispatchTaskInput{
		Prompt: "帮我检查项目编译状态",
	})
	if err != nil {
		t.Fatalf("DispatchTask: %v", err)
	}

	// 手机端订阅应收到 user_msg
	select {
	case ev := <-subCh:
		if ev.Kind != xi.EventUserMsg || ev.TaskID != dispatch.TaskID {
			t.Fatalf("unexpected event: %+v", ev)
		}
	case <-time.After(time.Second):
		t.Fatal("timeout waiting for user_msg")
	}

	// 桌面端应收到 run_task 帧
	sender.mu.Lock()
	if len(sender.frames) != 1 || sender.frames[0].Type != xi.FrameRunTask {
		sender.mu.Unlock()
		t.Fatalf("expected 1 run_task frame, got %+v", sender.frames)
	}
	sender.mu.Unlock()

	// 会话运行中不能并发下发第二条任务
	if _, err := svc.DispatchTask(ctx, uid, sess.ID, xi.DispatchTaskInput{Prompt: "并发任务"}); err != xi.ErrSessionBusy {
		t.Fatalf("expected ErrSessionBusy, got %v", err)
	}

	// 6. 桌面端上报流式事件 + 完成
	if err := svc.HandleDesktopEvent(ctx, machine.ID, xi.TaskEventPayload{
		SessionID: sess.ID,
		TaskID:    dispatch.TaskID,
		Kind:      xi.EventTextDelta,
		Data:      json.RawMessage(`{"text":"正在检查..."}`),
	}); err != nil {
		t.Fatalf("HandleDesktopEvent delta: %v", err)
	}
	if err := svc.HandleDesktopEvent(ctx, machine.ID, xi.TaskEventPayload{
		SessionID: sess.ID,
		TaskID:    dispatch.TaskID,
		Kind:      xi.EventTaskDone,
		Data:      json.RawMessage(`{"summary":"ok"}`),
	}); err != nil {
		t.Fatalf("HandleDesktopEvent done: %v", err)
	}

	// 增量历史拉取应包含 3 条事件（user_msg + text_delta + task_done）
	events, err := svc.ListEventsAfter(ctx, uid, sess.ID, 0, 50)
	if err != nil || len(events) != 3 {
		t.Fatalf("expected 3 persisted events, got %d err=%v", len(events), err)
	}

	// 7. 同步 RPC（list_dir）
	sender.mu.Lock()
	sender.onSend = func(f xi.WSFrame) {
		if f.Type == xi.FrameRPCCall {
			var call xi.RPCCallPayload
			_ = json.Unmarshal(f.Payload, &call)
			svc.Hub().ResolveRPC(xi.RPCResultPayload{
				CallID: call.CallID,
				OK:     true,
				Result: json.RawMessage(`{"entries":["lib","backend","desktop"]}`),
			})
		}
	}
	sender.mu.Unlock()

	rpcRes, err := svc.CallMachineRPC(ctx, uid, machine.ID, "list_dir", json.RawMessage(`{"path":"D:\\GitHub\\aiquant"}`))
	if err != nil || !rpcRes.OK {
		t.Fatalf("CallMachineRPC failed: %+v err=%v", rpcRes, err)
	}

	// 8. 文件中转保存与权限读取
	rec, err := svc.SaveFile(ctx, uid, sess.ID, "../secret/report.png", "image/png", bytes.NewReader([]byte("png-data")))
	if err != nil {
		t.Fatalf("SaveFile: %v", err)
	}
	if rec.Filename != "report.png" {
		t.Fatalf("expected sanitized filename report.png, got %q", rec.Filename)
	}
	if _, err := svc.GetFileForUser(ctx, uid+999, rec.ID); err != xi.ErrForbidden {
		t.Fatalf("expected ErrForbidden for other user, got %v", err)
	}

	// 9. 解绑设备应立即关闭桌面连接
	if err := svc.DeleteMachine(ctx, uid, machine.ID); err != nil {
		t.Fatalf("DeleteMachine: %v", err)
	}
	sender.mu.Lock()
	closed := sender.closed
	sender.mu.Unlock()
	if !closed {
		t.Fatal("expected desktop connection to be closed on DeleteMachine")
	}
}

func TestCancelTaskReleasesSessionImmediatelyAndPreservesChineseFilename(t *testing.T) {
	ctx := context.Background()
	svc, _, uid := newTestService(t)

	pairReq, err := svc.RequestPair(ctx, "Win-PC", "windows", "x86_64")
	if err != nil {
		t.Fatalf("RequestPair: %v", err)
	}
	machine, err := svc.ClaimPair(ctx, uid, pairReq.Code, "")
	if err != nil {
		t.Fatalf("ClaimPair: %v", err)
	}
	sender := &memDesktopSender{}
	svc.Hub().RegisterDesktop(machine.ID, sender)

	sess, err := svc.CreateSession(ctx, uid, xi.CreateSessionInput{
		MachineID:     machine.ID,
		WorkspacePath: `D:\work`,
		Mode:          xi.ModeAgent,
	})
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}

	disp, err := svc.DispatchTask(ctx, uid, sess.ID, xi.DispatchTaskInput{Prompt: "生成分析报告"})
	if err != nil {
		t.Fatalf("DispatchTask: %v", err)
	}

	// 即使桌面端不回发 task_cancelled，CancelTask 也必须立即释放会话锁并落库取消事件。
	cancelled, err := svc.CancelTask(ctx, uid, sess.ID, disp.TaskID)
	if err != nil || !cancelled.OK || !cancelled.CancelSent || cancelled.Event == nil || cancelled.Event.Kind != xi.EventTaskCancelled {
		t.Fatalf("CancelTask: %+v err=%v", cancelled, err)
	}
	after, err := svc.GetOwnedSession(ctx, uid, sess.ID)
	if err != nil {
		t.Fatalf("GetOwnedSession: %v", err)
	}
	if after.Status != xi.SessionIdle || after.ActiveTaskID != "" {
		t.Fatalf("expected idle session after cancel, got status=%s task=%s", after.Status, after.ActiveTaskID)
	}

	// 桌面端迟到的 task_cancelled 不应重复追加。
	_ = svc.HandleDesktopEvent(ctx, machine.ID, xi.TaskEventPayload{
		SessionID: sess.ID,
		TaskID:    disp.TaskID,
		Kind:      xi.EventTaskCancelled,
		Data:      json.RawMessage(`{"reason":"dup"}`),
	})
	evs, err := svc.ListEventsAfter(ctx, uid, sess.ID, 0, 50)
	if err != nil {
		t.Fatalf("ListEventsAfter: %v", err)
	}
	cancelCount := 0
	for _, e := range evs {
		if e.Kind == xi.EventTaskCancelled {
			cancelCount++
		}
	}
	if cancelCount != 1 {
		t.Fatalf("expected exactly 1 task_cancelled event, got %d", cancelCount)
	}

	// 中文文件名应保留可读字符，不变成一串下划线。
	rec, err := svc.SaveFile(ctx, uid, sess.ID, `D:\report\省公安厅架构差距分析.docx`, "application/vnd.openxmlformats-officedocument.wordprocessingml.document", bytes.NewReader([]byte("docx")))
	if err != nil {
		t.Fatalf("SaveFile: %v", err)
	}
	if rec.Filename != "省公安厅架构差距分析.docx" {
		t.Fatalf("expected preserved Chinese filename, got %q", rec.Filename)
	}
	if filepath.Base(rec.DiskPath) != rec.ID {
		t.Fatalf("unexpected disk filename: %s", rec.DiskPath)
	}
}
