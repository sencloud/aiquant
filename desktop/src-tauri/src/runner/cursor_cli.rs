//! Cursor Agent CLI 执行策略（`AgentRunner` 的主力实现）。
//!
//! 直接调度本机安装的 Cursor CLI（如 `%LOCALAPPDATA%\cursor-agent\agent.cmd`）：
//! - Windows 下自动解析到底层 `versions/<latest>/node.exe + index.js`，绕开 `cmd -> ps1` 多层转义与进程残留
//! - 首轮任务直接以 `-p --output-format stream-json --stream-partial-output` 启动，通过首条 `system.session_id`
//!   绑定持久化会话（避免 `create-chat` 子命令在某些版本下句柄不退出导致卡死）
//! - 实时解析 NDJSON 输出流（thinking / assistant text delta / tool_call / result）
//! - 收到 `result` 或取消任务时彻底清理子进程树（Windows 下通过 `taskkill /PID /T /F`）

use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, RwLock};
use std::time::{Duration, Instant};

use anyhow::{bail, Context, Result};
use async_trait::async_trait;
use serde::Serialize;
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, BufReader};
use tokio::process::Command;
use tokio_util::sync::CancellationToken;
use tracing::{debug, warn};

use crate::protocol::{EventKind, ExecMode};
use crate::runner::{AgentRunner, EventSink, RunnerHealth, TaskContext};

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct ModelOption {
    pub id: String,
    pub label: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct CursorUpdateResult {
    pub updated: bool,
    pub before_version: String,
    pub after_version: String,
    pub output: String,
}

pub struct CursorCliRunner {
    custom_path: RwLock<Option<String>>,
    api_key: RwLock<Option<String>>,
}

impl CursorCliRunner {
    pub fn new(custom_path: Option<String>, api_key: Option<String>) -> Self {
        Self {
            custom_path: RwLock::new(custom_path.filter(|s| !s.trim().is_empty())),
            api_key: RwLock::new(api_key.filter(|s| !s.trim().is_empty())),
        }
    }

    pub fn set_custom_path(&self, path: Option<String>) {
        if let Ok(mut guard) = self.custom_path.write() {
            *guard = path.filter(|s| !s.trim().is_empty());
        }
    }

    pub fn set_api_key(&self, key: Option<String>) {
        if let Ok(mut guard) = self.api_key.write() {
            *guard = key.filter(|s| !s.trim().is_empty());
        }
    }

    fn effective_api_key(&self) -> Option<String> {
        if let Ok(guard) = self.api_key.read() {
            if let Some(k) = guard.as_deref() {
                if !k.trim().is_empty() {
                    return Some(k.trim().to_string());
                }
            }
        }
        std::env::var("CURSOR_API_KEY")
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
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

    /// 拉起可见终端执行 `agent login`，引导用户在浏览器中完成一次登录授权。
    pub fn launch_login(&self) -> Result<()> {
        let Some(exe) = self.resolve_executable() else {
            bail!("未找到 Cursor Agent CLI，请先安装或在设置中指定路径");
        };
        #[cfg(target_os = "windows")]
        {
            use std::os::windows::process::CommandExt;
            const CREATE_NEW_CONSOLE: u32 = 0x0000_0010;
            let ps_cmd = if let Some((node_exe, index_js)) = resolve_direct_node_entry(&exe) {
                let n = node_exe.display().to_string().replace('\'', "''");
                let i = index_js.display().to_string().replace('\'', "''");
                format!("& '{n}' '{i}' login")
            } else {
                let e = exe.display().to_string().replace('\'', "''");
                format!("& '{e}' login")
            };
            std::process::Command::new("powershell")
                .args(["-NoProfile", "-NoExit", "-Command", &ps_cmd])
                .creation_flags(CREATE_NEW_CONSOLE)
                .spawn()
                .context("无法打开终端执行 agent login")?;
            Ok(())
        }
        #[cfg(not(target_os = "windows"))]
        {
            std::process::Command::new(&exe)
                .arg("login")
                .spawn()
                .context("无法启动 agent login")?;
            Ok(())
        }
    }

    fn build_command(&self, exe: &Path, args: &[String]) -> Command {
        #[cfg(target_os = "windows")]
        let mut cmd = {
            let ext = exe
                .extension()
                .and_then(|s| s.to_str())
                .unwrap_or("")
                .to_ascii_lowercase();
            let mut c = if (ext == "cmd" || ext == "bat" || ext == "ps1")
                && resolve_direct_node_entry(exe).is_some()
            {
                let (node_exe, index_js) = resolve_direct_node_entry(exe).unwrap();
                let mut direct = Command::new(node_exe);
                direct.arg(index_js);
                if std::env::var_os("NODE_COMPILE_CACHE").is_none() {
                    if let Ok(local) = std::env::var("LOCALAPPDATA") {
                        direct.env(
                            "NODE_COMPILE_CACHE",
                            PathBuf::from(local).join("cursor-compile-cache"),
                        );
                    }
                }
                direct
            } else if ext == "cmd" || ext == "bat" {
                let mut w = Command::new("cmd");
                w.arg("/C").arg(exe);
                w
            } else {
                Command::new(exe)
            };
            c.args(args);
            const CREATE_NO_WINDOW: u32 = 0x0800_0000;
            c.creation_flags(CREATE_NO_WINDOW);
            c
        };

        #[cfg(not(target_os = "windows"))]
        let mut cmd = {
            let mut c = Command::new(exe);
            c.args(args);
            c
        };

        if let Some(key) = self.effective_api_key() {
            cmd.env("CURSOR_API_KEY", key);
        }

        // Windows 下 Node.js 默认不读 WinINet 系统代理，自动继承系统代理以加速 API 请求与 CLI 升级下载。
        #[cfg(target_os = "windows")]
        if std::env::var_os("HTTPS_PROXY").is_none() && std::env::var_os("HTTP_PROXY").is_none() {
            if let Some(proxy) = detect_windows_system_proxy() {
                cmd.env("HTTP_PROXY", &proxy);
                cmd.env("HTTPS_PROXY", &proxy);
                cmd.env("NODE_USE_ENV_PROXY", "1");
            }
        }

        cmd
    }

    async fn run_short_command(
        &self,
        exe: &Path,
        args: &[String],
        timeout: Duration,
    ) -> Result<(bool, String, String)> {
        let mut child = self
            .build_command(exe, args)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .with_context(|| format!("无法启动 Cursor CLI: {}", exe.display()))?;

        let pid = child.id();
        let mut stdout = child.stdout.take().context("missing stdout")?;
        let mut stderr = child.stderr.take().context("missing stderr")?;

        let out_task = tokio::spawn(async move {
            let mut buf = Vec::new();
            let _ = stdout.read_to_end(&mut buf).await;
            String::from_utf8_lossy(&buf).to_string()
        });
        let err_task = tokio::spawn(async move {
            let mut buf = Vec::new();
            let _ = stderr.read_to_end(&mut buf).await;
            String::from_utf8_lossy(&buf).to_string()
        });

        let status = match tokio::time::timeout(timeout, child.wait()).await {
            Ok(Ok(s)) => s,
            Ok(Err(e)) => {
                if let Some(p) = pid {
                    kill_process_tree(p).await;
                }
                return Err(e.into());
            }
            Err(_) => {
                if let Some(p) = pid {
                    kill_process_tree(p).await;
                }
                let _ = child.kill().await;
                let out = tokio::time::timeout(Duration::from_millis(500), out_task)
                    .await
                    .ok()
                    .and_then(|r| r.ok())
                    .unwrap_or_default();
                let err = tokio::time::timeout(Duration::from_millis(500), err_task)
                    .await
                    .ok()
                    .and_then(|r| r.ok())
                    .unwrap_or_default();
                return Ok((false, out, err));
            }
        };

        let out = out_task.await.unwrap_or_default();
        let err = err_task.await.unwrap_or_default();
        Ok((status.success(), out, err))
    }

    /// 执行 `agent update` 自动将本机 Cursor Agent CLI 升级到最新版本，并通过回调实时报告下载进度。
    pub async fn upgrade_cli<F>(&self, on_progress: F) -> Result<CursorUpdateResult>
    where
        F: Fn(String) + Send + Sync + 'static,
    {
        let Some(exe) = self.resolve_executable() else {
            bail!("未找到 Cursor Agent CLI，无法执行升级");
        };

        let on_progress = Arc::new(on_progress);
        on_progress("正在检查 Cursor Agent CLI 新版本…".to_string());

        let before_version = self
            .run_short_command(&exe, &["--version".to_string()], Duration::from_secs(8))
            .await
            .ok()
            .filter(|(ok, _, _)| *ok)
            .map(|(_, out, _)| out.trim().to_string())
            .unwrap_or_default();

        // 清理先前中断残留的临时 .zip / .zip.sha256 文件，避免堆积并保证下载字节统计准确。
        let versions_dir = exe.parent().map(|p| p.join("versions"));
        if let Some(ref vdir) = versions_dir {
            cleanup_stale_update_zips(vdir);
        }

        let mut child = self
            .build_command(&exe, &["update".to_string()])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .context("启动 Cursor CLI 升级进程失败")?;

        let pid = child.id();
        let stdout = child.stdout.take().context("missing stdout")?;
        let stderr = child.stderr.take().context("missing stderr")?;

        let target_version = Arc::new(RwLock::new(String::new()));
        let output_lines = Arc::new(tokio::sync::Mutex::new(Vec::<String>::new()));

        let spawn_reader = |stream: Box<dyn tokio::io::AsyncRead + Unpin + Send>,
                            tv: Arc<RwLock<String>>,
                            ol: Arc<tokio::sync::Mutex<Vec<String>>>,
                            cb: Arc<F>| {
            tokio::spawn(async move {
                let mut reader = BufReader::new(stream).lines();
                while let Ok(Some(line)) = reader.next_line().await {
                    let clean = strip_ansi(&line).trim().to_string();
                    if clean.is_empty() {
                        continue;
                    }
                    if let Some(rest) = clean.strip_prefix("Latest version available:") {
                        let ver = rest.trim().to_string();
                        if !ver.is_empty() {
                            if let Ok(mut g) = tv.write() {
                                *g = ver.clone();
                            }
                            cb(format!("发现新版本 {ver}，正在下载安装包…"));
                        }
                    } else if clean.to_ascii_lowercase().contains("up to date")
                        || clean.to_ascii_lowercase().contains("already")
                    {
                        cb(clean.clone());
                    }
                    let mut guard = ol.lock().await;
                    if guard.len() < 40 {
                        guard.push(clean);
                    }
                }
            })
        };

        let out_reader = spawn_reader(
            Box::new(stdout),
            target_version.clone(),
            output_lines.clone(),
            on_progress.clone(),
        );
        let err_reader = spawn_reader(
            Box::new(stderr),
            target_version.clone(),
            output_lines.clone(),
            on_progress.clone(),
        );

        // 每秒轮询一次 versions/*.zip 体积，向界面推送实时下载 MB 进度。
        let monitor_stop = CancellationToken::new();
        let monitor_cancel = monitor_stop.clone();
        let monitor_vdir = versions_dir.clone();
        let monitor_tv = target_version.clone();
        let monitor_cb = on_progress.clone();
        let monitor_task = tokio::spawn(async move {
            let mut ticker = tokio::time::interval(Duration::from_secs(1));
            ticker.tick().await;
            let mut last_bytes = 0u64;
            loop {
                tokio::select! {
                    _ = monitor_cancel.cancelled() => break,
                    _ = ticker.tick() => {
                        if let Some(ref vdir) = monitor_vdir {
                            let bytes = current_downloading_zip_bytes(vdir);
                            if bytes > 0 && bytes != last_bytes {
                                last_bytes = bytes;
                                let mb = bytes as f64 / (1024.0 * 1024.0);
                                let ver = monitor_tv.read().ok().map(|g| g.clone()).unwrap_or_default();
                                if ver.is_empty() {
                                    monitor_cb(format!("正在下载最新版本安装包（已下载 {mb:.1} MB）…"));
                                } else {
                                    monitor_cb(format!("正在下载 {ver} 安装包（已下载 {mb:.1} MB）…"));
                                }
                            } else if bytes == 0 && last_bytes > 0 {
                                // zip 下载完并进入解压替换阶段
                                monitor_cb("下载完成，正在校验并解压安装…".to_string());
                                last_bytes = 0;
                            }
                        }
                    }
                }
            }
        });

        // 给完整安装包下载解压留足 10 分钟超时。
        let wait_res = tokio::time::timeout(Duration::from_secs(600), child.wait()).await;
        monitor_stop.cancel();
        let _ = monitor_task.await;

        let ok = match wait_res {
            Ok(Ok(status)) => status.success(),
            Ok(Err(e)) => {
                if let Some(p) = pid {
                    kill_process_tree(p).await;
                }
                bail!("等待升级进程异常: {e}");
            }
            Err(_) => {
                if let Some(p) = pid {
                    kill_process_tree(p).await;
                }
                let _ = child.kill().await;
                if let Some(ref vdir) = versions_dir {
                    cleanup_stale_update_zips(vdir);
                }
                bail!("下载安装包超时（已超过 10 分钟），请检查代理或网络后重试");
            }
        };

        let _ = tokio::time::timeout(Duration::from_secs(2), out_reader).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), err_reader).await;

        let summary = output_lines.lock().await.join("\n");

        let after_version = self
            .run_short_command(&exe, &["--version".to_string()], Duration::from_secs(8))
            .await
            .ok()
            .filter(|(vok, _, _)| *vok)
            .map(|(_, out, _)| out.trim().to_string())
            .unwrap_or_else(|| before_version.clone());

        let updated = !after_version.is_empty() && after_version != before_version;
        if !ok && !updated {
            let reason = if summary.is_empty() {
                "Cursor Agent CLI 升级失败，请检查网络连接后重试".to_string()
            } else {
                truncate_chars(&summary, 320)
            };
            bail!("{reason}");
        }

        Ok(CursorUpdateResult {
            updated,
            before_version,
            after_version,
            output: truncate_chars(&summary, 400),
        })
    }

    /// 拉取本机 Cursor 账号可用的完整模型清单（带可读名称与 ID）。
    pub async fn list_model_options(&self) -> Vec<ModelOption> {
        let mut fallback = vec![ModelOption {
            id: "auto".into(),
            label: "Auto（自动路由）".into(),
        }];
        let Some(exe) = self.resolve_executable() else {
            return fallback;
        };
        let Ok((true, text, _)) = self
            .run_short_command(&exe, &["--list-models".to_string()], Duration::from_secs(12))
            .await
        else {
            return fallback;
        };
        let parsed = parse_models_output(&text);
        if parsed.is_empty() {
            fallback
        } else {
            if !parsed.iter().any(|m| m.id == "auto") {
                fallback.extend(parsed);
                fallback
            } else {
                parsed
            }
        }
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

        let ver = match self
            .run_short_command(&exe, &["--version".to_string()], Duration::from_secs(8))
            .await
        {
            Ok((true, out, _)) => out.trim().to_string(),
            Ok((false, _, err)) => {
                return RunnerHealth {
                    engine: "cursor".into(),
                    available: false,
                    executable: exe.display().to_string(),
                    version: String::new(),
                    message: format!("执行 --version 失败: {}", err.trim()),
                };
            }
            Err(e) => {
                return RunnerHealth {
                    engine: "cursor".into(),
                    available: false,
                    executable: exe.display().to_string(),
                    version: String::new(),
                    message: format!("无法启动 Cursor CLI: {e}"),
                };
            }
        };

        // 如果未设置 API Key，进一步通过 `whoami` 确认本机 CLI 已登录，避免执行时才报未认证。
        if self.effective_api_key().is_none() {
            if let Ok((_, out, err)) = self
                .run_short_command(&exe, &["whoami".to_string()], Duration::from_secs(8))
                .await
            {
                let combined = format!("{out}\n{err}").to_ascii_lowercase();
                if combined.contains("not logged in")
                    || combined.contains("authentication required")
                {
                    return RunnerHealth {
                        engine: "cursor".into(),
                        available: false,
                        executable: exe.display().to_string(),
                        version: ver,
                        message: "Cursor CLI 已安装但尚未登录，请点击「登录 Cursor」或在设置中填写 API Key".into(),
                    };
                }
            }
        }

        RunnerHealth {
            engine: "cursor".into(),
            available: true,
            executable: exe.display().to_string(),
            version: ver,
            message: "Cursor Agent CLI 已登录就绪".into(),
        }
    }

    async fn list_models(&self) -> Vec<String> {
        self.list_model_options()
            .await
            .into_iter()
            .map(|m| m.id)
            .collect()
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
        let chat_id = ctx.payload.engine_chat_id.trim().to_string();

        let mut args = vec![
            "-p".to_string(),
            "--output-format".to_string(),
            "stream-json".to_string(),
            "--stream-partial-output".to_string(),
            "--trust".to_string(),
            "--workspace".to_string(),
            ctx.resolved_cwd.display().to_string(),
        ];

        // 仅在已有历史 Cursor chat_id 时传 --resume；首轮由 CLI 自动创建并通过 system.session_id 回报。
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

        let mut child = self
            .build_command(&exe, &args)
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
                                    // 收到终态事件后立刻退出读取循环，防止 CLI 残留句柄挂死任务。
                                    break;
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

        let exit_status = if emitted_terminal {
            match tokio::time::timeout(Duration::from_secs(2), child.wait()).await {
                Ok(Ok(s)) => Some(s),
                _ => {
                    if let Some(p) = pid {
                        kill_process_tree(p).await;
                    }
                    let _ = child.kill().await;
                    None
                }
            }
        } else {
            Some(child.wait().await?)
        };

        let stderr_text = tokio::time::timeout(Duration::from_secs(1), stderr_task)
            .await
            .ok()
            .and_then(|r| r.ok())
            .unwrap_or_default();

        if !emitted_terminal {
            let ok = exit_status.is_some_and(|s| s.success());
            if ok {
                sink.emit(&session_id, &task_id, EventKind::TaskDone, json!({}))
                    .await;
            } else {
                let code = exit_status.and_then(|s| s.code());
                let msg = if stderr_text.trim().is_empty() {
                    format!("Cursor Agent 异常退出（code={code:?}）")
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

/// 在 Windows 上直接解析 `agent.cmd` 旁边的 `versions/<latest>/node.exe + index.js`，
/// 避免 `cmd.exe -> powershell.exe -> node.exe` 多层包装导致的中文/引号转义问题与进程残留。
#[cfg(target_os = "windows")]
fn resolve_direct_node_entry(exe: &Path) -> Option<(PathBuf, PathBuf)> {
    let dir = exe.parent()?;
    let direct_node = dir.join("node.exe");
    let direct_idx = dir.join("index.js");
    if direct_node.is_file() && direct_idx.is_file() {
        return Some((direct_node, direct_idx));
    }

    let versions_dir = dir.join("versions");
    let entries = std::fs::read_dir(&versions_dir).ok()?;
    let mut best: Option<((u32, u32, u32), PathBuf, PathBuf)> = None;

    for entry in entries.flatten() {
        let p = entry.path();
        if !p.is_dir() {
            continue;
        }
        let Some(name) = p.file_name().and_then(|s| s.to_str()) else {
            continue;
        };
        let Some(ver_key) = parse_version_dir_name(name) else {
            continue;
        };
        let node = p.join("node.exe");
        let idx = p.join("index.js");
        if node.is_file() && idx.is_file() {
            if best.as_ref().is_none_or(|(k, _, _)| ver_key > *k) {
                best = Some((ver_key, node, idx));
            }
        }
    }

    best.map(|(_, node, idx)| (node, idx))
}

#[cfg(target_os = "windows")]
fn detect_windows_system_proxy() -> Option<String> {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    const KEY: &str = r"HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings";

    let enabled_out = std::process::Command::new("reg")
        .args(["query", KEY, "/v", "ProxyEnable"])
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .ok()?;
    let enabled_str = String::from_utf8_lossy(&enabled_out.stdout);
    if !enabled_str.contains("0x1") {
        return None;
    }

    let server_out = std::process::Command::new("reg")
        .args(["query", KEY, "/v", "ProxyServer"])
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .ok()?;
    let server_str = String::from_utf8_lossy(&server_out.stdout);
    parse_wininet_proxy_server(&server_str)
}

#[cfg(any(target_os = "windows", test))]
fn parse_wininet_proxy_server(reg_output: &str) -> Option<String> {
    let raw = reg_output
        .lines()
        .find_map(|line| {
            let trimmed = line.trim();
            if trimmed.starts_with("ProxyServer") {
                trimmed.split_whitespace().last().map(str::to_string)
            } else {
                None
            }
        })?;
    if raw.is_empty() {
        return None;
    }
    // 兼容 "127.0.0.1:7897" 与 "http=127.0.0.1:8080;https=127.0.0.1:7897"（优先 https=）
    let chosen = if raw.contains('=') {
        raw.split(';')
            .find_map(|part| part.strip_prefix("https="))
            .or_else(|| raw.split(';').find_map(|part| part.strip_prefix("http=")))
            .unwrap_or(&raw)
    } else {
        raw.as_str()
    };
    if chosen.starts_with("http://") || chosen.starts_with("https://") || chosen.starts_with("socks") {
        Some(chosen.to_string())
    } else {
        Some(format!("http://{chosen}"))
    }
}

fn cleanup_stale_update_zips(versions_dir: &Path) {
    let Ok(entries) = std::fs::read_dir(versions_dir) else {
        return;
    };
    for entry in entries.flatten() {
        let p = entry.path();
        if !p.is_file() {
            continue;
        }
        let name = p.file_name().and_then(|s| s.to_str()).unwrap_or("");
        if name.ends_with(".zip") || name.ends_with(".zip.sha256") {
            let _ = std::fs::remove_file(p);
        }
    }
}

fn current_downloading_zip_bytes(versions_dir: &Path) -> u64 {
    let Ok(entries) = std::fs::read_dir(versions_dir) else {
        return 0;
    };
    let mut max_bytes = 0u64;
    for entry in entries.flatten() {
        let p = entry.path();
        if !p.is_file() {
            continue;
        }
        let name = p.file_name().and_then(|s| s.to_str()).unwrap_or("");
        if name.ends_with(".zip") {
            if let Ok(meta) = p.metadata() {
                max_bytes = max_bytes.max(meta.len());
            }
        }
    }
    max_bytes
}

#[cfg(target_os = "windows")]
fn parse_version_dir_name(name: &str) -> Option<(u32, u32, u32)> {
    let date_part = name.split('-').next()?;
    let mut parts = date_part.split('.');
    let y = parts.next()?.parse::<u32>().ok()?;
    let m = parts.next()?.parse::<u32>().ok()?;
    let d = parts.next()?.parse::<u32>().ok()?;
    if parts.next().is_some() {
        return None;
    }
    Some((y, m, d))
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

/// 剥离 ANSI CSI 转义码（如 `\x1b[2K\x1b[G`）。
fn strip_ansi(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut chars = input.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\x1b' {
            if chars.peek() == Some(&'[') {
                chars.next();
                while let Some(n) = chars.next() {
                    if ('@'..='~').contains(&n) {
                        break;
                    }
                }
                continue;
            }
        }
        out.push(c);
    }
    out
}

/// 解析 `agent --list-models` 输出（兼容 ANSI 控制符、超长 ID 紧接 `- ` 及折行说明）。
fn parse_models_output(raw: &str) -> Vec<ModelOption> {
    let cleaned = strip_ansi(raw);
    let mut models: Vec<ModelOption> = Vec::new();

    for raw_line in cleaned.lines() {
        // 续行（如换行后的 `ZDR)`）以多个空格开头，直接拼接到上一条 label 末尾
        if raw_line.starts_with("  ") {
            let cont = raw_line.trim().replace('\u{200b}', "");
            if !cont.is_empty() {
                if let Some(last) = models.last_mut() {
                    last.label.push(' ');
                    last.label.push_str(&cont);
                }
            }
            continue;
        }

        let trimmed = raw_line.trim().replace('\u{200b}', "");
        if trimmed.is_empty()
            || trimmed.starts_with("Available")
            || trimmed.starts_with("Loading")
            || trimmed.starts_with("Tip:")
            || trimmed.starts_with('-')
        {
            continue;
        }

        // 支持标准 `"id - Label"` 以及超长 ID 时的 `"id- Label"`
        let (id_part, label_part) = if let Some((l, r)) = trimmed.split_once(" - ") {
            (l.trim(), r.trim())
        } else if let Some((l, r)) = trimmed.split_once("- ") {
            (l.trim(), r.trim())
        } else {
            continue;
        };

        if id_part.is_empty()
            || !id_part
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '.' || c == '_')
        {
            continue;
        }
        if models.iter().any(|m| m.id == id_part) {
            continue;
        }
        let label = if id_part == "auto" {
            "Auto（自动路由）".to_string()
        } else if label_part.is_empty() {
            id_part.to_string()
        } else {
            label_part.to_string()
        };
        models.push(ModelOption {
            id: id_part.to_string(),
            label,
        });
    }

    models
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_cursor_list_models_with_ansi_and_wrapping() {
        let sample = concat!(
            "\x1b[2K\x1b[GLoading models…\n",
            "\x1b[2K\x1b[1A\x1b[2K\x1b[GAvailable models\n\n",
            "auto - Auto  (current, default)\n",
            "composer-2.5 - Composer 2.5\n",
            "grok-4.7-low-fast - Grok 4.7 Low Fast\u{200b}\u{200b}\n",
            "claude-fable-5-1-thinking-xhigh- Claude Fable 5.1 1M Extra High Thinking (NO\n",
            "                               ZDR)\n\n",
            "Tip: use --model <id> to switch.\n"
        );

        let list = parse_models_output(sample);
        assert_eq!(list.len(), 4);
        assert_eq!(list[0].id, "auto");
        assert_eq!(list[1].id, "composer-2.5");
        assert_eq!(list[1].label, "Composer 2.5");
        assert_eq!(list[2].label, "Grok 4.7 Low Fast");
        assert_eq!(list[3].id, "claude-fable-5-1-thinking-xhigh");
        assert_eq!(
            list[3].label,
            "Claude Fable 5.1 1M Extra High Thinking (NO ZDR)"
        );
    }

    #[test]
    fn parses_wininet_proxy_reg_output() {
        let simple = "\nHKEY_CURRENT_USER\\...\n    ProxyServer    REG_SZ    127.0.0.1:7897\n";
        assert_eq!(
            parse_wininet_proxy_server(simple).as_deref(),
            Some("http://127.0.0.1:7897")
        );
        let multi = "    ProxyServer    REG_SZ    http=127.0.0.1:8080;https=127.0.0.1:7897\n";
        assert_eq!(
            parse_wininet_proxy_server(multi).as_deref(),
            Some("http://127.0.0.1:7897")
        );
    }
}
