//! WebSocket 长连接客户端：负责与云端 Go Hub 建立持久通道、指数退避重连、
//! 心跳保活，并将云端下发的 `run_task` / `cancel_task` / `rpc_call` 派发给本地引擎。

mod delivery;
use delivery::Delivery;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use anyhow::Result;
use async_trait::async_trait;
use chrono::Local;
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use tokio::sync::mpsc;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::http::header::AUTHORIZATION;
use tokio_tungstenite::tungstenite::Message;
use tokio_util::sync::CancellationToken;
use tracing::{error, info, warn};

use crate::config::DesktopConfig;
use crate::protocol::{
    AttachmentMeta, CancelTaskPayload, EventKind, FrameType, HelloPayload, RpcCallPayload,
    RpcResultPayload, RunTaskPayload, SessionBoundPayload, TaskEventPayload, WsFrame,
};
use crate::rpc::RpcContext;
use crate::runner::{AgentRunner, EventSink, TaskContext};
use crate::security::WorkspaceGuard;
use crate::state::{ActiveTaskInfo, AppState, ConnectionStatus};

/// 通过 mpsc 通道把 Runner 的事件推送给 WebSocket 写协程（解耦 IO 与执行逻辑）。
struct WsEventSink {
    delivery: Arc<Delivery>,
    task_id: String,
    cancel: CancellationToken,
    state: Arc<AppState>,
}

#[async_trait]
impl EventSink for WsEventSink {
    async fn on_session_bound(&self, session_id: &str, engine_chat_id: &str) {
        let frame = WsFrame {
            frame_type: FrameType::SessionBound,
            id: String::new(),
            payload: serde_json::to_value(SessionBoundPayload {
                session_id: session_id.to_string(),
                task_id: self.task_id.clone(),
                engine_chat_id: engine_chat_id.to_string(),
            })
            .ok(),
        };
        self.delivery.bind(frame);
    }

    async fn emit(&self, session_id: &str, task_id: &str, kind: EventKind, data: Value) {
        if kind == EventKind::ToolStart {
            let name = data.get("name").and_then(Value::as_str).unwrap_or("工具");
            let detail = data.get("detail").and_then(Value::as_str).unwrap_or("");
            self.state.push_activity(
                "info",
                format!("执行工具: {name}"),
                detail,
                Some(task_id.into()),
            );
        } else if kind == EventKind::TaskError {
            let msg = data
                .get("message")
                .and_then(Value::as_str)
                .unwrap_or("执行失败");
            self.state
                .push_activity("error", "任务执行失败", msg, Some(task_id.into()));
        } else if kind == EventKind::TaskDone {
            self.state
                .push_activity("task", "任务已完成", session_id, Some(task_id.into()));
        }

        let terminal = matches!(
            kind,
            EventKind::TaskDone | EventKind::TaskError | EventKind::TaskCancelled
        );
        let frame = WsFrame {
            frame_type: FrameType::TaskEvent,
            id: uuid::Uuid::new_v4().to_string(),
            payload: serde_json::to_value(TaskEventPayload {
                session_id: session_id.to_string(),
                task_id: task_id.to_string(),
                kind,
                data,
            })
            .ok(),
        };
        self.delivery.enqueue(frame, terminal, &self.cancel).await;
    }

    async fn on_artifact_file(&self, session_id: &str, task_id: &str, path: &Path) {
        let file = self
            .delivery
            .deliver(&self.state, session_id, task_id, path)
            .await;
        let failed = file.get("delivery_error").is_some();
        self.state.push_activity(
            if failed { "warn" } else { "task" },
            if failed {
                "文档未送达"
            } else {
                "文档已上传"
            },
            path.display().to_string(),
            Some(task_id.to_string()),
        );
        self.emit(session_id, task_id, EventKind::Artifact, file)
            .await;
    }
}

