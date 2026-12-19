package xi

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/google/uuid"
)

const (
	pairCodeTTL      = 5 * time.Minute
	maxFileSizeBytes = 20 << 20 // 20 MB
)

// Service 是「嘻」领域的业务门面（Facade Pattern）。
// 统一编排 Repository 与 Hub，实施权限校验、状态机控制与安全清洗。
type Service struct {
	repo    Repository
	hub     *Hub
	fileDir string
}

// NewService 构造 Service 实例。fileDir 为中转附件落盘目录。
func NewService(repo Repository, hub *Hub, fileDir string) *Service {
	if fileDir == "" {
		fileDir = filepath.Join(os.TempDir(), "finme-xi-files")
	}
	return &Service{
		repo:    repo,
		hub:     hub,
		fileDir: fileDir,
	}
}

// Hub 返回内部实时通信枢纽（供 WebSocket / SSE handler 挂载）。
func (s *Service) Hub() *Hub {
	return s.hub
}

// ── 配对流程 ──────────────────────────────────────────────────────────

// RequestPair 桌面端发起配对，返回 6 位配对码与轮询秘钥。
func (s *Service) RequestPair(ctx context.Context, machineName, osName, arch string) (*PairRequestResult, error) {
	name := strings.TrimSpace(machineName)
	if name == "" {
		name = "我的电脑"
	}
	osName = strings.TrimSpace(osName)
	if osName == "" {
		osName = "unknown"
	}
	arch = strings.TrimSpace(arch)
	if arch == "" {
		arch = "unknown"
	}

	now := nowMillis()
	_ = s.repo.DeleteExpiredPairCodes(ctx, now)

	code := randomPairCode(6)
	secret := randomHex(24)
	expiresAt := now + pairCodeTTL.Milliseconds()
	if err := s.repo.CreatePairCode(ctx, code, secret, name, osName, arch, expiresAt, now); err != nil {
		return nil, err
	}
	return &PairRequestResult{
		Code:       code,
		PollSecret: secret,
		QRPayload:  "xiai://pair?code=" + code,
		ExpiresAt:  expiresAt,
	}, nil
}

// PollPair 桌面端轮询配对结果。
func (s *Service) PollPair(ctx context.Context, code, pollSecret string) (*PairPollResult, error) {
	code = normalizePairCode(code)
	if code == "" || strings.TrimSpace(pollSecret) == "" {
		return nil, ErrInvalidInput
	}
	return s.repo.PollPairCode(ctx, code, pollSecret, nowMillis())
}

// ClaimPair 手机端登录用户认领配对码，绑定新电脑。
func (s *Service) ClaimPair(ctx context.Context, userID int64, code, customName string) (*Machine, error) {
	code = normalizePairCode(code)
	if len(code) != 6 {
		return nil, ErrInvalidInput
	}
	rawToken := "xim_" + randomHex(32)
	tokenHash := hashToken(rawToken)
	m := &Machine{
		ID:         "m_" + uuid.NewString(),
		UserID:     userID,
		Name:       strings.TrimSpace(customName),
		Workspaces: []string{},
		Models:     []string{},
	}
	if err := s.repo.ClaimPairCode(ctx, code, userID, m, tokenHash, rawToken, nowMillis()); err != nil {
		return nil, err
	}
	m.Online = s.hub.IsOnline(m.ID)
	return m, nil
}

// ── 电脑鉴权与管理 ────────────────────────────────────────────────────

// AuthenticateMachine 根据明文 machine_token 校验电脑身份。
func (s *Service) AuthenticateMachine(ctx context.Context, rawToken string) (*Machine, error) {
	rawToken = strings.TrimSpace(rawToken)
	if rawToken == "" {
		return nil, ErrForbidden
	}
	return s.repo.GetMachineByTokenHash(ctx, hashToken(rawToken))
}

