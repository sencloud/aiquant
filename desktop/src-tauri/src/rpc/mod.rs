//! 轻量同步 RPC 调度器（Command Pattern）。
//!
//! 将来自手机的快捷操作（浏览目录 / 远程截屏 / 刷新模型 / 系统信息）封装为独立
//! Command 对象，由 `RpcDispatcher` 按方法名派发，易于扩展且受 `WorkspaceGuard` 约束。

use std::collections::HashMap;
use std::fs;
use std::io::Cursor;
use std::sync::Arc;

use anyhow::{bail, Context, Result};
use async_trait::async_trait;
use serde_json::{json, Value};

use crate::config::DesktopConfig;
use crate::runner::RunnerRegistry;
use crate::security::WorkspaceGuard;

pub struct RpcContext {
    pub config: DesktopConfig,
    pub runners: Arc<RunnerRegistry>,
    pub http: reqwest::Client,
}

#[async_trait]
pub trait RpcCommand: Send + Sync {
    fn method(&self) -> &'static str;
    async fn execute(&self, ctx: &RpcContext, params: Option<Value>) -> Result<Value>;
}

pub struct RpcDispatcher {
    commands: HashMap<String, Arc<dyn RpcCommand>>,
}

impl RpcDispatcher {
    pub fn with_defaults() -> Self {
        let mut d = Self {
            commands: HashMap::new(),
        };
        d.register(Arc::new(ListDirCommand));
        d.register(Arc::new(ListModelsCommand));
        d.register(Arc::new(ScreenshotCommand));
        d.register(Arc::new(SystemInfoCommand));
        d
    }

    pub fn register(&mut self, cmd: Arc<dyn RpcCommand>) {
        self.commands.insert(cmd.method().to_string(), cmd);
    }

    pub async fn dispatch(&self, ctx: &RpcContext, method: &str, params: Option<Value>) -> Result<Value> {
        let Some(cmd) = self.commands.get(method) else {
            bail!("不支持的 RPC 方法: {method}");
        };
        cmd.execute(ctx, params).await
    }
}

/// 浏览允许工作区内的子目录（供手机端远程切换工作目录）。
struct ListDirCommand;

#[async_trait]
impl RpcCommand for ListDirCommand {
    fn method(&self) -> &'static str {
        "list_dir"
    }

    async fn execute(&self, ctx: &RpcContext, params: Option<Value>) -> Result<Value> {
        let req_path = params
            .as_ref()
            .and_then(|v| v.get("path"))
            .and_then(Value::as_str)
            .unwrap_or("");
        let resolved = WorkspaceGuard::resolve_allowed(
            req_path,
            &ctx.config.workspaces,
            &ctx.config.default_cwd,
        )?;

        let mut dirs_out = Vec::new();
        for entry in fs::read_dir(&resolved)? {
            let Ok(entry) = entry else { continue };
            let Ok(meta) = entry.metadata() else { continue };
            if !meta.is_dir() {
                continue;
            }
            let name = entry.file_name().to_string_lossy().to_string();
            if name.starts_with('.') || name == "node_modules" || name == "target" {
                continue;
            }
            dirs_out.push(json!({
                "name": name,
                "path": entry.path().display().to_string(),
            }));
        }
        dirs_out.sort_by(|a, b| a["name"].as_str().cmp(&b["name"].as_str()));

        Ok(json!({
            "path": resolved.display().to_string(),
            "parent": resolved.parent().map(|p| p.display().to_string()),
            "entries": dirs_out,
            "workspaces": ctx.config.workspaces,
        }))
    }
}

/// 动态查询本机 Cursor CLI 可用模型列表。
struct ListModelsCommand;

#[async_trait]
impl RpcCommand for ListModelsCommand {
    fn method(&self) -> &'static str {
        "list_models"
    }

    async fn execute(&self, ctx: &RpcContext, _params: Option<Value>) -> Result<Value> {
        let runner = ctx.runners.default_runner()?;
        let models = runner.list_models().await;
        Ok(json!({ "models": models }))
    }
}

/// 截取主显示器当前画面并上传至云端中转文件接口，返回 `file_id` 供手机即时预览。
struct ScreenshotCommand;

#[async_trait]
impl RpcCommand for ScreenshotCommand {
    fn method(&self) -> &'static str {
        "screenshot"
    }

    async fn execute(&self, ctx: &RpcContext, params: Option<Value>) -> Result<Value> {
        let session_id = params
            .as_ref()
            .and_then(|v| v.get("session_id"))
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        let token = ctx
            .config
            .machine_token
            .as_deref()
            .context("未配对，缺少 machine_token")?
            .to_string();
        let upload_url = format!(
            "{}/v1/xi/desktop/files",
            ctx.config.normalized_server_url()
        );

        // xcap 是阻塞调用，放入阻塞线程池执行。
        let png_bytes: Vec<u8> = tokio::task::spawn_blocking(|| -> Result<Vec<u8>> {
            let monitors = xcap::Monitor::all().context("枚举显示器失败")?;
            let monitor = monitors
                .into_iter()
                .find(|m| m.is_primary().unwrap_or(false))
                .or_else(|| xcap::Monitor::all().ok()?.into_iter().next())
                .context("未检测到可用显示器")?;
            let img = monitor.capture_image().context("截屏失败")?;
            let mut buf = Cursor::new(Vec::new());
            image::DynamicImage::ImageRgba8(img)
                .write_to(&mut buf, image::ImageFormat::Png)
                .context("PNG 编码失败")?;
            Ok(buf.into_inner())
        })
        .await??;

        let part = reqwest::multipart::Part::bytes(png_bytes)
            .file_name("screenshot.png")
            .mime_str("image/png")?;
        let form = reqwest::multipart::Form::new()
            .text("session_id", session_id)
            .part("file", part);

        let resp = ctx
            .http
            .post(&upload_url)
            .bearer_auth(&token)
            .multipart(form)
            .send()
            .await
            .context("上传截图失败")?;
        if !resp.status().is_success() {
            let status = resp.status();
            let text = resp.text().await.unwrap_or_default();
            bail!("上传截图被拒 ({status}): {text}");
        }
        let body: Value = resp.json().await?;
        Ok(body)
    }
}

/// 返回本机基础信息。
struct SystemInfoCommand;

#[async_trait]
impl RpcCommand for SystemInfoCommand {
    fn method(&self) -> &'static str {
        "system_info"
    }

    async fn execute(&self, ctx: &RpcContext, _params: Option<Value>) -> Result<Value> {
        let health = ctx.runners.default_runner()?.health_check().await;
        Ok(json!({
            "machine_name": ctx.config.machine_name,
            "os": std::env::consts::OS,
            "arch": std::env::consts::ARCH,
            "default_cwd": ctx.config.default_cwd,
            "paused": ctx.config.paused,
            "cursor": health,
        }))
    }
}