/// 后台常驻循环：未配对时挂起等待通知；已配对则持续维持 WSS 长连接。
pub async fn run_forever(state: Arc<AppState>) {
    let mut backoff_secs = 2u64;
    let mut delivery = Arc::new(Delivery::default());
    let mut pairing = None;

    loop {
        let cfg = state.config();
        let next = cfg
            .machine_id
            .clone()
            .map(|id| (id, cfg.normalized_server_url()));
        if next != pairing {
            for task in state.task_refs() {
                state.cancel_task(&task.task_id);
            }
            delivery = Arc::new(Delivery::default());
            pairing = next;
        }
        if !cfg.is_paired() {
            state.set_status(ConnectionStatus::Unpaired, "等待与手机 App 配对");
            state.reconnect_notify.notified().await;
            backoff_secs = 2;
            continue;
        }

        state.set_status(ConnectionStatus::Connecting, "正在连接云端中继…");
        match connect_and_serve(state.clone(), cfg, delivery.clone()).await {
            Ok(()) => {
                backoff_secs = 2;
            }
            Err(err) => {
                warn!("ws connection ended: {err}");
                state.set_status(
                    ConnectionStatus::Reconnecting,
                    format!("连接中断，{backoff_secs} 秒后重连…"),
                );
                tokio::select! {
                    _ = tokio::time::sleep(Duration::from_secs(backoff_secs)) => {}
                    _ = state.reconnect_notify.notified() => {
                        backoff_secs = 2;
                    }
                }
                backoff_secs = (backoff_secs * 2).min(30);
            }
        }
    }
}

async fn connect_and_serve(
    state: Arc<AppState>,
    cfg: DesktopConfig,
    delivery: Arc<Delivery>,
) -> Result<()> {
    let token = cfg
        .machine_token
        .as_deref()
        .ok_or_else(|| anyhow::anyhow!("missing machine token"))?;
    let ws_url = cfg.ws_url();

    let mut req = ws_url.into_client_request()?;
    req.headers_mut()
        .insert(AUTHORIZATION, format!("Bearer {token}").parse()?);

    let (ws_stream, _) = tokio::time::timeout(
        Duration::from_secs(20),
        tokio_tungstenite::connect_async(req),
    )
    .await??;
    info!("connected to xi relay: {}", cfg.normalized_server_url());
    state.set_status(ConnectionStatus::Online, "已连接，随时响应手机指令");
    state.push_activity(
        "info",
        "已连接到云端中继",
        cfg.normalized_server_url(),
        None,
    );

    let (mut ws_sink, mut ws_read) = ws_stream.split();
    let (tx, mut rx) = mpsc::unbounded_channel::<WsFrame>();

    delivery.attach(&tx, || state.task_refs());
    let hello = send_hello(&state, &tx);
    tokio::pin!(hello);
    let mut probing = true;
    let mut refresh_again = false;

    // 独立写任务：将内部队列中的帧序列化发送。
    let mut writer = tokio::spawn(async move {
        while let Some(frame) = rx.recv().await {
            let Ok(raw) = serde_json::to_string(&frame) else {
                continue;
            };
            if !matches!(
                tokio::time::timeout(
                    Duration::from_secs(15),
                    ws_sink.send(Message::Text(raw.into()))
                )
                .await,
                Ok(Ok(()))
            ) {
                break;
            }
        }
    });

    let mut heartbeat = tokio::time::interval(Duration::from_secs(25));
    heartbeat.tick().await; // 跳过首次立即触发

    let reconnect = state.reconnect_notify.clone();
    let mut last_read = tokio::time::Instant::now();
    loop {
        tokio::select! {
            _ = &mut writer => anyhow::bail!("中继写连接已断开"),
            _ = &mut hello, if probing => {
                probing = refresh_again;
                refresh_again = false;
                if probing {
                    hello.set(send_hello(&state, &tx));
                }
            }
            _ = reconnect.notified() => {
                let next = state.config();
                if next.machine_token != cfg.machine_token || next.ws_url() != cfg.ws_url() {
                    break;
                }
                if probing {
                    refresh_again = true;
                } else {
                    hello.set(send_hello(&state, &tx));
                    probing = true;
                }
            }
            _ = heartbeat.tick() => {
                if last_read.elapsed() > Duration::from_secs(75) {
                    writer.abort();
                    anyhow::bail!("中继心跳超时");
                }
                let _ = tx.send(WsFrame {
                    frame_type: FrameType::Ping,
                    id: String::new(),
                    payload: None,
                });
            }
            msg = ws_read.next() => {
                last_read = tokio::time::Instant::now();
                match msg {
                    Some(Ok(Message::Text(txt))) => {
                        if let Ok(frame) = serde_json::from_str::<WsFrame>(&txt) {
                            handle_incoming_frame(state.clone(), tx.clone(), delivery.clone(), frame);
                        }
                    }
                    Some(Ok(Message::Close(_))) | None => break,
                    Some(Err(e)) => {
                        writer.abort();
                        return Err(e.into());
                    }
                    _ => {}
                }
            }
        }
    }

    writer.abort();
    Ok(())
}