// HandleDesktopHello 处理桌面端上报的能力与工作区信息。
func (s *Service) HandleDesktopHello(ctx context.Context, machineID string, hello HelloPayload) error {
	return s.repo.UpdateMachineHello(ctx, machineID, hello, nowMillis())
}

// HandleDesktopPing 刷新电脑心跳时间。
func (s *Service) HandleDesktopPing(ctx context.Context, machineID string) error {
	return s.repo.TouchMachineSeen(ctx, machineID, nowMillis())
}

// ListMachines 列出用户绑定的所有电脑，并附带实时在线状态。
func (s *Service) ListMachines(ctx context.Context, userID int64) ([]Machine, error) {
	list, err := s.repo.ListMachinesByUser(ctx, userID)
	if err != nil {
		return nil, err
	}
	for i := range list {
		list[i].Online = s.hub.IsOnline(list[i].ID)
	}
	return list, nil
}

// DeleteMachine 解绑电脑并立即断开其 WebSocket 连接。
func (s *Service) DeleteMachine(ctx context.Context, userID int64, machineID string) error {
	if err := s.repo.DeleteMachine(ctx, userID, machineID); err != nil {
		return err
	}
	s.hub.DisconnectDesktop(machineID)
	return nil
}

// CallMachineRPC 手机端向指定电脑发起轻量同步指令（如浏览目录 / 远程截屏 / 刷新模型）。
func (s *Service) CallMachineRPC(ctx context.Context, userID int64, machineID, method string, params json.RawMessage) (*RPCResultPayload, error) {
	m, err := s.repo.GetMachine(ctx, machineID)
	if err != nil {
		return nil, err
	}
	if m.UserID != userID {
		return nil, ErrForbidden
	}
	if !s.hub.IsOnline(machineID) {
		return nil, ErrMachineOffline
	}
	allowed := method == "list_dir" || method == "screenshot" || method == "list_models" || method == "system_info"
	if !allowed {
		return nil, ErrInvalidInput
	}
	call := RPCCallPayload{
		CallID: "rpc_" + uuid.NewString(),
		Method: method,
		Params: params,
	}
	return s.hub.CallRPC(ctx, machineID, call, 20*time.Second)
}

// ── 会话管理 ──────────────────────────────────────────────────────────

// CreateSessionInput 新建会话参数。
type CreateSessionInput struct {
	MachineID     string   `json:"machine_id"`
	Title         string   `json:"title"`
	WorkspacePath string   `json:"workspace_path"`
	Engine        string   `json:"engine"`
	Model         string   `json:"model"`
	Mode          ExecMode `json:"mode"`
}

// CreateSession 在指定电脑上创建新的「嘻」会话。
func (s *Service) CreateSession(ctx context.Context, userID int64, in CreateSessionInput) (*Session, error) {
	m, err := s.repo.GetMachine(ctx, strings.TrimSpace(in.MachineID))
	if err != nil {
		return nil, err
	}
	if m.UserID != userID {
		return nil, ErrForbidden
	}
	workspace := strings.TrimSpace(in.WorkspacePath)
	if workspace == "" {
		workspace = m.DefaultCwd
	}
	engine := strings.TrimSpace(in.Engine)
	if engine == "" {
		engine = "cursor"
	}
	model := strings.TrimSpace(in.Model)
	if model == "" {
		model = "auto"
	}
	mode := in.Mode
	if mode == "" {
		mode = ModeAgent
	}
	if !mode.Valid() {
		return nil, ErrInvalidInput
	}
	title := strings.TrimSpace(in.Title)
	if title == "" {
		title = "新任务"
	}
	now := nowMillis()
	sess := &Session{
		ID:            "xs_" + uuid.NewString(),
		UserID:        userID,
		MachineID:     m.ID,
		MachineName:   m.Name,
		MachineOnline: s.hub.IsOnline(m.ID),
		Title:         title,
		WorkspacePath: workspace,
		Engine:        engine,
		Model:         model,
		Mode:          mode,
		Status:        SessionIdle,
		UpdatedAt:     now,
		CreatedAt:     now,
	}
	if err := s.repo.CreateSession(ctx, sess); err != nil {
		return nil, err
	}
	return sess, nil
}

