//! Tauri v2 桌面端装配入口：注册系统托盘、后台 WS 客户端与前端 IPC 命令。

pub mod config;
pub mod protocol;
pub mod rpc;
pub mod runner;
pub mod security;
pub mod state;
pub mod ws_client;

use std::sync::Arc;

use serde::Deserialize;
use serde_json::json;
use tauri::menu::{Menu, MenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{AppHandle, Emitter, Manager, State, WindowEvent};
use tracing_subscriber::EnvFilter;

use crate::config::DesktopConfig;
use crate::protocol::{ExecMode, PairPollResp, PairRequestResp};
use crate::runner::cursor_cli::{validate_cli_path, CursorUpdateResult, ModelOption};
use crate::runner::RunnerHealth;
use crate::state::{AppSnapshot, AppState};

#[tauri::command]
fn get_snapshot(state: State<'_, Arc<AppState>>) -> AppSnapshot {
    state.snapshot()
}

#[tauri::command]
async fn check_cursor_health(state: State<'_, Arc<AppState>>) -> Result<RunnerHealth, String> {
    Ok(state.cursor_health().await)
}

#[tauri::command]
fn launch_cursor_login(state: State<'_, Arc<AppState>>) -> Result<(), String> {
    state
        .cursor_runner
        .launch_login()
        .map_err(|e| e.to_string())
}

#[tauri::command]
async fn list_cursor_models(state: State<'_, Arc<AppState>>) -> Result<Vec<ModelOption>, String> {
    Ok(state.cursor_runner.list_model_options().await)
}

#[tauri::command]
async fn upgrade_cursor_cli(
    app: AppHandle,
    state: State<'_, Arc<AppState>>,
) -> Result<CursorUpdateResult, String> {
    state.push_activity(
        "info",
        "开始升级 Cursor Agent CLI",
        "正在执行 agent update 检查并下载最新版本…",
        None,
    );
    let app_for_progress = app.clone();
    match state
        .cursor_runner
        .upgrade_cli(move |msg| {
            let _ = app_for_progress.emit("xi://cli-upgrade", msg);
        })
        .await
    {
        Ok(res) => {
            let detail = if res.updated {
                format!("{} → {}", res.before_version, res.after_version)
            } else if res.up_to_date {
                format!("已是最新版本 ({})", res.after_version)
            } else {
                format!("当前版本 {}，未确认有更新", res.after_version)
            };
            state.push_activity(
                "task",
                if res.updated {
                    "Cursor Agent CLI 升级完成"
                } else {
                    "Cursor Agent CLI 检查完成"
                },
                detail,
                None,
            );
            state.trigger_reconnect();
            Ok(res)
        }
        Err(err) => {
            let msg = err.to_string();
            state.push_activity("error", "Cursor Agent CLI 升级失败", &msg, None);
            Err(msg)
        }
    }
}

#[tauri::command]
async fn request_pair_code(state: State<'_, Arc<AppState>>) -> Result<PairRequestResp, String> {
    let cfg = state.config();
    let url = format!("{}/v1/xi/pair/request", cfg.normalized_server_url());
    let resp = state
        .http
        .post(&url)
        .json(&json!({
            "machine_name": cfg.machine_name,
            "os": std::env::consts::OS,
            "arch": std::env::consts::ARCH,
        }))
        .send()
        .await
        .map_err(|e| format!("请求云端失败: {e}"))?;
    if !resp.status().is_success() {
        let code = resp.status();
        let text = resp.text().await.unwrap_or_default();
        return Err(format!("配对接口返回错误 ({code}): {text}"));
    }
    resp.json::<PairRequestResp>()
        .await
        .map_err(|e| format!("解析响应失败: {e}"))
}

#[tauri::command]
async fn poll_pair_code(
    state: State<'_, Arc<AppState>>,
    code: String,
    poll_secret: String,
) -> Result<PairPollResp, String> {
    let cfg = state.config();
    let url = format!("{}/v1/xi/pair/poll", cfg.normalized_server_url());
    let resp = state
        .http
        .get(&url)
        .query(&[("code", code.as_str()), ("secret", poll_secret.as_str())])
        .send()
        .await
        .map_err(|e| format!("轮询失败: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("轮询失败 ({})", resp.status()));
    }
    let body = resp
        .json::<PairPollResp>()
        .await
        .map_err(|e| format!("解析响应失败: {e}"))?;

    if body.status == "claimed" && !body.machine_token.is_empty() {
        state
            .update_config(|c| {
                c.machine_id = Some(body.machine_id.clone());
                c.machine_token = Some(body.machine_token.clone());
            })
            .map_err(|e| e.to_string())?;
        state.push_activity("task", "配对成功", format!("设备 ID: {}", body.machine_id), None);
        state.trigger_reconnect();
    }
    Ok(body)
}

#[derive(Deserialize)]
struct UpdateSettingsInput {
    server_url: Option<String>,
    machine_name: Option<String>,
    default_cwd: Option<String>,
    workspaces: Option<Vec<String>>,
    default_model: Option<String>,
    default_mode: Option<ExecMode>,
    cursor_cli_path: Option<String>,
    cursor_api_key: Option<String>,
    paused: Option<bool>,
}

#[tauri::command]
fn update_settings(
    state: State<'_, Arc<AppState>>,
    input: UpdateSettingsInput,
) -> Result<DesktopConfig, String> {
    let workspace_update = if input.default_cwd.is_some() || input.workspaces.is_some() {
        Some(
            state.config()
                .checked_workspaces(input.default_cwd.as_deref(), input.workspaces.as_deref())
                .map_err(|e| e.to_string())?,
        )
    } else {
        None
    };
    if let Some(path) = input.cursor_cli_path.as_deref().filter(|p| !p.trim().is_empty()) {
        validate_cli_path(path).map_err(|e| e.to_string())?;
    }
    let updated = state
        .update_config(|c| {
            if let Some(v) = input.server_url {
                if !v.trim().is_empty() {
                    c.server_url = v.trim().to_string();
                }
            }
            if let Some(v) = input.machine_name {
                if !v.trim().is_empty() {
                    c.machine_name = v.trim().to_string();
                }
            }
            if let Some((default, roots)) = workspace_update {
                c.default_cwd = default;
                c.workspaces = roots;
            }
            if let Some(v) = input.default_model {
                if !v.trim().is_empty() {
                    c.default_model = v.trim().to_string();
                }
            }
            if let Some(v) = input.default_mode {
                c.default_mode = v;
            }
            if let Some(v) = input.cursor_cli_path {
                c.cursor_cli_path = if v.trim().is_empty() {
                    None
                } else {
                    Some(v.trim().to_string())
                };
            }
            if let Some(v) = input.cursor_api_key {
                c.cursor_api_key = if v.trim().is_empty() {
                    None
                } else {
                    Some(v.trim().to_string())
                };
            }
            if let Some(v) = input.paused {
                c.paused = v;
            }
        })
        .map_err(|e| e.to_string())?;
    state.trigger_reconnect();
    Ok(updated)
}

#[tauri::command]
fn cancel_running_task(state: State<'_, Arc<AppState>>, task_id: String) -> bool {
    state.cancel_task(&task_id)
}

#[tauri::command]
fn unpair_device(state: State<'_, Arc<AppState>>) -> Result<DesktopConfig, String> {
    let updated = state
        .update_config(|c| {
            c.machine_id = None;
            c.machine_token = None;
        })
        .map_err(|e| e.to_string())?;
    state.push_activity("warn", "已解除电脑绑定", "等待重新配对", None);
    state.trigger_reconnect();
    Ok(updated)
}

fn setup_tray(app: &tauri::App) -> tauri::Result<()> {
    let show = MenuItem::with_id(app, "show", "打开「嘻」控制台", true, None::<&str>)?;
    let toggle_pause = MenuItem::with_id(app, "toggle_pause", "暂停 / 恢复接单", true, None::<&str>)?;
    let quit = MenuItem::with_id(app, "quit", "退出", true, None::<&str>)?;
    let menu = Menu::with_items(app, &[&show, &toggle_pause, &quit])?;

    let mut builder = TrayIconBuilder::new()
        .menu(&menu)
        .tooltip("嘻 · 桌面超级 Agent")
        .on_menu_event(|app, ev| match ev.id().as_ref() {
            "show" => {
                if let Some(w) = app.get_webview_window("main") {
                    let _ = w.show();
                    let _ = w.set_focus();
                }
            }
            "toggle_pause" => {
                let st = app.state::<Arc<AppState>>();
                let _ = st.update_config(|c| c.paused = !c.paused);
                st.trigger_reconnect();
            }
            "quit" => {
                app.exit(0);
            }
            _ => {}
        })
        .on_tray_icon_event(|tray, ev| {
            if let TrayIconEvent::Click {
                button: MouseButton::Left,
                button_state: MouseButtonState::Up,
                ..
            } = ev
            {
                if let Some(w) = tray.app_handle().get_webview_window("main") {
                    let _ = w.show();
                    let _ = w.set_focus();
                }
            }
        });

    if let Some(icon) = app.default_window_icon() {
        builder = builder.icon(icon.clone());
    }
    builder.build(app)?;
    Ok(())
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let _ = tracing_subscriber::fmt()
        .with_env_filter(EnvFilter::from_default_env().add_directive("xi_desktop=info".parse().unwrap()))
        .try_init();

    let state = AppState::bootstrap().expect("failed to bootstrap xi-desktop state");
    let state_for_ws = state.clone();
    let state_for_setup = state.clone();

    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .manage(state)
        .setup(move |app| {
            state_for_setup.attach_handle(app.handle().clone());
            setup_tray(app)?;
            tauri::async_runtime::spawn(ws_client::run_forever(state_for_ws));
            Ok(())
        })
        .on_window_event(|win, event| {
            // 关闭窗口默认最小化到托盘，保证后台常驻响应手机消息。
            if let WindowEvent::CloseRequested { api, .. } = event {
                api.prevent_close();
                let _ = win.hide();
            }
        })
        .invoke_handler(tauri::generate_handler![
            get_snapshot,
            check_cursor_health,
            launch_cursor_login,
            list_cursor_models,
            upgrade_cursor_cli,
            request_pair_code,
            poll_pair_code,
            update_settings,
            cancel_running_task,
            unpair_device,
        ])
        .run(tauri::generate_context!())
        .expect("error while running xi-desktop");
}
