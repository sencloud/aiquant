//! Cursor Agent CLI 执行策略（`AgentRunner` 的主力实现）。
//!
//! 直接调度本机安装的 Cursor CLI（如 `%LOCALAPPDATA%\cursor-agent\agent.cmd`）：
//! - Windows 下自动解析到底层 `versions/<latest>/node.exe + index.js`，绕开 `cmd -> ps1` 多层转义与进程残留
//! - 首轮任务直接以 `-p --output-format stream-json --stream-partial-output` 启动，通过首条 `system.session_id`
//!   绑定持久化会话（避免 `create-chat` 子命令在某些版本下句柄不退出导致卡死）
//! - 实时解析 NDJSON 输出流（thinking / assistant text delta / tool_call / result）
//! - 收到 `result` 或取消任务时彻底清理子进程树（Windows 下通过 `taskkill /PID /T /F`）

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, RwLock};
use std::time::{Duration, Instant, SystemTime};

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
    pub up_to_date: bool,
    pub before_version: String,
    pub after_version: String,
    pub output: String,
}

pub(crate) fn validate_cli_path(input: &str) -> Result<PathBuf> {
    let path = PathBuf::from(input.trim());
    if !path.is_absolute() || !path.is_file() {
        bail!("请填写现有 Cursor CLI 文件的绝对路径，或留空使用自动探测");
    }
    #[cfg(windows)]
    if !matches!(
        path.extension()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_ascii_lowercase()
            .as_str(),
        "exe" | "cmd" | "bat" | "ps1"
    ) {
        bail!("Cursor CLI 入口应为 .exe、.cmd、.bat 或 .ps1 文件");
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if path.metadata()?.permissions().mode() & 0o111 == 0 {
            bail!("Cursor CLI 文件没有执行权限");
        }
    }
    Ok(path)
}

fn authenticated(ok: bool, out: &str, err: &str) -> bool {
    if !ok {
        return false;
    }
    let text = strip_ansi(&format!("{out}\n{err}")).to_ascii_lowercase();
    if [
        "not logged in",
        "not authenticated",
        "authentication required",
        "unauthorized",
        "authentication failed",
        "invalid api key",
        "expired",
        "error:",
    ]
    .iter()
    .any(|&s| text.contains(s))
    {
        return false;
    }
    text.lines().any(|line| {
        let line =
            line.trim_start_matches(|c: char| c.is_whitespace() || matches!(c, '✓' | '✔' | '✅'));
        [
            "logged in as ",
            "logged in via ",
            "authenticated as ",
            "authenticated via ",
            "authenticated using ",
            "authenticated with ",
            "logged in with ",
        ]
        .iter()
        .any(|&prefix| {
            line.strip_prefix(prefix)
                .is_some_and(|id| !id.trim().is_empty())
        })
    })
}

fn numeric_version(s: &str) -> Option<[u32; 3]> {
    let mut parts = s.strip_prefix('v').unwrap_or(s).split('.');
    let version = [
        parts.next()?.parse().ok()?,
        parts.next()?.parse().ok()?,
        parts.next()?.parse().ok()?,
    ];
    parts.next().is_none().then_some(version)
}

fn parse_cli_version(ok: bool, out: &str, err: &str) -> Result<String> {
    if !ok {
        bail!("--version 命令执行失败");
    }
    let text = strip_ansi(if out.trim().is_empty() { err } else { out });
    for line in text.lines().map(str::trim) {
        let version = [
            "Cursor Agent CLI ",
            "Cursor Agent ",
            "cursor-agent ",
            "agent ",
        ]
        .iter()
        .find_map(|&p| line.strip_prefix(p))
        .unwrap_or(line)
        .trim();
        if parse_version_dir_name(version).is_some() || numeric_version(version).is_some() {
            return Ok(version.to_string());
        }
    }
    bail!("--version 没有返回有效版本号")
}

fn verify_update(
    before: String,
    after: String,
    target: &str,
    summary: &str,
) -> Result<CursorUpdateResult> {
    if !target.is_empty() && after != target {
        bail!("目标版本 {target} 尚未生效，当前版本为 {after}，请稍后重新检测");
    }
    let updated = before != after;
    if updated {
        let newer = match (
            parse_version_dir_name(&before),
            parse_version_dir_name(&after),
        ) {
            (Some(old), Some(new)) => new > old || (new == old && after == target),
            _ => numeric_version(&before)
                .zip(numeric_version(&after))
                .is_some_and(|(old, new)| new > old),
        };
        if !newer {
            bail!("版本从 {before} 变为 {after}，无法确认已升级");
        }
    }
    let up_to_date = !updated
        && summary.lines().any(|line| {
            let lower = line.to_ascii_lowercase();
            lower.contains("already up to date")
                || lower.contains("already up-to-date")
                || lower.contains("already on the latest version")
        });
    Ok(CursorUpdateResult {
        updated,
        up_to_date,
        before_version: before,
        after_version: after,
        output: truncate_chars(summary, 400),
    })
}

pub struct CursorCliRunner {
    custom_path: RwLock<Option<String>>,
    api_key: RwLock<Option<String>>,
    upgrade_lock: tokio::sync::Mutex<()>,
}

