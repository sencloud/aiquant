//! Cursor Agent CLI 执行策略（`AgentRunner` 的主力实现）。
//!
//! 直接调度本机安装的 Cursor CLI（如 `%LOCALAPPDATA%\cursor-agent\agent.cmd`）：
//! - 新会话通过 `create-chat` 获取持久化 `chat_id`
//! - 执行任务使用 `-p --output-format stream-json --stream-partial-output --resume <chat_id>`
//! - 实时解析 NDJSON 输出流（thinking / assistant text delta / tool_call / result）
//! - 取消任务时彻底清理子进程树（Windows 下通过 `taskkill /PID /T /F`）

use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, RwLock};
use std::time::{Duration, Instant};

use anyhow::{bail, Context, Result};
use async_trait::async_trait;
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::Command;
use tokio_util::sync::CancellationToken;
use tracing::{debug, warn};

use crate::protocol::{EventKind, ExecMode};
use crate::runner::{AgentRunner, EventSink, RunnerHealth, TaskContext};

pub struct CursorCliRunner {
    custom_path: RwLock<Option<String>>,
}

impl CursorCliRunner {
    pub fn new(custom_path: Option<String>) -> Self {
        Self {
            custom_path: RwLock::new(custom_path),
        }
    }

    pub fn set_custom_path(&self, path: Option<String>) {
        if let Ok(mut guard) = self.custom_path.write() {
            *guard = path.filter(|s| !s.trim().is_empty());
        }
    }

    /// 按优先级定位本机 Cursor Agent CLI：
    /// 1. 用户自定义路径
    /// 2. Windows `%LOCALAPPDATA%\cursor-agent\agent.cmd`
    /// 3. macOS / Linux `~/.local/bin/cursor-agent` 或 `~/.local/bin/agent`
    /// 4. PATH 中的 `cursor-agent` / `agent`
    pub fn resolve_executable(&self) -> Option<PathBuf> {
        if let Ok(guard) = self.custom_path.read() {
            if let Some(p) = guard.as_deref() {
                let pb = PathBuf::from(p);
                if pb.exists() {
                    return Some(pb);
                }
            }
        }

        #[cfg(target_os = "windows")]
        {
            if let Ok(local_app_data) = std::env::var("LOCALAPPDATA") {
                for name in ["agent.cmd", "cursor-agent.cmd"] {
                    let cand = PathBuf::from(&local_app_data)
                        .join("cursor-agent")
                        .join(name);
                    if cand.exists() {
                        return Some(cand);
                    }
                }
            }
        }

        #[cfg(not(target_os = "windows"))]
        {
            if let Some(home) = dirs::home_dir() {
                for rel in [
                    ".local/bin/cursor-agent",
                    ".local/bin/agent",
                    ".cursor/bin/agent",
                ] {
                    let cand = home.join(rel);
                    if cand.exists() {
                        return Some(cand);
                    }
                }
            }
        }

        // 兜底检查 PATH
        for name in ["cursor-agent", "agent"] {
            if let Some(found) = find_in_path(name) {
                return Some(found);
            }
        }
        None
    }

    fn build_command(exe: &Path, args: &[String]) -> Command {
        #[cfg(target_os = "windows")]
        {
            let ext = exe
                .extension()
                .and_then(|s| s.to_str())
                .unwrap_or("")
                .to_ascii_lowercase();
            let mut cmd = if ext == "cmd" || ext == "bat" {
                let mut c = Command::new("cmd");
                c.arg("/C").arg(exe);
                c
            } else {
                Command::new(exe)
            };
            cmd.args(args);
            // Windows 避免闪烁黑框
            const CREATE_NO_WINDOW: u32 = 0x0800_0000;
            cmd.creation_flags(CREATE_NO_WINDOW);
            cmd
        }
        #[cfg(not(target_os = "windows"))]
        {
            let mut cmd = Command::new(exe);
            cmd.args(args);
            cmd
        }
    }

    async fn create_chat_id(&self, exe: &Path, cwd: &Path) -> Option<String> {
        let args = vec!["create-chat".to_string()];
        let out = Self::build_command(exe, &args)
            .current_dir(cwd)
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .output()
            .await
            .ok()?;
        if !out.status.success() {
            return None;
        }
        let text = String::from_utf8_lossy(&out.stdout);
        for line in text.lines() {
            let trimmed = line.trim();
            if !trimmed.is_empty() && !trimmed.contains(' ') {
                return Some(trimmed.to_string());
            }
        }
        None
    }