async fn send_hello(state: &Arc<AppState>, tx: &mpsc::UnboundedSender<WsFrame>) {
    let (health, models) = tokio::join!(state.cursor_health(), state.cursor_runner.list_models());
    let cfg = state.config();
    let hello = HelloPayload {
        name: cfg.machine_name,
        os: std::env::consts::OS.to_string(),
        arch: std::env::consts::ARCH.to_string(),
        default_cwd: cfg.default_cwd,
        workspaces: cfg.workspaces,
        models,
        agent_version: health.version,
        paused: cfg.paused,
    };
    let _ = tx.send(WsFrame {
        frame_type: FrameType::Hello,
        id: String::new(),
        payload: serde_json::to_value(hello).ok(),
    });
}

/// 仅用于桌面列表和日志。执行器仍然使用 payload.prompt 原文。
fn task_preview(prompt: &str) -> String {
    const LIMIT: usize = 32;
    let prompt = prompt.trim();
    if prompt.is_empty() {
        return "附件任务".into();
    }
    let count = prompt.chars().count();
    if count <= LIMIT {
        return prompt.split_whitespace().collect::<Vec<_>>().join(" ");
    }

    // “根据…，生成…”一类请求优先显示要做的事，不把背景当作任务名。
    let mut clauses = prompt
        .split(['，', '。', '；', '！', '？', '\n', ';'])
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let first = clauses.next().unwrap_or(prompt);
    let is_context = ["根据", "基于", "参考", "按照", "结合", "你好", "您好"]
        .iter()
        .any(|prefix| first.trim_start_matches('请').starts_with(prefix));
    let subject = clauses
        .next()
        .filter(|next| {
            is_context
                && !["要求", "注意", "不要", "格式", "其中"]
                    .iter()
                    .any(|prefix| next.starts_with(prefix))
        })
        .unwrap_or(first);
    let mut chars = subject.chars();
    let mut summary: String = chars.by_ref().take(LIMIT).collect();
    if chars.next().is_some() {
        summary.push('…');
    }
    format!("任务摘要：{summary}（已接收 {count} 字）")
}

fn handle_incoming_frame(
    state: Arc<AppState>,
    tx: mpsc::UnboundedSender<WsFrame>,
    delivery: Arc<Delivery>,
    frame: WsFrame,
) {
    match frame.frame_type {
        FrameType::TaskAck => delivery.ack(&frame.id),
        FrameType::RunTask => {
            let Some(payload) = frame
                .payload
                .and_then(|v| serde_json::from_value::<RunTaskPayload>(v).ok())
            else {
                return;
            };
            let preview = task_preview(&payload.prompt);
            // 在处理下一帧前登记，避免在 spawn 调度或附件下载期间丢失停止指令。
            let Some(cancel) = state.register_task(ActiveTaskInfo {
                task_id: payload.task_id.clone(),
                session_id: payload.session_id.clone(),
                workspace: payload.workspace_path.clone(),
                prompt_preview: preview.clone(),
                started_at: Local::now().format("%H:%M:%S").to_string(),
            }) else {
                return;
            };
            tokio::spawn(async move {
                let task_id = payload.task_id.clone();
                execute_run_task(state.clone(), delivery, payload, preview, cancel).await;
                state.finish_task(&task_id);
            });
        }
        FrameType::CancelTask => {
            if let Some(p) = frame
                .payload
                .and_then(|v| serde_json::from_value::<CancelTaskPayload>(v).ok())
            {
                state.cancel_task_or_session(&p.task_id, &p.session_id);
            }
        }
        FrameType::RpcCall => {
            let Some(call) = frame
                .payload
                .and_then(|v| serde_json::from_value::<RpcCallPayload>(v).ok())
            else {
                return;
            };
            tokio::spawn(execute_rpc_call(state, tx, delivery, call));
        }
        _ => {}
    }
}