// ListSessions 列出用户的历史会话。
func (s *Service) ListSessions(ctx context.Context, userID int64, limit int) ([]Session, error) {
	list, err := s.repo.ListSessionsByUser(ctx, userID, limit)
	if err != nil {
		return nil, err
	}
	for i := range list {
		list[i].MachineOnline = s.hub.IsOnline(list[i].MachineID)
	}
	return list, nil
}

// GetOwnedSession 获取会话并校验归属权。
func (s *Service) GetOwnedSession(ctx context.Context, userID int64, sessionID string) (*Session, error) {
	sess, err := s.repo.GetSession(ctx, sessionID)
	if err != nil {
		return nil, err
	}
	if sess.UserID != userID {
		return nil, ErrForbidden
	}
	sess.MachineOnline = s.hub.IsOnline(sess.MachineID)
	return sess, nil
}

// UpdateSessionInput 更新会话配置（工作区 / 模型 / 模式 / 标题）。
type UpdateSessionInput struct {
	Title         *string   `json:"title,omitempty"`
	WorkspacePath *string   `json:"workspace_path,omitempty"`
	Model         *string   `json:"model,omitempty"`
	Mode          *ExecMode `json:"mode,omitempty"`
}

// UpdateSession 修改会话的工作目录、模型、模式或标题。
func (s *Service) UpdateSession(ctx context.Context, userID int64, sessionID string, in UpdateSessionInput) (*Session, error) {
	sess, err := s.GetOwnedSession(ctx, userID, sessionID)
	if err != nil {
		return nil, err
	}
	title := sess.Title
	if in.Title != nil && strings.TrimSpace(*in.Title) != "" {
		title = strings.TrimSpace(*in.Title)
	}
	ws := sess.WorkspacePath
	if in.WorkspacePath != nil && strings.TrimSpace(*in.WorkspacePath) != "" {
		ws = strings.TrimSpace(*in.WorkspacePath)
	}
	model := sess.Model
	if in.Model != nil && strings.TrimSpace(*in.Model) != "" {
		model = strings.TrimSpace(*in.Model)
	}
	mode := sess.Mode
	if in.Mode != nil {
		if !in.Mode.Valid() {
			return nil, ErrInvalidInput
		}
		mode = *in.Mode
	}
	now := nowMillis()
	if err := s.repo.UpdateSessionConfig(ctx, sessionID, title, ws, model, mode, now); err != nil {
		return nil, err
	}
	sess.Title = title
	sess.WorkspacePath = ws
	sess.Model = model
	sess.Mode = mode
	sess.UpdatedAt = now
	return sess, nil
}

// DeleteSession 删除会话。
func (s *Service) DeleteSession(ctx context.Context, userID int64, sessionID string) error {
	return s.repo.DeleteSession(ctx, userID, sessionID)
}

// ── 任务派发、取消与事件流 ─────────────────────────────────────────────

// DispatchTaskInput 手机端下发一条指令的参数。
type DispatchTaskInput struct {
	Prompt  string   `json:"prompt"`
	Mode    ExecMode `json:"mode,omitempty"`
	Model   string   `json:"model,omitempty"`
	FileIDs []string `json:"file_ids,omitempty"`
}

// DispatchTaskResult 下发成功后的回执。
type DispatchTaskResult struct {
	TaskID string `json:"task_id"`
	Seq    int64  `json:"seq"`
}

