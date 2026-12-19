// Package xi 实现「嘻」远程超级 Agent 的三端中继与会话持久化领域。
//
// 架构分层与设计模式：
//   - protocol.go : 跨端值对象（Value Objects）与协议帧定义（Go / Rust / Flutter 统一契约）
//   - repo.go     : Repository 模式（Repository 接口 + SQLiteRepo 实现），隔离持久化细节
//   - hub.go      : Mediator + Observer（Pub/Sub）模式，统一编排桌面 WS 长连接、手机 SSE 订阅与同步 RPC
//   - service.go  : Facade / Application Service 模式，封装鉴权归属、状态机与业务用例
package xi

import (
	"encoding/json"
	"errors"
)

// 执行模式：控制桌面端调用 Cursor CLI 时的权限与行为。
type ExecMode string

const (
	// ModeAgent 全权自动执行（对应 cursor-agent --force --approve-mcps）。
	ModeAgent ExecMode = "agent"
	// ModePlan 仅规划方案不改文件（对应 cursor-agent --mode plan）。
	ModePlan ExecMode = "plan"
	// ModeAsk 只读问答（对应 cursor-agent --mode ask）。
	ModeAsk ExecMode = "ask"
)

// Valid 判断执行模式是否受支持。
func (m ExecMode) Valid() bool {
	return m == ModeAgent || m == ModePlan || m == ModeAsk
}

// SessionStatus 会话运行状态。
type SessionStatus string

const (
	SessionIdle    SessionStatus = "idle"
	SessionRunning SessionStatus = "running"
	SessionError   SessionStatus = "error"
)

// EventKind 事件流类型，贯穿桌面端 → 云端落库 → 手机端 SSE 渲染。
type EventKind string

const (
	EventUserMsg       EventKind = "user_msg"
	EventThinking      EventKind = "thinking"
	EventTextDelta     EventKind = "text_delta"
	EventToolStart     EventKind = "tool_start"
	EventToolEnd       EventKind = "tool_end"
	EventArtifact      EventKind = "artifact"
	EventTaskDone      EventKind = "task_done"
	EventTaskError     EventKind = "task_error"
	EventTaskCancelled EventKind = "task_cancelled"
)

// IsTerminal 返回事件是否代表当前任务已结束。
func (k EventKind) IsTerminal() bool {
	return k == EventTaskDone || k == EventTaskError || k == EventTaskCancelled
}

// FrameType 是桌面端与云端 WebSocket 双向协议的帧类型。
type FrameType string

const (
	// Desktop -> Server
	FrameHello        FrameType = "hello"
	FramePing         FrameType = "ping"
	FrameSessionBound FrameType = "session_bound"
	FrameTaskEvent    FrameType = "task_event"
	FrameTaskSync     FrameType = "task_sync"
	FrameRPCResult    FrameType = "rpc_result"

	// Server -> Desktop
	FramePong       FrameType = "pong"
	FrameRunTask    FrameType = "run_task"
	FrameCancelTask FrameType = "cancel_task"
	FrameTaskAck    FrameType = "task_ack"
	FrameRPCCall    FrameType = "rpc_call"
)

// WSFrame 是 WebSocket 线路上的统一信封。
type WSFrame struct {
	Type    FrameType       `json:"type"`
	ID      string          `json:"id,omitempty"`
	Payload json.RawMessage `json:"payload,omitempty"`
}

// HelloPayload 桌面端上线后上报的本机能力快照。
type HelloPayload struct {
	Name         string   `json:"name"`
	OS           string   `json:"os"`
	Arch         string   `json:"arch"`
	DefaultCwd   string   `json:"default_cwd"`
	Workspaces   []string `json:"workspaces"`
	Models       []string `json:"models"`
	AgentVersion string   `json:"agent_version"`
	Paused       bool     `json:"paused"`
}

// SessionBoundPayload 桌面端首次创建 Cursor chat 后回报的映射。
type SessionBoundPayload struct {
	SessionID    string `json:"session_id"`
	TaskID       string `json:"task_id,omitempty"`
	EngineChatID string `json:"engine_chat_id"`
}

// TaskSyncPayload 在重放未确认事件之后发送，空数组表示没有存活的任务。
type TaskSyncPayload struct {
	Tasks []TaskRef `json:"tasks"`
}

// TaskEventPayload 桌面端实时上报的单个执行事件。
type TaskEventPayload struct {
	EventID   string          `json:"-"` // 仅取自 WSFrame.ID，旧客户端为空。
	SessionID string          `json:"session_id"`
	TaskID    string          `json:"task_id"`
	Kind      EventKind       `json:"kind"`
	Data      json.RawMessage `json:"data"` // artifact 可只含 delivery_error / retry_id，无 file_id。
}

