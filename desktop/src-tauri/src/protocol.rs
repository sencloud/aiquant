//! 跨端协议值对象（与 Go `internal/xi/protocol.go` 1:1 严格对齐）。

use serde::{Deserialize, Serialize};
use serde_json::Value;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ExecMode {
    Agent,
    Plan,
    Ask,
}

impl Default for ExecMode {
    fn default() -> Self {
        Self::Agent
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EventKind {
    UserMsg,
    Thinking,
    TextDelta,
    ToolStart,
    ToolEnd,
    Artifact,
    TaskDone,
    TaskError,
    TaskCancelled,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FrameType {
    Hello,
    Ping,
    SessionBound,
    TaskEvent,
    TaskAck,
    TaskSync,
    RpcResult,
    Pong,
    RunTask,
    CancelTask,
    RpcCall,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WsFrame {
    #[serde(rename = "type")]
    pub frame_type: FrameType,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub payload: Option<Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HelloPayload {
    pub name: String,
    pub os: String,
    pub arch: String,
    pub default_cwd: String,
    pub workspaces: Vec<String>,
    pub models: Vec<String>,
    pub agent_version: String,
    pub paused: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SessionBoundPayload {
    pub session_id: String,
    #[serde(default)]
    pub task_id: String,
    pub engine_chat_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TaskEventPayload {
    pub session_id: String,
    pub task_id: String,
    pub kind: EventKind,
    pub data: Value,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AttachmentMeta {
    pub file_id: String,
    pub filename: String,
    pub mime_type: String,
    pub size_bytes: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RunTaskPayload {
    pub session_id: String,
    pub task_id: String,
    #[serde(default = "default_engine")]
    pub engine: String,
    #[serde(default)]
    pub engine_chat_id: String,
    pub workspace_path: String,
    #[serde(default)]
    pub mode: ExecMode,
    #[serde(default)]
    pub model: String,
    pub prompt: String,
    #[serde(default)]
    pub attachments: Vec<AttachmentMeta>,
}

fn default_engine() -> String {
    "cursor".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CancelTaskPayload {
    pub session_id: String,
    pub task_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RpcCallPayload {
    pub call_id: String,
    pub method: String,
    #[serde(default)]
    pub params: Option<Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RpcResultPayload {
    pub call_id: String,
    pub ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub result: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PairRequestResp {
    pub code: String,
    pub poll_secret: String,
    pub qr_payload: String,
    pub expires_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PairPollResp {
    pub status: String,
    #[serde(default)]
    pub machine_id: String,
    #[serde(default)]
    pub machine_token: String,
}