async fn execute_run_task(
    state: Arc<AppState>,
    delivery: Arc<Delivery>,
    mut payload: RunTaskPayload,
    preview: String,
    cancel: CancellationToken,
) {
    let sink: Arc<dyn EventSink> = Arc::new(WsEventSink {
        delivery,
        task_id: payload.task_id.clone(),
        cancel: cancel.clone(),
        state: state.clone(),
    });
    let cfg = state.config();

    if cfg.paused {
        sink.emit(
            &payload.session_id,
            &payload.task_id,
            EventKind::TaskError,
            json!({ "message": "电脑端已开启暂停接单，请先在桌面端恢复" }),
        )
        .await;
        return;
    }

    // 手机端未显式指定具体模型（空或 auto）时，采用桌面端配置的默认模型。
    if payload.model.trim().is_empty() || payload.model.trim() == "auto" {
        payload.model = cfg.default_model.clone();
    }

    let resolved_cwd = match WorkspaceGuard::resolve_allowed(
        &payload.workspace_path,
        &cfg.workspaces,
        &cfg.default_cwd,
    ) {
        Ok(p) => p,
        Err(e) => {
            sink.emit(
                &payload.session_id,
                &payload.task_id,
                EventKind::TaskError,
                json!({ "message": e.to_string() }),
            )
            .await;
            return;
        }
    };

    let runner = match state.runners.resolve(&payload.engine) {
        Ok(r) => r,
        Err(e) => {
            sink.emit(
                &payload.session_id,
                &payload.task_id,
                EventKind::TaskError,
                json!({ "message": e.to_string() }),
            )
            .await;
            return;
        }
    };

    // 下载手机附件到本地工作区收件箱（.xi-inbox/<task_id>/）
    let attachment_paths = tokio::select! {
        biased;
        _ = cancel.cancelled() => {
            sink.emit(&payload.session_id, &payload.task_id, EventKind::TaskCancelled, json!({"reason":"准备阶段已停止"})).await;
            return;
        }
        paths = download_attachments(&state, &cfg, &resolved_cwd, &payload) => paths,
    };
    if attachment_paths.len() != payload.attachments.len() {
        sink.emit(
            &payload.session_id,
            &payload.task_id,
            EventKind::TaskError,
            json!({"message":"附件下载不完整，未启动任务，请重试"}),
        )
        .await;
        return;
    }

    state.audit.record(
        "run_task",
        &payload.session_id,
        &payload.task_id,
        &resolved_cwd.display().to_string(),
        &preview,
    );
    let model_tag = if payload.model.trim().is_empty() {
        "auto"
    } else {
        payload.model.trim()
    };
    state.push_activity(
        "task",
        format!("收到手机指令（{:?} · {}）", payload.mode, model_tag),
        preview,
        Some(payload.task_id.clone()),
    );

    let task_id = payload.task_id.clone();
    let session_id = payload.session_id.clone();
    let ctx = TaskContext {
        payload,
        resolved_cwd,
        attachment_paths,
    };

    if let Err(err) = runner.run_task(ctx, sink.clone(), cancel).await {
        error!("runner failed: {err}");
        sink.emit(
            &session_id,
            &task_id,
            EventKind::TaskError,
            json!({ "message": err.to_string() }),
        )
        .await;
    }
}