// DispatchTask 将手机消息持久化为 user_msg 事件并实时推送给在线电脑执行。
func (s *Service) DispatchTask(ctx context.Context, userID int64, sessionID string, in DispatchTaskInput) (*DispatchTaskResult, error) {
	prompt := strings.TrimSpace(in.Prompt)
	if prompt == "" && len(in.FileIDs) == 0 {
		return nil, ErrInvalidInput
	}
	sess, err := s.GetOwnedSession(ctx, userID, sessionID)
	if err != nil {
		return nil, err
	}
	if sess.Status == SessionRunning && sess.ActiveTaskID != "" {
		return nil, ErrSessionBusy
	}

	m, err := s.repo.GetMachine(ctx, sess.MachineID)
	if err != nil {
		return nil, err
	}
	if !s.hub.IsOnline(m.ID) {
		return nil, ErrMachineOffline
	}
	if m.Paused {
		return nil, ErrMachinePaused
	}

	mode := sess.Mode
	if in.Mode != "" {
		if !in.Mode.Valid() {
			return nil, ErrInvalidInput
		}
		mode = in.Mode
	}
	model := sess.Model
	if strings.TrimSpace(in.Model) != "" {
		model = strings.TrimSpace(in.Model)
	}

	attachments := make([]AttachmentMeta, 0, len(in.FileIDs))
	for _, fid := range in.FileIDs {
		f, err := s.repo.GetFile(ctx, fid)
		if err != nil {
			return nil, ErrInvalidInput
		}
		if f.UserID != userID {
			return nil, ErrForbidden
		}
		attachments = append(attachments, AttachmentMeta{
			FileID:   f.ID,
			Filename: f.Filename,
			MimeType: f.MimeType,
			Size:     f.SizeBytes,
		})
	}

	taskID := "xt_" + uuid.NewString()
	now := nowMillis()

	// 如果是默认标题「新任务」，自动用首条消息的前 24 字命名会话。
	if sess.Title == "新任务" && prompt != "" {
		newTitle := truncateRunes(prompt, 24)
		_ = s.repo.UpdateSessionConfig(ctx, sess.ID, newTitle, sess.WorkspacePath, model, mode, now)
	} else if mode != sess.Mode || model != sess.Model {
		_ = s.repo.UpdateSessionConfig(ctx, sess.ID, sess.Title, sess.WorkspacePath, model, mode, now)
	}

	userPayload, _ := json.Marshal(map[string]any{
		"text":        prompt,
		"mode":        mode,
		"model":       model,
		"attachments": attachments,
	})
	ev, err := s.repo.AppendEvent(ctx, sess.ID, taskID, EventUserMsg, userPayload, now)
	if err != nil {
		return nil, err
	}
	if err := s.repo.SetSessionStatus(ctx, sess.ID, SessionRunning, taskID, now); err != nil {
		return nil, err
	}
	s.hub.PublishEvent(*ev)

	runPayload := RunTaskPayload{
		SessionID:     sess.ID,
		TaskID:        taskID,
		Engine:        sess.Engine,
		EngineChatID:  sess.EngineChatID,
		WorkspacePath: sess.WorkspacePath,
		Mode:          mode,
		Model:         model,
		Prompt:        prompt,
		Attachments:   attachments,
	}
	if err := s.hub.SendToDesktop(ctx, m.ID, FrameRunTask, taskID, runPayload); err != nil {
		// 下发失败立即回滚会话状态并写一条 task_error 事件，防止前端永远卡在 running。
		errData, _ := json.Marshal(map[string]any{"message": "无法送达电脑：" + err.Error()})
		errEv, _ := s.repo.AppendEvent(ctx, sess.ID, taskID, EventTaskError, errData, nowMillis())
		_ = s.repo.SetSessionStatus(ctx, sess.ID, SessionError, "", nowMillis())
		if errEv != nil {
			s.hub.PublishEvent(*errEv)
		}
		return nil, err
	}

	return &DispatchTaskResult{
		TaskID: taskID,
		Seq:    ev.Seq,
	}, nil
}