    fn compose_prompt(ctx: &TaskContext) -> String {
        if ctx.attachment_paths.is_empty() {
            return ctx.payload.prompt.clone();
        }
        let mut out = String::new();
        out.push_str(&ctx.payload.prompt);
        out.push_str("\n\n[手机上传的本地附件路径]\n");
        for p in &ctx.attachment_paths {
            out.push_str("- ");
            out.push_str(&p.display().to_string());
            out.push('\n');
        }
        out
    }
}

#[async_trait]
impl AgentRunner for CursorCliRunner {
    fn id(&self) -> &'static str {
        "cursor"
    }

    async fn health_check(&self) -> RunnerHealth {
        let Some(exe) = self.resolve_executable() else {
            return RunnerHealth {
                engine: "cursor".into(),
                available: false,
                executable: String::new(),
                version: String::new(),
                message: "未检测到 Cursor Agent CLI，请在设置中指定路径或先安装 cursor-agent".into(),
            };
        };

        let out = Self::build_command(&exe, &["--version".to_string()])
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .output()
            .await;

        match out {
            Ok(o) if o.status.success() => {
                let ver = String::from_utf8_lossy(&o.stdout).trim().to_string();
                RunnerHealth {
                    engine: "cursor".into(),
                    available: true,
                    executable: exe.display().to_string(),
                    version: ver,
                    message: "Cursor Agent CLI 就绪".into(),
                }
            }
            Ok(o) => RunnerHealth {
                engine: "cursor".into(),
                available: false,
                executable: exe.display().to_string(),
                version: String::new(),
                message: format!(
                    "执行 --version 失败: {}",
                    String::from_utf8_lossy(&o.stderr).trim()
                ),
            },
            Err(e) => RunnerHealth {
                engine: "cursor".into(),
                available: false,
                executable: exe.display().to_string(),
                version: String::new(),
                message: format!("无法启动 Cursor CLI: {e}"),
            },
        }
    }

    async fn list_models(&self) -> Vec<String> {
        let mut models = vec!["auto".to_string()];
        let Some(exe) = self.resolve_executable() else {
            return models;
        };
        let Ok(out) = Self::build_command(&exe, &["--list-models".to_string()])
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .output()
            .await
        else {
            return models;
        };
        if !out.status.success() {
            return models;
        }
        let text = String::from_utf8_lossy(&out.stdout);
        for line in text.lines() {
            let trimmed = line.trim();
            if trimmed.is_empty()
                || trimmed.starts_with("Available")
                || trimmed.starts_with("Loading")
                || trimmed.starts_with('-')
            {
                continue;
            }
            // 形如 "composer-2.5 - Composer 2.5" -> 取首个 token
            if let Some(id) = trimmed.split_whitespace().next() {
                if id != "auto"
                    && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '.' || c == '_')
                    && !models.iter().any(|m| m == id)
                {
                    models.push(id.to_string());
                }
            }
        }
        models
    }

    async fn run_task(
        &self,
        ctx: TaskContext,
        sink: Arc<dyn EventSink>,
        cancel: CancellationToken,
    ) -> Result<()> {
        let Some(exe) = self.resolve_executable() else {
            bail!("本机未找到 Cursor Agent CLI，无法执行任务");
        };

        let session_id = ctx.payload.session_id.clone();
        let task_id = ctx.payload.task_id.clone();

        // 若尚未绑定 Cursor 原生 chat_id，先创建并回报云端，实现跨轮记忆。
        let mut chat_id = ctx.payload.engine_chat_id.trim().to_string();
        if chat_id.is_empty() {
            if let Some(created) = self.create_chat_id(&exe, &ctx.resolved_cwd).await {
                chat_id = created.clone();
                sink.on_session_bound(&session_id, &created).await;
            }
        }

        let mut args = vec![
            "-p".to_string(),
            "--output-format".to_string(),
            "stream-json".to_string(),
            "--stream-partial-output".to_string(),
            "--trust".to_string(),
            "--workspace".to_string(),
            ctx.resolved_cwd.display().to_string(),
        ];

        if !chat_id.is_empty() {
            args.push("--resume".to_string());
            args.push(chat_id);
        }

        let model = ctx.payload.model.trim();
        if !model.is_empty() && model != "auto" {
            args.push("--model".to_string());
            args.push(model.to_string());
        }

        match ctx.payload.mode {
            ExecMode::Agent => {
                args.push("--force".to_string());
                args.push("--approve-mcps".to_string());
            }
            ExecMode::Plan => {
                args.push("--mode".to_string());
                args.push("plan".to_string());
            }
            ExecMode::Ask => {
                args.push("--mode".to_string());
                args.push("ask".to_string());
            }
        }

        let prompt = Self::compose_prompt(&ctx);
        args.push(prompt);

        let mut child = Self::build_command(&exe, &args)
            .current_dir(&ctx.resolved_cwd)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .with_context(|| format!("启动 Cursor CLI 失败: {}", exe.display()))?;

        let pid = child.id();
        let stdout = child.stdout.take().context("missing stdout")?;
        let stderr = child.stderr.take().context("missing stderr")?;

        let stderr_task = tokio::spawn(async move {
            let mut reader = BufReader::new(stderr).lines();
            let mut buf = String::new();
            while let Ok(Some(line)) = reader.next_line().await {
                if buf.len() < 4096 {
                    buf.push_str(&line);
                    buf.push('\n');
                }
            }
            buf
        });

        let mut lines = BufReader::new(stdout).lines();
        let mut pending_text = String::new();
        let mut last_flush = Instant::now();
        let mut emitted_terminal = false;
        let mut saw_any_text = false;

        let flush_interval = Duration::from_millis(50);

        loop {
            tokio::select! {
                _ = cancel.cancelled() => {
                    if let Some(p) = pid {
                        kill_process_tree(p).await;
                    }
                    let _ = child.kill().await;
                    if !pending_text.is_empty() {
                        let chunk = std::mem::take(&mut pending_text);
                        sink.emit(&session_id, &task_id, EventKind::TextDelta, json!({ "text": chunk })).await;
                    }
                    sink.emit(&session_id, &task_id, EventKind::TaskCancelled, json!({ "reason": "已由用户手动停止" })).await;
                    return Ok(());
                }
                line_res = lines.next_line() => {
                    match line_res {
                        Ok(Some(line)) => {
                            let trimmed = line.trim();
                            if trimmed.is_empty() {
                                continue;
                            }
                            match parse_stream_json_line(trimmed) {
                                ParsedStreamEvent::SessionId(sid) => {
                                    sink.on_session_bound(&session_id, &sid).await;
                                }
                                ParsedStreamEvent::TextDelta(delta) => {
                                    saw_any_text = true;
                                    pending_text.push_str(&delta);
                                    if last_flush.elapsed() >= flush_interval || pending_text.len() >= 120 {
                                        let chunk = std::mem::take(&mut pending_text);
                                        sink.emit(&session_id, &task_id, EventKind::TextDelta, json!({ "text": chunk })).await;
                                        last_flush = Instant::now();
                                    }
                                }
                                ParsedStreamEvent::Thinking(thought) => {
                                    sink.emit(&session_id, &task_id, EventKind::Thinking, json!({ "text": thought })).await;
                                }
                                ParsedStreamEvent::ToolStart { call_id, name, detail } => {
                                    flush_pending(&mut pending_text, &sink, &session_id, &task_id).await;
                                    sink.emit(
                                        &session_id,
                                        &task_id,
                                        EventKind::ToolStart,
                                        json!({ "call_id": call_id, "name": name, "detail": detail }),
                                    ).await;
                                }
                                ParsedStreamEvent::ToolEnd { call_id, name, ok, summary } => {
                                    sink.emit(
                                        &session_id,
                                        &task_id,
                                        EventKind::ToolEnd,
                                        json!({ "call_id": call_id, "name": name, "ok": ok, "summary": summary }),
                                    ).await;
                                }
                                ParsedStreamEvent::Result { is_error, result_text, duration_ms } => {
                                    flush_pending(&mut pending_text, &sink, &session_id, &task_id).await;
                                    if !saw_any_text && !result_text.is_empty() {
                                        sink.emit(&session_id, &task_id, EventKind::TextDelta, json!({ "text": result_text })).await;
                                    }
                                    emitted_terminal = true;
                                    if is_error {
                                        sink.emit(
                                            &session_id,
                                            &task_id,
                                            EventKind::TaskError,
                                            json!({ "message": result_text, "duration_ms": duration_ms }),
                                        ).await;
                                    } else {
                                        sink.emit(
                                            &session_id,
                                            &task_id,
                                            EventKind::TaskDone,
                                            json!({ "duration_ms": duration_ms }),
                                        ).await;
                                    }
                                }
                                ParsedStreamEvent::RawFallback(text) => {
                                    debug!("cursor raw line: {text}");
                                }
                            }
                        }
                        Ok(None) => break,
                        Err(e) => {
                            warn!("read cursor stdout error: {e}");
                            break;
                        }
                    }
                }
            }
        }

        flush_pending(&mut pending_text, &sink, &session_id, &task_id).await;
        let status = child.wait().await?;
        let stderr_text = stderr_task.await.unwrap_or_default();

        if !emitted_terminal {
            if status.success() {
                sink.emit(&session_id, &task_id, EventKind::TaskDone, json!({}))
                    .await;
            } else {
                let msg = if stderr_text.trim().is_empty() {
                    format!("Cursor Agent 异常退出（code={:?}）", status.code())
                } else {
                    stderr_text.trim().to_string()
                };
                sink.emit(
                    &session_id,
                    &task_id,
                    EventKind::TaskError,
                    json!({ "message": msg }),
                )
                .await;
            }
        }
        Ok(())
    }
}