// RunTaskPayload 云端下发给桌面端的任务指令。
type RunTaskPayload struct {
	SessionID     string           `json:"session_id"`
	TaskID        string           `json:"task_id"`
	Engine        string           `json:"engine"`
	EngineChatID  string           `json:"engine_chat_id"`
	WorkspacePath string           `json:"workspace_path"`
	Mode          ExecMode         `json:"mode"`
	Model         string           `json:"model"`
	Prompt        string           `json:"prompt"`
	Attachments   []AttachmentMeta `json:"attachments,omitempty"`
}

// AttachmentMeta 任务附件的元数据，桌面端据此从云端拉取文件。
type AttachmentMeta struct {
	FileID   string `json:"file_id"`
	Filename string `json:"filename"`
	MimeType string `json:"mime_type"`
	Size     int64  `json:"size_bytes"`
}

type TaskRef struct {
	SessionID string `json:"session_id"`
	TaskID    string `json:"task_id"`
}

// CancelTaskPayload 通知桌面端立即终止指定任务。
type CancelTaskPayload = TaskRef

// RPCCallPayload 云端发起的同步轻量指令（如浏览目录 / 远程截屏 / 刷新模型）。
type RPCCallPayload struct {
	CallID string          `json:"call_id"`
	Method string          `json:"method"`
	Params json.RawMessage `json:"params,omitempty"`
}

// RPCResultPayload 桌面端对同步 RPC 的响应。
type RPCResultPayload struct {
	CallID string          `json:"call_id"`
	OK     bool            `json:"ok"`
	Result json.RawMessage `json:"result,omitempty"`
	Error  string          `json:"error,omitempty"`
}

// Machine 表示一台已绑定到用户的电脑设备。
type Machine struct {
	ID           string   `json:"id"`
	UserID       int64    `json:"-"`
	Name         string   `json:"name"`
	OS           string   `json:"os"`
	Arch         string   `json:"arch"`
	DefaultCwd   string   `json:"default_cwd"`
	Workspaces   []string `json:"workspaces"`
	Models       []string `json:"models"`
	AgentVersion string   `json:"agent_version"`
	Paused       bool     `json:"paused"`
	Online       bool     `json:"online"`
	LastSeenAt   int64    `json:"last_seen_at"`
	CreatedAt    int64    `json:"created_at"`
}

// PairRequestResult 桌面端申请配对码的返回结果。
type PairRequestResult struct {
	Code       string `json:"code"`
	PollSecret string `json:"poll_secret"`
	QRPayload  string `json:"qr_payload"`
	ExpiresAt  int64  `json:"expires_at"`
}

// PairPollResult 桌面端轮询配对状态的结果。
type PairPollResult struct {
	Status       string `json:"status"` // pending | claimed | expired
	MachineID    string `json:"machine_id,omitempty"`
	MachineToken string `json:"machine_token,omitempty"`
}

// Session 表示「嘻」页签中的一个多轮任务会话。
type Session struct {
	ID            string        `json:"id"`
	UserID        int64         `json:"-"`
	MachineID     string        `json:"machine_id"`
	MachineName   string        `json:"machine_name,omitempty"`
	MachineOnline bool          `json:"machine_online"`
	Title         string        `json:"title"`
	WorkspacePath string        `json:"workspace_path"`
	Engine        string        `json:"engine"`
	Model         string        `json:"model"`
	Mode          ExecMode      `json:"mode"`
	EngineChatID  string        `json:"engine_chat_id,omitempty"`
	ActiveTaskID  string        `json:"active_task_id,omitempty"`
	Status        SessionStatus `json:"status"`
	UpdatedAt     int64         `json:"updated_at"`
	CreatedAt     int64         `json:"created_at"`
}

// Event 是已持久化的一条会话事件（带有全局递增 seq，用于 SSE 续传）。
type Event struct {
	Seq       int64           `json:"seq"`
	SessionID string          `json:"session_id"`
	TaskID    string          `json:"task_id"`
	Kind      EventKind       `json:"kind"`
	Data      json.RawMessage `json:"data"`
	CreatedAt int64           `json:"created_at"`
}

// FileRecord 是中转文件的数据库记录。
type FileRecord struct {
	ID        string `json:"id"`
	UserID    int64  `json:"-"`
	SessionID string `json:"session_id"`
	Filename  string `json:"filename"`
	MimeType  string `json:"mime_type"`
	SizeBytes int64  `json:"size_bytes"`
	DiskPath  string `json:"-"`
	CreatedAt int64  `json:"created_at"`
}

// 领域哨兵错误，供 HTTP 层映射为精确的状态码与错误码。
var (
	ErrNotFound        = errors.New("xi: resource not found")
	ErrForbidden       = errors.New("xi: forbidden")
	ErrInvalidInput    = errors.New("xi: invalid input")
	ErrPairExpired     = errors.New("xi: pair code expired")
	ErrPairAlreadyUsed = errors.New("xi: pair code already claimed")
	ErrMachineOffline  = errors.New("xi: machine offline")
	ErrMachinePaused   = errors.New("xi: machine paused")
	ErrSessionBusy     = errors.New("xi: session has running task")
	ErrRPCTimeout      = errors.New("xi: machine rpc timeout")
)