// CancelTask 手机端主动终止当前会话正在执行的任务。
// 无论桌面端是否在线或是否刚好重启丢失内存态，云端都会立即写入 task_cancelled 并释放会话锁，
// 同时若桌面端在线则下发 cancel_task 通知电脑立即终止子进程树，彻底杜绝“无法停止/永久转圈”。
func (s *Service) CancelTask(ctx context.Context, userID int64, sessionID, taskID string) error {
	sess, err := s.GetOwnedSession(ctx, userID, sessionID)
	if err != nil {
		return err
	}
	if taskID == "" {
		taskID = sess.ActiveTaskID
	}
	if taskID == "" {
		// 兜底：若会话仍停在 running 状态但 active_task_id 为空，直接复位为空闲。
		if sess.Status == SessionRunning {
			_ = s.repo.SetSessionStatus(ctx, sess.ID, SessionIdle, "", nowMillis())
		}
		return nil
	}
	if s.hub.IsOnline(sess.MachineID) {
		_ = s.hub.SendToDesktop(ctx, sess.MachineID, FrameCancelTask, taskID, CancelTaskPayload{
			SessionID: sess.ID,
			TaskID:    taskID,
		})
	}
	if sess.Status == SessionRunning && (sess.ActiveTaskID == "" || sess.ActiveTaskID == taskID) {
		reason := "已由用户手动停止"
		if !s.hub.IsOnline(sess.MachineID) {
			reason = "电脑已离线，已强制停止任务"
		}
		cancelData, _ := json.Marshal(map[string]any{"reason": reason})
		now := nowMillis()
		if ev, err := s.repo.AppendEvent(ctx, sess.ID, taskID, EventTaskCancelled, cancelData, now); err == nil {
			s.hub.PublishEvent(*ev)
		}
		_ = s.repo.SetSessionStatus(ctx, sess.ID, SessionIdle, "", now)
	}
	return nil
}

// HandleSessionBound 记录桌面端创建的 Cursor chat_id。
func (s *Service) HandleSessionBound(ctx context.Context, machineID string, p SessionBoundPayload) error {
	sess, err := s.repo.GetSession(ctx, p.SessionID)
	if err != nil {
		return err
	}
	if sess.MachineID != machineID {
		return ErrForbidden
	}
	return s.repo.UpdateSessionEngineChat(ctx, p.SessionID, strings.TrimSpace(p.EngineChatID), nowMillis())
}

// HandleDesktopEvent 接收桌面端上报的事件：先持久化落库，再实时广播给手机订阅者。
func (s *Service) HandleDesktopEvent(ctx context.Context, machineID string, p TaskEventPayload) error {
	sess, err := s.repo.GetSession(ctx, p.SessionID)
	if err != nil {
		return err
	}
	if sess.MachineID != machineID {
		return ErrForbidden
	}
	// 若该任务已被云端提前取消/结单，忽略桌面端迟到的终态回执或残余输出，避免重复写入。
	if sess.Status != SessionRunning || (sess.ActiveTaskID != "" && p.TaskID != "" && sess.ActiveTaskID != p.TaskID) {
		if p.Kind == EventTaskCancelled || p.Kind == EventTextDelta || p.Kind == EventThinking {
			return nil
		}
	}
	now := nowMillis()
	ev, err := s.repo.AppendEvent(ctx, p.SessionID, p.TaskID, p.Kind, p.Data, now)
	if err != nil {
		return err
	}
	if p.Kind.IsTerminal() {
		nextStatus := SessionIdle
		if p.Kind == EventTaskError {
			nextStatus = SessionError
		}
		_ = s.repo.SetSessionStatus(ctx, p.SessionID, nextStatus, "", now)
	}
	s.hub.PublishEvent(*ev)
	return nil
}

// ListEventsAfter 查询增量历史事件（支持断线续传）。
func (s *Service) ListEventsAfter(ctx context.Context, userID int64, sessionID string, afterSeq int64, limit int) ([]Event, error) {
	if _, err := s.GetOwnedSession(ctx, userID, sessionID); err != nil {
		return nil, err
	}
	return s.repo.ListEventsAfter(ctx, sessionID, afterSeq, limit)
}

// ── 中转文件上传与下载 ─────────────────────────────────────────────────