async fn flush_pending(
    pending: &mut String,
    sink: &Arc<dyn EventSink>,
    session_id: &str,
    task_id: &str,
) {
    if !pending.is_empty() {
        let chunk = std::mem::take(pending);
        sink.emit(session_id, task_id, EventKind::TextDelta, json!({ "text": chunk }))
            .await;
    }
}

enum ParsedStreamEvent {
    SessionId(String),
    TextDelta(String),
    Thinking(String),
    ToolStart {
        call_id: String,
        name: String,
        detail: String,
    },
    ToolEnd {
        call_id: String,
        name: String,
        ok: bool,
        summary: String,
    },
    Result {
        is_error: bool,
        result_text: String,
        duration_ms: u64,
    },
    RawFallback(String),
}

/// 兼容解析 Cursor Agent CLI `--output-format stream-json` 的多种事件形态。
fn parse_stream_json_line(line: &str) -> ParsedStreamEvent {
    let Ok(v) = serde_json::from_str::<Value>(line) else {
        return ParsedStreamEvent::RawFallback(line.to_string());
    };
    let ev_type = v.get("type").and_then(Value::as_str).unwrap_or("");
    let subtype = v.get("subtype").and_then(Value::as_str).unwrap_or("");

    match ev_type {
        "system" => {
            if let Some(sid) = v.get("session_id").and_then(Value::as_str) {
                if !sid.is_empty() {
                    return ParsedStreamEvent::SessionId(sid.to_string());
                }
            }
            ParsedStreamEvent::RawFallback(line.to_string())
        }
        "thinking" => {
            let text = v
                .get("text")
                .or_else(|| v.get("delta"))
                .and_then(Value::as_str)
                .unwrap_or("");
            if text.is_empty() {
                ParsedStreamEvent::RawFallback(line.to_string())
            } else {
                ParsedStreamEvent::Thinking(text.to_string())
            }
        }
        "assistant" => {
            // 既支持 partial delta，也支持 content block 数组
            if let Some(delta) = v.get("delta").and_then(Value::as_str) {
                if !delta.is_empty() {
                    return ParsedStreamEvent::TextDelta(delta.to_string());
                }
            }
            if let Some(blocks) = v
                .get("message")
                .and_then(|m| m.get("content"))
                .and_then(Value::as_array)
            {
                let mut combined = String::new();
                for block in blocks {
                    let btype = block.get("type").and_then(Value::as_str).unwrap_or("");
                    if btype == "text" {
                        if let Some(t) = block.get("text").and_then(Value::as_str) {
                            combined.push_str(t);
                        }
                    } else if btype == "thinking" {
                        if let Some(t) = block.get("thinking").and_then(Value::as_str) {
                            return ParsedStreamEvent::Thinking(t.to_string());
                        }
                    }
                }
                if !combined.is_empty() {
                    return ParsedStreamEvent::TextDelta(combined);
                }
            }
            ParsedStreamEvent::RawFallback(line.to_string())
        }
        "tool_call" => {
            let call_id = v
                .get("call_id")
                .or_else(|| v.get("id"))
                .and_then(Value::as_str)
                .unwrap_or("tool")
                .to_string();
            let (name, detail, summary) = extract_tool_info(&v);
            if subtype == "completed" || subtype == "error" || subtype == "result" {
                let ok = subtype != "error"
                    && v.get("error").is_none()
                    && v.get("is_error").and_then(Value::as_bool) != Some(true);
                ParsedStreamEvent::ToolEnd {
                    call_id,
                    name,
                    ok,
                    summary,
                }
            } else {
                ParsedStreamEvent::ToolStart {
                    call_id,
                    name,
                    detail,
                }
            }
        }
        "result" => {
            let is_error = v.get("is_error").and_then(Value::as_bool).unwrap_or(false)
                || subtype == "error";
            let result_text = v
                .get("result")
                .or_else(|| v.get("error"))
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            let duration_ms = v.get("duration_ms").and_then(Value::as_u64).unwrap_or(0);
            ParsedStreamEvent::Result {
                is_error,
                result_text,
                duration_ms,
            }
        }
        _ => ParsedStreamEvent::RawFallback(line.to_string()),
    }
}