async fn execute_rpc_call(
    state: Arc<AppState>,
    tx: mpsc::UnboundedSender<WsFrame>,
    delivery: Arc<Delivery>,
    call: RpcCallPayload,
) {
    let cfg = state.config();
    state
        .audit
        .record("rpc", "", &call.call_id, &cfg.default_cwd, &call.method);
    let rpc_ctx = RpcContext {
        config: cfg,
        runners: state.runners.clone(),
        http: state.http.clone(),
    };

    let outcome = if call.method == "retry_artifact" {
        delivery
            .retry(&state, call.params.unwrap_or(Value::Null))
            .await
    } else {
        state
            .rpc
            .dispatch(&rpc_ctx, &call.method, call.params)
            .await
    };
    let res = match outcome {
        Ok(val) => RpcResultPayload {
            call_id: call.call_id.clone(),
            ok: true,
            result: Some(val),
            error: None,
        },
        Err(e) => RpcResultPayload {
            call_id: call.call_id.clone(),
            ok: false,
            result: None,
            error: Some(e.to_string()),
        },
    };

    let _ = tx.send(WsFrame {
        frame_type: FrameType::RpcResult,
        id: call.call_id,
        payload: serde_json::to_value(res).ok(),
    });
}

async fn download_attachments(
    state: &Arc<AppState>,
    cfg: &DesktopConfig,
    cwd: &Path,
    payload: &RunTaskPayload,
) -> Vec<PathBuf> {
    if payload.attachments.is_empty() {
        return Vec::new();
    }
    let Some(token) = cfg.machine_token.as_deref() else {
        return Vec::new();
    };
    let inbox = cwd.join(".xi-inbox").join(&payload.task_id);
    if std::fs::create_dir_all(&inbox).is_err() {
        return Vec::new();
    }
    let base = cfg.normalized_server_url();
    let mut saved = Vec::new();
    for att in &payload.attachments {
        if let Some(p) = download_one(&state.http, &base, token, &inbox, att).await {
            saved.push(p);
        }
    }
    saved
}

async fn download_one(
    http: &reqwest::Client,
    base: &str,
    token: &str,
    inbox: &Path,
    att: &AttachmentMeta,
) -> Option<PathBuf> {
    let url = format!("{base}/v1/xi/desktop/files/{}", att.file_id);
    let resp = http.get(&url).bearer_auth(token).send().await.ok()?;
    if !resp.status().is_success() {
        return None;
    }
    let bytes = resp.bytes().await.ok()?;
    let target = inbox.join(&att.filename);
    std::fs::write(&target, &bytes).ok()?;
    Some(target)
}

fn guess_mime_type(path: &Path) -> &'static str {
    let ext = path
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    match ext.as_str() {
        "docx" => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "doc" => "application/msword",
        "xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        "xls" => "application/vnd.ms-excel",
        "pptx" => "application/vnd.openxmlformats-officedocument.presentationml.presentation",
        "ppt" => "application/vnd.ms-powerpoint",
        "pdf" => "application/pdf",
        "md" | "markdown" => "text/markdown; charset=utf-8",
        "txt" | "log" => "text/plain; charset=utf-8",
        "csv" => "text/csv; charset=utf-8",
        "json" => "application/json; charset=utf-8",
        "html" | "htm" => "text/html; charset=utf-8",
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "webp" => "image/webp",
        "zip" => "application/zip",
        _ => "application/octet-stream",
    }
}

#[cfg(test)]
mod tests {
    use super::task_preview;

    #[test]
    fn preview_keeps_short_tasks_and_names_attachment_only_tasks() {
        assert_eq!(task_preview("整理项目文档"), "整理项目文档");
        assert_eq!(task_preview(" \n"), "附件任务");
        assert_eq!(task_preview(&"中".repeat(32)), "中".repeat(32));
    }

    #[test]
    fn preview_names_the_request_and_counts_the_entire_prompt() {
        let prompt = "根据招标文件，输出档案系统高并发改造方案，要求提供架构图和完整的 Word 文档。";
        assert_eq!(
            task_preview(prompt),
            format!(
                "任务摘要：输出档案系统高并发改造方案（已接收 {} 字）",
                prompt.chars().count()
            )
        );
        let prompt = "根据会议纪要整理本周待办事项，要求明确每件事项对应的责任人以及完成时间。";
        assert!(task_preview(prompt).contains("根据会议纪要整理本周待办事项"));
    }

    #[test]
    fn preview_marks_a_cut_inside_a_long_clause() {
        let prompt = "文".repeat(31) + "📄末尾";
        assert_eq!(
            task_preview(&prompt),
            format!("任务摘要：{}📄…（已接收 34 字）", "文".repeat(31))
        );
    }
}