impl CursorCliRunner {
    pub fn new(custom_path: Option<String>, api_key: Option<String>) -> Self {
        Self {
            custom_path: RwLock::new(custom_path.filter(|s| !s.trim().is_empty())),
            api_key: RwLock::new(api_key.filter(|s| !s.trim().is_empty())),
            upgrade_lock: tokio::sync::Mutex::new(()),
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
        if let Some(p) = self.custom_path.read().ok()?.as_deref() {
            // 显式指定的入口失效时，不要悄悄改用另一个安装或账号。
            return validate_cli_path(p).ok();
        }

        #[cfg(target_os = "windows")]
        {
            if let Ok(local_app_data) = std::env::var("LOCALAPPDATA") {
                for name in [
                    "agent.cmd",
                    "cursor-agent.cmd",
                    "agent.exe",
                    "cursor-agent.exe",
                    "agent.ps1",
                    "cursor-agent.ps1",
                ] {
                    let cand = PathBuf::from(&local_app_data)
                        .join("cursor-agent")
                        .join(name);
                    if validate_cli_path(&cand.to_string_lossy()).is_ok() {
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
                    if validate_cli_path(&cand.to_string_lossy()).is_ok() {
                        return Some(cand);
                    }
                }
            }
        }

        // 兜底检查 PATH
        for name in ["cursor-agent", "agent"] {
            if let Some(found) =
                find_in_path(name).filter(|p| validate_cli_path(&p.to_string_lossy()).is_ok())
            {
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
            // 有待激活的 .new 时，先让官方启动器在版本检查阶段完成替换。
            let promote = args.first().is_some_and(|s| s == "--version") && has_staged_update(exe);
            let mut c = if let Some((node_exe, index_js)) =
                resolve_direct_node_entry(exe).filter(|_| !promote)
            {
                let mut direct = Command::new(node_exe);
                direct.arg(index_js);
                if let Some(name) = exe.file_name() {
                    direct.env("CURSOR_INVOKED_AS", name);
                }
                if std::env::var_os("NODE_COMPILE_CACHE").is_none() {
                    if let Ok(local) = std::env::var("LOCALAPPDATA") {
                        direct.env(
                            "NODE_COMPILE_CACHE",
                            PathBuf::from(local).join("cursor-compile-cache"),
                        );
                    }
                }
                direct
            } else if ext == "ps1" {
                let mut w = Command::new("powershell");
                w.args(["-NoProfile", "-File"]).arg(exe);
                w
            } else {
                // Rust 在 Windows 上会为 .cmd / .bat 处理 cmd.exe 及参数转义。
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
            #[cfg(unix)]
            c.process_group(0);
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

        cmd.kill_on_drop(true);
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

        let mut stdout = child.stdout.take().context("missing stdout")?;
        let mut stderr = child.stderr.take().context("missing stderr")?;

        let (mut out, mut err) = (Vec::new(), Vec::new());
        // 超时覆盖管道读取：包装脚本退出后，子进程可能仍持有 stdout / stderr。
        let status = match tokio::time::timeout(timeout, async {
            tokio::try_join!(
                child.wait(),
                stdout.read_to_end(&mut out),
                stderr.read_to_end(&mut err)
            )
        })
        .await
        {
            Ok(Ok((s, _, _))) => s,
            Ok(Err(e)) => {
                if let Some(p) = child.id() {
                    kill_process_tree(p).await;
                }
                return Err(e.into());
            }
            Err(_) => {
                if let Some(p) = child.id() {
                    kill_process_tree(p).await;
                }
                let _ = child.kill().await;
                bail!("Cursor CLI 检测超时（{} 秒）", timeout.as_secs());
            }
        };

        Ok((
            status.success(),
            String::from_utf8_lossy(&out).into_owned(),
            String::from_utf8_lossy(&err).into_owned(),
        ))
    }

    async fn read_version(&self, exe: &Path) -> Result<String> {
        #[cfg(windows)]
        if has_staged_update(exe) {
            // 先让官方包装器激活暂存版本，再按任务实际入口复查，避免同日构建选择不一致。
            self.query_version(exe).await?;
            if has_staged_update(exe) {
                bail!("Cursor CLI 暂存更新尚未生效，请稍后重新检测");
            }
        }
        self.query_version(exe).await
    }

    async fn query_version(&self, exe: &Path) -> Result<String> {
        let (ok, out, err) = self
            .run_short_command(exe, &["--version".into()], Duration::from_secs(12))
            .await?;
        parse_cli_version(ok, &out, &err)
    }

    /// 执行 `agent update` 自动将本机 Cursor Agent CLI 升级到最新版本，并通过回调实时报告下载进度。
    pub async fn upgrade_cli<F>(&self, on_progress: F) -> Result<CursorUpdateResult>
    where
        F: Fn(String) + Send + Sync + 'static,
    {
        let _upgrade = self.upgrade_lock.try_lock().context("已有升级正在进行")?;
        let Some(exe) = self.resolve_executable() else {
            bail!("未找到 Cursor Agent CLI，无法执行升级");
        };

        let on_progress = Arc::new(on_progress);
        on_progress("正在检查 Cursor Agent CLI 新版本…".to_string());

        let before_version = self
            .read_version(&exe)
            .await
            .map_err(|e| anyhow::anyhow!("无法确认升级前版本：{e}"))?;
        // 更新包由 CLI 自行管理。桌面端只读观察官方目录，不清理任何文件。
        let versions_dir = official_versions_dir(&exe);
        let started_at = SystemTime::now();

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
                            let bytes = current_downloading_zip_bytes(vdir, started_at);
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
                bail!("下载安装包超时（已超过 10 分钟），请检查代理或网络后重试");
            }
        };

        let _ = tokio::time::timeout(Duration::from_secs(2), out_reader).await;
        let _ = tokio::time::timeout(Duration::from_secs(2), err_reader).await;

        let summary = output_lines.lock().await.join("\n");

        if !ok {
            let reason = if summary.is_empty() {
                "Cursor Agent CLI 升级失败，请检查网络连接后重试".to_string()
            } else {
                truncate_chars(&summary, 320)
            };
            bail!("{reason}");
        }

        let after_version = self
            .read_version(&exe)
            .await
            .map_err(|e| anyhow::anyhow!("升级命令已结束，无法确认升级后版本：{e}"))?;
        let target = target_version
            .read()
            .ok()
            .map(|s| s.clone())
            .unwrap_or_default();
        verify_update(before_version, after_version, &target, &summary)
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
        let Ok((true, text, err)) = self
            .run_short_command(
                &exe,
                &["--list-models".to_string()],
                Duration::from_secs(20),
            )
            .await
        else {
            return fallback;
        };
        let mut parsed = parse_models_output(&text);
        if parsed.is_empty() {
            parsed = parse_models_output(&err);
        }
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
        let mut out = ctx.payload.prompt.clone();
        if matches!(ctx.payload.mode, ExecMode::Agent) {
            out.push_str("\n\n[手机文档交付] 如果本次生成了需要交付的文档（包括用脚本生成），请在最终答复末尾逐行列出每个实际输出文件的工作区路径，用反引号包裹。不要列入输入材料或中间文件。");
        }
        if ctx.attachment_paths.is_empty() {
            return out;
        }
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
                message: "未检测到 Cursor Agent CLI，请在设置中指定路径或先安装 cursor-agent"
                    .into(),
            };
        };

        let mut health = RunnerHealth {
            engine: "cursor".into(),
            available: false,
            executable: exe.display().to_string(),
            version: String::new(),
            message: String::new(),
        };
        health.version = match self.read_version(&exe).await {
            Ok(version) => version,
            Err(e) => {
                health.message = format!("读取 Cursor CLI 版本失败：{e}");
                return health;
            }
        };

        // 配置了 Key 也要确认认证结果；不把账号、Key 或原始 whoami 输出发往中继。
        match self
            .run_short_command(&exe, &["whoami".into()], Duration::from_secs(12))
            .await
        {
            Ok((ok, out, err)) if authenticated(ok, &out, &err) => {
                health.available = true;
                health.message = "Cursor Agent CLI 已登录就绪".into();
            }
            Ok(_) => {
                health.message =
                    "无法确认 Cursor 登录状态，请检查网络、登录或 API Key 后重新检测".into();
            }
            Err(e) => {
                health.message = format!("Cursor CLI 登录检测失败：{e}");
            }
        }
        health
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
        let task_started_at = SystemTime::now();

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

        let mut command = self.build_command(&exe, &args);
        if cancel.is_cancelled() {
            sink.emit(
                &session_id,
                &task_id,
                EventKind::TaskCancelled,
                json!({"reason":"启动前已停止"}),
            )
            .await;
            return Ok(());
        }
        let mut child = command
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
        let mut text = ReplyStream::default();
        let mut last_flush = Instant::now();
        let mut result = None;
        let mut writes = std::collections::HashMap::new();
        let mut written_paths: Vec<String> = Vec::new();

        let flush_interval = Duration::from_millis(50);

        loop {
            let line = tokio::select! {
                biased;
                _ = cancel.cancelled() => break,
                line = lines.next_line() => line,
            };
            let line = match line {
                Ok(Some(line)) => line,
                Ok(None) => break,
                Err(e) => {
                    warn!("read cursor stdout error: {e}");
                    result = Some((true, format!("读取 Cursor 输出失败: {e}"), 0));
                    break;
                }
            };
            if line.trim().is_empty() {
                continue;
            }
            for event in stream_events(line.trim()) {
                match event {
                    ParsedStreamEvent::SessionId(sid) => {
                        sink.on_session_bound(&session_id, &sid).await;
                    }
                    ParsedStreamEvent::TextDelta(delta) => {
                        text.delta(&delta);
                        if last_flush.elapsed() >= flush_interval || text.pending.len() >= 120 {
                            flush_pending(&mut text.pending, &sink, &session_id, &task_id).await;
                            last_flush = Instant::now();
                        }
                    }
                    ParsedStreamEvent::TextSnapshot(full) => {
                        if text.snapshot(&full) {
                            sink.emit(
                                &session_id,
                                &task_id,
                                EventKind::TextDelta,
                                json!({"replace":true,"text":text.body}),
                            )
                            .await;
                        }
                        flush_pending(&mut text.pending, &sink, &session_id, &task_id).await;
                    }
                    ParsedStreamEvent::Thinking(thought) => {
                        sink.emit(
                            &session_id,
                            &task_id,
                            EventKind::Thinking,
                            json!({ "text": thought }),
                        )
                        .await;
                    }
                    ParsedStreamEvent::ToolStart {
                        call_id,
                        name,
                        detail,
                        written_path,
                    } => {
                        flush_pending(&mut text.pending, &sink, &session_id, &task_id).await;
                        text.segment = None;
                        if let Some(wp) = written_path {
                            writes.insert(call_id.clone(), wp);
                        }
                        sink.emit(
                            &session_id,
                            &task_id,
                            EventKind::ToolStart,
                            json!({ "call_id": call_id, "name": name, "detail": detail }),
                        )
                        .await;
                    }
                    ParsedStreamEvent::ToolEnd {
                        call_id,
                        name,
                        ok,
                        summary,
                        written_path,
                    } => {
                        let started = writes.remove(&call_id);
                        if ok {
                            written_paths.extend(written_path.or(started));
                        }
                        sink.emit(
                                        &session_id,
                                        &task_id,
                                        EventKind::ToolEnd,
                                        json!({ "call_id": call_id, "name": name, "ok": ok, "summary": summary }),
                                    ).await;
                    }
                    ParsedStreamEvent::Result {
                        is_error,
                        result_text,
                        duration_ms,
                    } => {
                        result = Some((is_error, result_text, duration_ms));
                    }
                    ParsedStreamEvent::RawFallback(text) => {
                        debug!("cursor raw line: {text}");
                    }
                }
            }
            if result.is_some() {
                break;
            }
        }

        // stdout EOF 并不保证进程已退出。所有路径均可取消，并在上传前回收 CLI。
        let grace = if result.is_some() { 2 } else { 10 };
        let status = tokio::select! {
            biased;
            _ = cancel.cancelled() => None,
            wait = tokio::time::timeout(Duration::from_secs(grace), child.wait()) => wait.ok().and_then(Result::ok),
        };
        if status.is_none() {
            if let Some(pid) = pid {
                kill_process_tree(pid).await;
            }
            let _ = tokio::time::timeout(Duration::from_secs(3), child.kill()).await;
        }
        let mut stderr_task = stderr_task;
        let stderr = tokio::time::timeout(Duration::from_secs(1), &mut stderr_task)
            .await
            .ok()
            .and_then(Result::ok)
            .unwrap_or_default();
        stderr_task.abort();
        let (failed, message, duration_ms) = result.unwrap_or_else(|| {
            let failed = !status.is_some_and(|s| s.success());
            let message = if failed && stderr.trim().is_empty() {
                format!("Cursor 未正常退出（状态：{status:?}）")
            } else if failed {
                stderr
            } else {
                String::new()
            };
            (failed, message, 0)
        });
        if !failed && !message.is_empty() && !text.body.ends_with(&message) {
            if let Some(tail) = message.strip_prefix(&text.body) {
                text.body.push_str(tail);
                text.pending.push_str(tail);
            } else if text
                .segment
                .is_some_and(|start| message.starts_with(&text.body[start..]))
            {
                text.snapshot(&message);
            }
        }
        flush_pending(&mut text.pending, &sink, &session_id, &task_id).await;
        if !failed && !cancel.is_cancelled() {
            let artifacts = collect_generated_artifacts(
                &ctx.resolved_cwd,
                task_started_at,
                &written_paths,
                &format!("{message}\n{}", text.body),
            );
            for path in artifacts {
                tokio::select! {
                    biased;
                    _ = cancel.cancelled() => break,
                    _ = sink.on_artifact_file(&session_id, &task_id, &path) => {}
                }
            }
        }
        let (kind, data) = if cancel.is_cancelled() {
            (EventKind::TaskCancelled, json!({"reason":"已停止"}))
        } else if failed {
            (
                EventKind::TaskError,
                json!({"message":message,"duration_ms":duration_ms}),
            )
        } else {
            (EventKind::TaskDone, json!({"duration_ms":duration_ms}))
        };
        sink.emit(&session_id, &task_id, kind, data).await;
        Ok(())
    }
}

/// 在 Windows 上直接解析 `agent.cmd` 旁边的 `versions/<latest>/node.exe + index.js`，
/// 避免 `cmd.exe -> powershell.exe -> node.exe` 多层包装导致的中文/引号转义问题与进程残留。
#[cfg(target_os = "windows")]
fn resolve_direct_node_entry(exe: &Path) -> Option<(PathBuf, PathBuf)> {
    latest_node_entry(&official_versions_dir(exe)?)
}

fn official_versions_dir(exe: &Path) -> Option<PathBuf> {
    // 仅对官方安装目录下的标准启动器走直连优化。自定义脚本可能有自己的初始化逻辑。
    if !cfg!(windows)
        || !matches!(
            exe.file_name()?.to_str()?.to_ascii_lowercase().as_str(),
            "agent.cmd" | "cursor-agent.cmd" | "agent.ps1" | "cursor-agent.ps1"
        )
    {
        return None;
    }
    let install = PathBuf::from(std::env::var_os("LOCALAPPDATA")?).join("cursor-agent");
    if !exe
        .parent()?
        .to_str()?
        .eq_ignore_ascii_case(install.to_str()?)
    {
        return None;
    }
    Some(install.join("versions"))
}

#[cfg(windows)]
fn has_staged_update(exe: &Path) -> bool {
    let Some(dir) = official_versions_dir(exe) else {
        return false;
    };
    dir.join("promote-staged.cmd").is_file()
        && std::fs::read_dir(dir).is_ok_and(|mut entries| {
            entries.any(|entry| {
                entry.is_ok_and(|e| {
                    let name = e.file_name();
                    let name = name.to_string_lossy();
                    name.ends_with(".new")
                        || (name == "pending-launchers"
                            && std::fs::read_dir(e.path())
                                .is_ok_and(|mut files| files.next().is_some()))
                })
            })
        })
}

#[cfg(any(windows, test))]
fn latest_node_entry(versions: &Path) -> Option<(PathBuf, PathBuf)> {
    std::fs::read_dir(versions)
        .ok()?
        .flatten()
        .filter_map(|entry| {
            let path = entry.path();
            let version = parse_version_dir_name(path.file_name()?.to_str()?)?;
            let node = path.join("node.exe");
            let index = path.join("index.js");
            if !node.is_file() || !index.is_file() {
                return None;
            }
            // 旧格式没有时分秒，同日按安装时间，再按路径打破平局，避免受枚举顺序影响。
            let installed = entry.metadata().ok().and_then(|m| m.modified().ok());
            Some((version, installed, node, index))
        })
        .max()
        .map(|(_, _, node, index)| (node, index))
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
    let raw = reg_output.lines().find_map(|line| {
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
    if chosen.starts_with("http://")
        || chosen.starts_with("https://")
        || chosen.starts_with("socks")
    {
        Some(chosen.to_string())
    } else {
        Some(format!("http://{chosen}"))
    }
}

fn current_downloading_zip_bytes(versions_dir: &Path, started_at: SystemTime) -> u64 {
    let Ok(entries) = std::fs::read_dir(versions_dir) else {
        return 0;
    };
    let mut max_bytes = 0u64;
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(stem) = name.to_str().and_then(|s| s.strip_suffix(".zip")) else {
            continue;
        };
        if stem.starts_with("cursor-agent") || parse_version_dir_name(stem).is_some() {
            if let Ok(meta) = entry.metadata() {
                if !meta.is_file() || !meta.modified().is_ok_and(|t| t >= started_at) {
                    continue;
                }
                max_bytes = max_bytes.max(meta.len());
            }
        }
    }
    max_bytes
}

fn parse_version_dir_name(name: &str) -> Option<chrono::NaiveDateTime> {
    // YYYY.M.D-commit 或 YYYY.M.D-HH-MM-SS-commit。排除 .new / .previous 等未激活目录。
    let (build, commit) = name.rsplit_once('-')?;
    if commit.is_empty() || !commit.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let (date, time) = build.split_once('-').unwrap_or((build, "00-00-00"));
    if date.split('.').next()?.len() != 4 || time.len() != 8 {
        return None;
    }
    let date = chrono::NaiveDate::parse_from_str(date, "%Y.%m.%d").ok()?;
    let time = chrono::NaiveTime::parse_from_str(time, "%H-%M-%S").ok()?;
    Some(date.and_time(time))
}

#[derive(Default)]
struct ReplyStream {
    body: String,
    pending: String,
    segment: Option<usize>,
}

impl ReplyStream {
    fn delta(&mut self, part: &str) {
        if self.segment.is_none() {
            if !self.body.is_empty() && !part.starts_with('\n') {
                self.body.push_str("\n\n");
                self.pending.push_str("\n\n");
            }
            self.segment = Some(self.body.len());
        }
        self.body.push_str(part);
        self.pending.push_str(part);
    }

    // 返回 true 表示已经送达的内容被修订，需要用权威快照替换整轮，而不是拼接。
    fn snapshot(&mut self, full: &str) -> bool {
        if let Some(start) = self.segment.take() {
            if let Some(tail) = full.strip_prefix(&self.body[start..]) {
                self.body.push_str(tail);
                self.pending.push_str(tail);
            } else {
                self.body.truncate(start);
                self.body.push_str(full);
                self.pending.clear();
                return true;
            }
        } else if !full.is_empty() && self.body.rsplit("\n\n").next() != Some(full) {
            self.delta(full);
            self.segment = None;
        }
        false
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
        sink.emit(
            session_id,
            task_id,
            EventKind::TextDelta,
            json!({ "text": chunk }),
        )
        .await;
    }
}

#[derive(Debug, PartialEq, Eq)]
enum ParsedStreamEvent {
    SessionId(String),
    TextDelta(String),
    TextSnapshot(String),
    Thinking(String),
    ToolStart {
        call_id: String,
        name: String,
        detail: String,
        written_path: Option<String>,
    },
    ToolEnd {
        call_id: String,
        name: String,
        ok: bool,
        summary: String,
        written_path: Option<String>,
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
    parse_event(&v, line)
}

fn stream_events(line: &str) -> Vec<ParsedStreamEvent> {
    if !line.contains("\"thinking\"") || !line.contains("\"assistant\"") {
        return vec![parse_stream_json_line(line)];
    }
    let Ok(mut v) = serde_json::from_str::<Value>(line) else {
        return vec![ParsedStreamEvent::RawFallback(line.into())];
    };
    let mut events = Vec::new();
    if v["type"] == "assistant" {
        if let Some(blocks) = v
            .pointer_mut("/message/content")
            .and_then(Value::as_array_mut)
        {
            blocks.retain(|block| {
                if block["type"] == "thinking" {
                    if let Some(t) = block["thinking"].as_str() {
                        events.push(ParsedStreamEvent::Thinking(t.into()));
                    }
                    return false;
                }
                true
            });
        }
    }
    let event = parse_event(&v, line);
    if events.is_empty() || !matches!(event, ParsedStreamEvent::RawFallback(_)) {
        events.push(event);
    }
    events
}

fn parse_event(v: &Value, line: &str) -> ParsedStreamEvent {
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
            // 带 model_call_id 的 assistant 帧是整段完成后的完整汇总，非流式增量。
            let is_snapshot = v
                .get("model_call_id")
                .and_then(Value::as_str)
                .is_some_and(|s| !s.is_empty());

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
                    return if is_snapshot {
                        ParsedStreamEvent::TextSnapshot(combined)
                    } else {
                        ParsedStreamEvent::TextDelta(combined)
                    };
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
            let (name, detail, summary, written_path) = extract_tool_info(v);
            if subtype == "completed" || subtype == "error" || subtype == "result" {
                let ok = subtype != "error"
                    && v.get("error").is_none()
                    && v.get("is_error").and_then(Value::as_bool) != Some(true);
                ParsedStreamEvent::ToolEnd {
                    call_id,
                    name,
                    ok,
                    summary,
                    written_path,
                }
            } else {
                ParsedStreamEvent::ToolStart {
                    call_id,
                    name,
                    detail,
                    written_path,
                }
            }
        }
        "result" => {
            let is_error =
                v.get("is_error").and_then(Value::as_bool).unwrap_or(false) || subtype == "error";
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

fn extract_tool_info(v: &Value) -> (String, String, String, Option<String>) {
    const META_KEYS: &[&str] = &[
        "hookAdditionalContexts",
        "toolCallId",
        "startedAtMs",
        "completedAtMs",
    ];

    if let Some(tc) = v.get("tool_call").and_then(Value::as_object) {
        // 优先找 key 以 ToolCall 结尾的对象节点，彻底避免 BTreeMap 按字母序误取 hookAdditionalContexts。
        let entry = tc
            .iter()
            .find(|(k, val)| k.ends_with("ToolCall") && val.is_object())
            .or_else(|| {
                tc.iter()
                    .find(|(k, val)| !META_KEYS.contains(&k.as_str()) && val.is_object())
            });

        if let Some((k, inner)) = entry {
            let args = inner.get("args").unwrap_or(inner);
            let raw_path = args
                .get("path")
                .or_else(|| args.get("file_path"))
                .or_else(|| args.get("target_file"))
                .or_else(|| args.get("targetFile"))
                .and_then(Value::as_str)
                .map(str::to_string);
            let detail = raw_path
                .clone()
                .or_else(|| {
                    args.get("command")
                        .or_else(|| args.get("globPattern"))
                        .or_else(|| args.get("pattern"))
                        .or_else(|| args.get("query"))
                        .or_else(|| args.get("directory"))
                        .and_then(Value::as_str)
                        .map(str::to_string)
                })
                .unwrap_or_default();
            let summary = inner
                .get("result")
                .and_then(|r| r.get("success").or_else(|| r.get("error")))
                .map(|x| truncate_chars(&x.to_string(), 160))
                .unwrap_or_else(|| detail.clone());

            let lower = k.to_ascii_lowercase();
            let is_write = lower.contains("write")
                || lower.contains("edit")
                || lower.contains("create")
                || lower.contains("strreplace");
            let written_path = if is_write { raw_path } else { None };

            return (humanize_tool_name(k), detail, summary, written_path);
        }
    }
    let name = v
        .get("name")
        .and_then(Value::as_str)
        .unwrap_or("tool")
        .to_string();
    (
        humanize_tool_name(&name),
        String::new(),
        String::new(),
        None,
    )
}

fn humanize_tool_name(raw: &str) -> String {
    let lower = raw.to_ascii_lowercase();
    if lower.contains("read") {
        "读取文件".into()
    } else if lower.contains("todowrite") {
        "更新任务清单".into()
    } else if lower.contains("write")
        || lower.contains("edit")
        || lower.contains("strreplace")
        || lower.contains("create")
    {
        "编辑文件".into()
    } else if lower.contains("shell") || lower.contains("bash") || lower.contains("terminal") {
        "运行命令".into()
    } else if lower.contains("glob") {
        "查找文件".into()
    } else if lower.contains("grep") || lower.contains("search") {
        "检索代码".into()
    } else if lower.starts_with("ls") || lower.contains("listdir") {
        "浏览目录".into()
    } else if lower.contains("mcp") {
        "调用 MCP 工具".into()
    } else {
        raw.to_string()
    }
}

/// 优先交付最终答复中明确列出的产物。输入附件、未修改的历史文件不能作为产物。
fn collect_generated_artifacts(
    cwd: &Path,
    task_started_at: SystemTime,
    written_paths: &[String],
    reply_text: &str,
) -> Vec<PathBuf> {
    let mut raw_candidates = extract_doc_paths_from_text(reply_text);
    raw_candidates.extend_from_slice(written_paths);
    let mut seen = HashSet::new();
    let mut results: Vec<PathBuf> = Vec::new();

    for raw in raw_candidates {
        let trimmed = raw
            .trim()
            .trim_matches(|c| matches!(c, '`' | '"' | '\'' | '(' | ')' | '[' | ']' | ',' | ';'));
        if trimmed.is_empty() {
            continue;
        }
        let p = PathBuf::from(trimmed);
        let full = if p.is_absolute() { p } else { cwd.join(p) };
        if !is_pushable_artifact_ext(&full) {
            continue;
        }
        let Ok(full) = full.canonicalize() else {
            continue;
        };
        if full
            .components()
            .any(|c| c.as_os_str().eq_ignore_ascii_case(".xi-inbox"))
        {
            continue;
        }
        let Ok(meta) = full.metadata() else { continue };
        if !meta.is_file() || !meta.modified().is_ok_and(|time| time >= task_started_at) {
            continue;
        }
        if seen.insert(full.clone()) {
            results.push(full);
        }
    }

    results
}

fn is_pushable_artifact_ext(path: &Path) -> bool {
    let ext = path
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    matches!(
        ext.as_str(),
        "docx"
            | "doc"
            | "pdf"
            | "xlsx"
            | "xls"
            | "pptx"
            | "ppt"
            | "md"
            | "markdown"
            | "txt"
            | "json"
            | "csv"
            | "html"
            | "htm"
            | "png"
            | "jpg"
            | "jpeg"
            | "webp"
            | "zip"
    )
}

/// 从 Agent 回复正文中提取常见文档/报告文件路径（支持含中文的 Windows/Unix 绝对路径与反引号路径）。
fn extract_doc_paths_from_text(text: &str) -> Vec<String> {
    let mut out = Vec::new();
    const EXTS: &[&str] = &[
        ".docx",
        ".doc",
        ".pdf",
        ".xlsx",
        ".xls",
        ".pptx",
        ".ppt",
        ".markdown",
        ".md",
        ".txt",
        ".csv",
        ".json",
        ".html",
        ".htm",
        ".png",
        ".jpg",
        ".jpeg",
        ".webp",
        ".zip",
    ];

    // Markdown 目标可能含空格、括号或 URL 编码。只接收本地路径。
    for (i, marker) in text.match_indices("](") {
        let link = &text[i + marker.len()..];
        let mut depth = 0usize;
        for (end, ch) in link.char_indices() {
            match ch {
                '\n' => break,
                '(' => depth += 1,
                ')' if depth == 0 => {
                    let target = link[..end].trim().trim_matches(['<', '>']);
                    if target.starts_with("file://") {
                        if let Ok(url) = reqwest::Url::parse(target) {
                            if let Ok(path) = url.to_file_path() {
                                out.push(path.display().to_string());
                            }
                        }
                    } else if !target.contains("://") {
                        out.push(target.replace("%20", " "));
                    }
                    break;
                }
                ')' => depth -= 1,
                _ => {}
            }
        }
    }

    // 1. 先扫反引号包裹的片段（Markdown 中路径最常放在 `...` 里，可含空格和中文）
    let mut rest = text;
    while let Some(start) = rest.find('`') {
        let after = &rest[start + 1..];
        let Some(end) = after.find('`') else {
            break;
        };
        let inner = after[..end].trim();
        let lower = inner.to_ascii_lowercase();
        if !inner.contains('\n') && EXTS.iter().any(|e| lower.ends_with(e)) {
            out.push(inner.to_string());
        }
        rest = &after[end + 1..];
    }

    // 2. 再按空白与中文标点切分，抓取裸露的 Windows/Unix 路径（如 D:\报告\方案.docx）
    for token in text.split(|c: char| {
        c.is_whitespace()
            || matches!(
                c,
                '`' | '"'
                    | '\''
                    | '<'
                    | '>'
                    | '（'
                    | '）'
                    | '，'
                    | '。'
                    | '；'
                    | '：'
                    | '、'
                    | '【'
                    | '】'
            )
    }) {
        let clean = token.trim_matches(|c| matches!(c, '(' | ')' | '[' | ']' | ',' | ';' | ':'));
        if clean.len() < 4 {
            continue;
        }
        let lower = clean.to_ascii_lowercase();
        if EXTS.iter().any(|e| lower.ends_with(e)) {
            out.push(clean.to_string());
        }
    }

    out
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
        let _ = tokio::time::timeout(
            Duration::from_secs(5),
            Command::new("taskkill")
                .args(["/PID", &pid.to_string(), "/T", "/F"])
                .creation_flags(CREATE_NO_WINDOW)
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .kill_on_drop(true)
                .status(),
        )
        .await;
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = Command::new("kill")
            .args(["-9", "--", &format!("-{pid}")])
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
    let cleaned = strip_ansi(raw).replace(['\u{200b}', '\u{feff}'], "");
    let mut models: Vec<ModelOption> = Vec::new();
    let mut seen = HashSet::new();
    let mut add = |models: &mut Vec<ModelOption>, id: &str, label: &str| {
        if !id.starts_with(|c: char| c.is_ascii_alphanumeric())
            || !id
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || "-._/:[]=@,".contains(c))
            || !seen.insert(id.to_string())
        {
            return false;
        }
        let label = match id {
            "auto" => "Auto（自动路由）",
            _ if label.is_empty() => id,
            _ => label,
        };
        models.push(ModelOption {
            id: id.into(),
            label: label.into(),
        });
        true
    };
    if let Ok(json) = serde_json::from_str::<Value>(&cleaned) {
        if let Some(list) = json.as_array().or_else(|| json["models"].as_array()) {
            for item in list {
                if let Some(id) = item.as_str().or_else(|| item["id"].as_str()) {
                    let label = ["label", "name", "displayName", "display_name"]
                        .iter()
                        .find_map(|&key| item[key].as_str())
                        .unwrap_or(id);
                    add(&mut models, id.trim(), label.trim());
                }
            }
        }
        return models;
    }

    let mut can_wrap = false;
    for raw_line in cleaned.lines() {
        let line = raw_line.trim();
        if line.is_empty()
            || line.starts_with("Available")
            || line.starts_with("Loading")
            || line.starts_with("Tip:")
            || line.starts_with("Warning:")
        {
            can_wrap = false;
            continue;
        }
        // 先解析有缩进的完整条目，再将剩余缩进行当作上一条的续行。
        let line = ["- ", "* ", "• ", "✓ "]
            .iter()
            .find_map(|&p| line.strip_prefix(p))
            .unwrap_or(line)
            .trim_start();
        let split = ["- ", " – ", " — ", "\t", "  "].iter().find_map(|&sep| {
            line.split_once(sep)
                .filter(|(id, _)| !id.trim().contains(char::is_whitespace))
        });
        if let Some((id, label)) = split {
            can_wrap = add(&mut models, id.trim(), label.trim());
        } else if can_wrap && raw_line.starts_with("  ") {
            if let Some(last) = models.last_mut() {
                last.label.push(' ');
                last.label.push_str(line);
            }
        } else {
            can_wrap = false;
        }
    }
    models
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn requires_success_and_positive_authentication_evidence() {
        let success = "\x1b[32m✓ Logged in as user@example.test\x1b[0m";
        assert!(authenticated(true, success, ""));
        assert!(authenticated(true, "", success));
        assert!(!authenticated(false, success, ""));
        assert!(!authenticated(true, success, "Authentication required"));
        assert!(!authenticated(true, "", ""));
        assert!(!authenticated(true, "not logged in", ""));
        assert!(!authenticated(true, "Unknown command whoami", ""));
    }

    #[test]
    fn update_needs_verified_versions_and_target() {
        let old = "2026.12.15-99da7c2";
        let new = "2026.12.15-10-11-12-a1234";
        assert!(parse_cli_version(false, old, "").is_err());
        assert!(parse_cli_version(true, "", "").is_err());
        assert!(parse_cli_version(true, "error", "1.2.3").is_err());
        assert_eq!(parse_cli_version(true, "", old).unwrap(), old);
        assert!(verify_update(old.into(), old.into(), new, "").is_err());
        assert!(verify_update(new.into(), old.into(), "", "").is_err());
        let result = verify_update(old.into(), new.into(), new, "").unwrap();
        assert!(result.updated && !result.up_to_date);
        let result = verify_update(old.into(), old.into(), "", "").unwrap();
        assert!(!result.updated && !result.up_to_date);
        assert!(
            verify_update(old.into(), old.into(), "", "Already up to date")
                .unwrap()
                .up_to_date
        );
    }

    #[test]
    fn chooses_latest_complete_build_and_preserves_unrelated_archives() {
        let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        let latest = "2026.9.8-12-11-10-aaaaaaa";
        for name in [
            latest,
            "2026.9.8-12-11-09-fffffff",
            "2026.9.8-fffffff",
            "2026.9.9-aaaaaaa.new",
            "2026.9.9-fffffff.previous",
            "2026.9.9-invalid",
        ] {
            let path = dir.join(name);
            std::fs::create_dir_all(&path).unwrap();
            std::fs::write(path.join("node.exe"), "").unwrap();
            std::fs::write(path.join("index.js"), "").unwrap();
        }
        std::fs::create_dir(dir.join("2026.9.10-aaaaaa")).unwrap();
        assert_eq!(
            latest_node_entry(&dir).unwrap().0,
            dir.join(latest).join("node.exe")
        );
        for name in ["backup.zip", "backup.zip.sha256"] {
            std::fs::write(dir.join(name), "untouched").unwrap();
        }
        assert_eq!(
            current_downloading_zip_bytes(&dir, SystemTime::UNIX_EPOCH),
            0
        );
        std::fs::write(dir.join(format!("{latest}.zip")), "abc").unwrap();
        assert_eq!(
            current_downloading_zip_bytes(&dir, SystemTime::UNIX_EPOCH),
            3
        );
        assert_eq!(
            std::fs::read_to_string(dir.join("backup.zip")).unwrap(),
            "untouched"
        );
        assert!(dir.join("backup.zip.sha256").exists());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn invalid_custom_entry_never_falls_back_to_installed_agent() {
        let path = std::env::temp_dir();
        assert!(validate_cli_path("agent.cmd").is_err());
        let runner = CursorCliRunner::new(Some(path.to_string_lossy().into_owned()), None);
        assert!(runner.resolve_executable().is_none());
        assert!(official_versions_dir(&path.join("custom.ps1")).is_none());
        assert!(official_versions_dir(&path.join("agent.exe")).is_none());
    }

    #[test]
    fn parses_indented_models_and_json_without_merging_rows() {
        let models = parse_models_output(concat!(
            "  auto - Auto\n",
            "  - provider/model:1 – Model One\n",
            "  custom[context=1m,fast=true] - Custom\n",
            "  provider/model:1 - duplicate\n",
            "  Tip: more\n",
        ));
        assert_eq!(models.len(), 3);
        assert_eq!(models[1].id, "provider/model:1");
        assert_eq!(models[1].label, "Model One");
        assert_eq!(models[2].label, "Custom");
        let json = r#"{"models":["auto",{"id":"gpt-5","displayName":"GPT 5"}]}"#;
        assert_eq!(parse_models_output(json)[1].label, "GPT 5");
    }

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

    #[test]
    fn reconciles_partial_snapshot_and_correction_without_duplicating() {
        let mut text = ReplyStream::default();
        text.delta("前半句");
        assert_eq!(std::mem::take(&mut text.pending), "前半句");
        assert!(!text.snapshot("前半句后半句"));
        assert_eq!(std::mem::take(&mut text.pending), "后半句");
        assert!(!text.snapshot("前半句后半句"));
        assert!(text.pending.is_empty());
        text.delta("错字");
        assert!(text.snapshot("修订"));
        assert_eq!(text.body, "前半句后半句\n\n修订");
        assert!(text.pending.is_empty());
        let events = stream_events(
            r#"{"type":"assistant","message":{"content":[{"type":"thinking","thinking":"分析"},{"type":"text","text":"正文"}]}}"#,
        );
        assert_eq!(
            events,
            vec![
                ParsedStreamEvent::Thinking("分析".into()),
                ParsedStreamEvent::TextDelta("正文".into())
            ]
        );
    }

    #[test]
    fn pushes_markdown_linked_outputs_once_and_skips_inbox() {
        let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        std::fs::create_dir_all(dir.join(".xi-inbox")).unwrap();
        let report = dir.join("报告 版本(1).docx");
        std::fs::write(&report, b"report").unwrap();
        std::fs::write(dir.join(".xi-inbox/input.pdf"), b"input").unwrap();
        let files = collect_generated_artifacts(
            &dir,
            SystemTime::UNIX_EPOCH,
            &[".xi-inbox/input.pdf".into()],
            "[下载](报告%20版本(1).docx)\n`报告 版本(1).docx`",
        );
        assert_eq!(files, vec![report.canonicalize().unwrap()]);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn distinguishes_streaming_delta_from_snapshot_and_skips_hook_metadata() {
        let delta_line = r#"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"前半句"}]},"timestamp_ms":1}"#;
        let snap_line = r#"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"前半句后半句"}]},"model_call_id":"mc_1","timestamp_ms":2}"#;
        assert_eq!(
            parse_stream_json_line(delta_line),
            ParsedStreamEvent::TextDelta("前半句".into())
        );
        assert_eq!(
            parse_stream_json_line(snap_line),
            ParsedStreamEvent::TextSnapshot("前半句后半句".into())
        );

        let tool_line = r#"{"type":"tool_call","subtype":"started","call_id":"c1","tool_call":{"hookAdditionalContexts":[],"shellToolCall":{"args":{"command":"git status"}},"toolCallId":"c1"}}"#;
        assert_eq!(
            parse_stream_json_line(tool_line),
            ParsedStreamEvent::ToolStart {
                call_id: "c1".into(),
                name: "运行命令".into(),
                detail: "git status".into(),
                written_path: None,
            }
        );

        let paths = extract_doc_paths_from_text(
            "已生成报告：`D:\\报告\\省公安厅架构差距分析.docx`，另附 D:\\报告\\summary.md 供查阅。",
        );
        assert!(paths
            .iter()
            .any(|p| p.ends_with("省公安厅架构差距分析.docx")));
        assert!(paths.iter().any(|p| p.ends_with("summary.md")));
    }
}