fn extract_tool_info(v: &Value) -> (String, String, String) {
    if let Some(tc) = v.get("tool_call").and_then(Value::as_object) {
        if let Some((k, inner)) = tc.iter().next() {
            let args = inner.get("args").unwrap_or(inner);
            let detail = args
                .get("path")
                .or_else(|| args.get("command"))
                .or_else(|| args.get("pattern"))
                .or_else(|| args.get("query"))
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            let summary = inner
                .get("result")
                .and_then(|r| r.get("success").or_else(|| r.get("error")))
                .map(|x| truncate_chars(&x.to_string(), 160))
                .unwrap_or_else(|| detail.clone());
            return (humanize_tool_name(k), detail, summary);
        }
    }
    let name = v
        .get("name")
        .and_then(Value::as_str)
        .unwrap_or("tool")
        .to_string();
    (humanize_tool_name(&name), String::new(), String::new())
}

fn humanize_tool_name(raw: &str) -> String {
    let lower = raw.to_ascii_lowercase();
    if lower.contains("read") {
        "读取文件".into()
    } else if lower.contains("write") || lower.contains("edit") || lower.contains("strreplace") {
        "修改文件".into()
    } else if lower.contains("shell") || lower.contains("bash") || lower.contains("terminal") {
        "运行命令".into()
    } else if lower.contains("grep") || lower.contains("glob") || lower.contains("search") {
        "检索代码".into()
    } else if lower.contains("mcp") {
        "调用 MCP 工具".into()
    } else {
        raw.to_string()
    }
}

fn truncate_chars(s: &str, max: usize) -> String {
    if s.chars().count() <= max {
        s.to_string()
    } else {
        let head: String = s.chars().take(max).collect();
        format!("{head}…")
    }
}

fn find_in_path(binary: &str) -> Option<PathBuf> {
    let path_var = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path_var) {
        let cand = dir.join(binary);
        if cand.is_file() {
            return Some(cand);
        }
        #[cfg(target_os = "windows")]
        for ext in ["exe", "cmd", "bat"] {
            let cand_ext = dir.join(format!("{binary}.{ext}"));
            if cand_ext.is_file() {
                return Some(cand_ext);
            }
        }
    }
    None
}

async fn kill_process_tree(pid: u32) {
    #[cfg(target_os = "windows")]
    {
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        let _ = Command::new("taskkill")
            .args(["/PID", &pid.to_string(), "/T", "/F"])
            .creation_flags(CREATE_NO_WINDOW)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .await;
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = Command::new("kill")
            .args(["-9", &pid.to_string()])
            .status()
            .await;
    }
}
