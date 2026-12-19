//! 执行引擎抽象（Strategy + Registry Pattern）。
//!
//! 任何本地 Agent 引擎（Cursor CLI / Codex / 本地 Shell）只需实现 `AgentRunner`
//! 并注册到 `RunnerRegistry`，即可无缝接入远程手机调度，遵循开闭原则（OCP）。

pub mod cursor_cli;

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::{bail, Result};
use async_trait::async_trait;
use serde_json::Value;
use tokio_util::sync::CancellationToken;

use crate::protocol::{EventKind, RunTaskPayload};

/// 任务执行上下文：包含已通过安全校验的工作目录与附件本地路径。
#[derive(Debug, Clone)]
pub struct TaskContext {
    pub payload: RunTaskPayload,
    pub resolved_cwd: PathBuf,
    pub attachment_paths: Vec<PathBuf>,
}

/// RunnerHealth 引擎健康探测快照。
#[derive(Debug, Clone, serde::Serialize)]
pub struct RunnerHealth {
    pub engine: String,
    pub available: bool,
    pub executable: String,
    pub version: String,
    pub message: String,
}

/// EventSink 抽象事件回传通道（依赖倒置，使 Runner 与 WebSocket 传输层完全解耦）。
#[async_trait]
pub trait EventSink: Send + Sync {
    async fn on_session_bound(&self, session_id: &str, engine_chat_id: &str);
    async fn emit(&self, session_id: &str, task_id: &str, kind: EventKind, data: Value);
    async fn on_artifact_file(&self, _session_id: &str, _task_id: &str, _path: &Path) {}
}

/// AgentRunner 是所有本地超级 Agent 执行引擎的统一策略接口。
#[async_trait]
pub trait AgentRunner: Send + Sync {
    fn id(&self) -> &'static str;
    async fn health_check(&self) -> RunnerHealth;
    async fn list_models(&self) -> Vec<String>;
    async fn run_task(
        &self,
        ctx: TaskContext,
        sink: Arc<dyn EventSink>,
        cancel: CancellationToken,
    ) -> Result<()>;
}

/// RunnerRegistry 按引擎名路由到对应的策略实现。
pub struct RunnerRegistry {
    runners: HashMap<String, Arc<dyn AgentRunner>>,
    default_engine: String,
}

impl RunnerRegistry {
    pub fn new(default_engine: impl Into<String>) -> Self {
        Self {
            runners: HashMap::new(),
            default_engine: default_engine.into(),
        }
    }

    pub fn register(&mut self, runner: Arc<dyn AgentRunner>) {
        self.runners.insert(runner.id().to_string(), runner);
    }

    pub fn resolve(&self, engine: &str) -> Result<Arc<dyn AgentRunner>> {
        let key = if engine.trim().is_empty() {
            self.default_engine.as_str()
        } else {
            engine.trim()
        };
        match self.runners.get(key) {
            Some(r) => Ok(Arc::clone(r)),
            None => bail!("未注册的执行引擎: {key}"),
        }
    }

    pub fn default_runner(&self) -> Result<Arc<dyn AgentRunner>> {
        self.resolve(&self.default_engine)
    }
}
