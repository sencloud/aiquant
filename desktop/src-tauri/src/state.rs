//! 桌面应用全局状态管理（State + Observer Pattern）。

use std::collections::{HashMap, VecDeque};
use std::sync::{Arc, RwLock};

use chrono::Local;
use serde::Serialize;
use tauri::{AppHandle, Emitter};
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;

use crate::config::{ConfigStore, DesktopConfig};
use crate::rpc::RpcDispatcher;
use crate::runner::cursor_cli::CursorCliRunner;
use crate::runner::{AgentRunner, RunnerHealth, RunnerRegistry};
use crate::security::AuditLogger;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ConnectionStatus {
    Unpaired,
    Connecting,
    Online,
    Reconnecting,
}

#[derive(Debug, Clone, Serialize)]
pub struct ActivityItem {
    pub id: String,
    pub ts: String,
    pub level: String, // info | task | warn | error
    pub title: String,
    pub detail: String,
    pub task_id: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct ActiveTaskInfo {
    pub task_id: String,
    pub session_id: String,
    pub workspace: String,
    pub prompt_preview: String,
    pub started_at: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct AppSnapshot {
    pub status: ConnectionStatus,
    pub status_message: String,
    pub config: DesktopConfig,
    pub active_tasks: Vec<ActiveTaskInfo>,
    pub activities: Vec<ActivityItem>,
}

pub struct AppState {
    pub store: ConfigStore,
    pub audit: AuditLogger,
    pub http: reqwest::Client,
    pub cursor_runner: Arc<CursorCliRunner>,
    pub runners: Arc<RunnerRegistry>,
    pub rpc: Arc<RpcDispatcher>,
    pub reconnect_notify: Arc<Notify>,

    config: RwLock<DesktopConfig>,
    status: RwLock<(ConnectionStatus, String)>,
    active_tasks: RwLock<HashMap<String, (ActiveTaskInfo, CancellationToken)>>,
    activities: RwLock<VecDeque<ActivityItem>>,
    app_handle: RwLock<Option<AppHandle>>,
}

impl AppState {
    pub fn bootstrap() -> anyhow::Result<Arc<Self>> {
        let store = ConfigStore::open_default()?;
        let cfg = store.load()?;
        let audit = AuditLogger::new(store.data_dir());

        let cursor_runner = Arc::new(CursorCliRunner::new(
            cfg.cursor_cli_path.clone(),
            cfg.cursor_api_key.clone(),
        ));
        let mut registry = RunnerRegistry::new("cursor");
        registry.register(cursor_runner.clone());

        let initial_status = if cfg.is_paired() {
            (ConnectionStatus::Connecting, "正在连接云端中继…".into())
        } else {
            (ConnectionStatus::Unpaired, "等待与手机 App 配对".into())
        };

        let http = reqwest::Client::builder()
            .timeout(std::time::Duration::from_secs(30))
            .build()?;

        Ok(Arc::new(Self {
            store,
            audit,
            http,
            cursor_runner,
            runners: Arc::new(registry),
            rpc: Arc::new(RpcDispatcher::with_defaults()),
            reconnect_notify: Arc::new(Notify::new()),
            config: RwLock::new(cfg),
            status: RwLock::new(initial_status),
            active_tasks: RwLock::new(HashMap::new()),
            activities: RwLock::new(VecDeque::with_capacity(100)),
            app_handle: RwLock::new(None),
        }))
    }

    pub fn attach_handle(&self, handle: AppHandle) {
        if let Ok(mut guard) = self.app_handle.write() {
            *guard = Some(handle);
        }
    }

    pub fn config(&self) -> DesktopConfig {
        self.config.read().unwrap().clone()
    }

    pub fn update_config<F>(&self, mutate: F) -> anyhow::Result<DesktopConfig>
    where
        F: FnOnce(&mut DesktopConfig),
    {
        let next = {
            let mut guard = self.config.write().unwrap();
            mutate(&mut guard);
            guard.clone()
        };
        self.cursor_runner
            .set_custom_path(next.cursor_cli_path.clone());
        self.cursor_runner
            .set_api_key(next.cursor_api_key.clone());
        self.store.save(&next)?;
        self.emit_snapshot();
        Ok(next)
    }

    pub fn set_status(&self, status: ConnectionStatus, msg: impl Into<String>) {
        {
            let mut guard = self.status.write().unwrap();
            *guard = (status, msg.into());
        }
        self.emit_snapshot();
    }

    pub fn register_task(&self, info: ActiveTaskInfo) -> CancellationToken {
        let token = CancellationToken::new();
        {
            let mut guard = self.active_tasks.write().unwrap();
            guard.insert(info.task_id.clone(), (info, token.clone()));
        }
        self.emit_snapshot();
        token
    }

    pub fn finish_task(&self, task_id: &str) {
        {
            let mut guard = self.active_tasks.write().unwrap();
            guard.remove(task_id);
        }
        self.emit_snapshot();
    }

    pub fn cancel_task(&self, task_id: &str) -> bool {
        self.cancel_task_or_session(task_id, "")
    }

    /// 优先按 `task_id` 取消任务；若未命中（例如重连/状态漂移）且传入了 `session_id`，
    /// 则按会话取消该会话下全部运行中的任务，确保子进程彻底终止不残留。
    pub fn cancel_task_or_session(&self, task_id: &str, session_id: &str) -> bool {
        let targets: Vec<(String, CancellationToken)> = {
            let guard = self.active_tasks.read().unwrap();
            if !task_id.is_empty() {
                if let Some((_, tok)) = guard.get(task_id) {
                    vec![(task_id.to_string(), tok.clone())]
                } else if !session_id.is_empty() {
                    guard
                        .iter()
                        .filter(|(_, (info, _))| info.session_id == session_id)
                        .map(|(id, (_, tok))| (id.clone(), tok.clone()))
                        .collect()
                } else {
                    Vec::new()
                }
            } else if !session_id.is_empty() {
                guard
                    .iter()
                    .filter(|(_, (info, _))| info.session_id == session_id)
                    .map(|(id, (_, tok))| (id.clone(), tok.clone()))
                    .collect()
            } else {
                Vec::new()
            }
        };
        if targets.is_empty() {
            return false;
        }
        for (id, tok) in targets {
            tok.cancel();
            self.push_activity("warn", "已请求停止任务", &id, Some(id.clone()));
        }
        true
    }

    pub fn push_activity(
        &self,
        level: &str,
        title: impl Into<String>,
        detail: impl Into<String>,
        task_id: Option<String>,
    ) {
        let item = ActivityItem {
            id: uuid::Uuid::new_v4().to_string(),
            ts: Local::now().format("%H:%M:%S").to_string(),
            level: level.to_string(),
            title: title.into(),
            detail: detail.into(),
            task_id,
        };
        {
            let mut guard = self.activities.write().unwrap();
            if guard.len() >= 100 {
                guard.pop_back();
            }
            guard.push_front(item);
        }
        self.emit_snapshot();
    }

    pub fn snapshot(&self) -> AppSnapshot {
        let (status, status_message) = self.status.read().unwrap().clone();
        let active_tasks = self
            .active_tasks
            .read()
            .unwrap()
            .values()
            .map(|(info, _)| info.clone())
            .collect();
        let activities = self.activities.read().unwrap().iter().cloned().collect();
        AppSnapshot {
            status,
            status_message,
            config: self.config(),
            active_tasks,
            activities,
        }
    }

    pub async fn cursor_health(&self) -> RunnerHealth {
        self.cursor_runner.health_check().await
    }

    pub fn trigger_reconnect(&self) {
        self.reconnect_notify.notify_waiters();
    }

    fn emit_snapshot(&self) {
        let handle = self.app_handle.read().unwrap().clone();
        if let Some(h) = handle {
            let _ = h.emit("xi://state", self.snapshot());
        }
    }
}