// SaveFile 保存手机端或桌面端上传的中转文件。
func (s *Service) SaveFile(ctx context.Context, userID int64, sessionID, filename, mimeType string, r io.Reader) (*FileRecord, error) {
	if err := os.MkdirAll(s.fileDir, 0o750); err != nil {
		return nil, err
	}
	cleanName := sanitizeFilename(filename)
	id := "xf_" + uuid.NewString()
	diskPath := filepath.Join(s.fileDir, id+"_"+cleanName)

	dst, err := os.OpenFile(diskPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o640)
	if err != nil {
		return nil, err
	}
	n, copyErr := io.Copy(dst, io.LimitReader(r, maxFileSizeBytes+1))
	closeErr := dst.Close()
	if copyErr != nil || closeErr != nil || n > maxFileSizeBytes {
		_ = os.Remove(diskPath)
		if n > maxFileSizeBytes {
			return nil, ErrInvalidInput
		}
		if copyErr != nil {
			return nil, copyErr
		}
		return nil, closeErr
	}
	if mimeType == "" {
		mimeType = "application/octet-stream"
	}
	rec := &FileRecord{
		ID:        id,
		UserID:    userID,
		SessionID: sessionID,
		Filename:  cleanName,
		MimeType:  mimeType,
		SizeBytes: n,
		DiskPath:  diskPath,
		CreatedAt: nowMillis(),
	}
	if err := s.repo.CreateFile(ctx, rec); err != nil {
		_ = os.Remove(diskPath)
		return nil, err
	}
	return rec, nil
}

// GetFileForUser 校验用户权限后返回文件元信息。
func (s *Service) GetFileForUser(ctx context.Context, userID int64, fileID string) (*FileRecord, error) {
	rec, err := s.repo.GetFile(ctx, fileID)
	if err != nil {
		return nil, err
	}
	if rec.UserID != userID {
		return nil, ErrForbidden
	}
	return rec, nil
}

// ── 工具函数 ──────────────────────────────────────────────────────────

func hashToken(raw string) string {
	sum := sha256.Sum256([]byte(raw))
	return hex.EncodeToString(sum[:])
}

func randomHex(nBytes int) string {
	b := make([]byte, nBytes)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

const pairAlphabet = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"

func randomPairCode(length int) string {
	b := make([]byte, length)
	_, _ = rand.Read(b)
	out := make([]byte, length)
	for i := 0; i < length; i++ {
		out[i] = pairAlphabet[int(b[i])%len(pairAlphabet)]
	}
	return string(out)
}

func normalizePairCode(raw string) string {
	s := strings.ToUpper(strings.TrimSpace(raw))
	s = strings.ReplaceAll(s, "-", "")
	s = strings.ReplaceAll(s, " ", "")
	return s
}

func sanitizeFilename(name string) string {
	base := filepath.Base(strings.TrimSpace(name))
	if base == "" || base == "." || base == ".." || base == string(filepath.Separator) {
		return "file.bin"
	}
	var b strings.Builder
	for _, r := range base {
		// 保留中文等 Unicode 可读字符以及常见安全符号，剔除路径分隔符与 Windows 非法文件名字符。
		switch r {
		case '/', '\\', ':', '*', '?', '"', '<', '>', '|':
			b.WriteByte('_')
		default:
			if r < 0x20 || r == 0x7f {
				b.WriteByte('_')
			} else {
				b.WriteRune(r)
			}
		}
	}
	out := strings.TrimSpace(b.String())
	if out == "" || out == "." || out == ".." {
		return "file.bin"
	}
	runes := []rune(out)
	if len(runes) > 96 {
		out = string(runes[len(runes)-96:])
	}
	return out
}

func truncateRunes(s string, max int) string {
	s = strings.ReplaceAll(s, "\r\n", " ")
	s = strings.ReplaceAll(s, "\n", " ")
	runes := []rune(strings.TrimSpace(s))
	if len(runes) <= max {
		return string(runes)
	}
	return fmt.Sprintf("%s…", string(runes[:max]))
}
