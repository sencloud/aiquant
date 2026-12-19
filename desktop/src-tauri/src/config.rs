//! 本地配置仓储（Repository Pattern）：使用临时文件 + rename 实现原子持久化。

use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{bail, Context, Result};
use serde::{Deserialize, Serialize};

use crate::protocol::ExecMode;
use crate::security::workspace_path;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DesktopConfig {
    pub server_url: String,
    pub machine_id: Option<String>,
    pub machine_token: Option<String>,
    pub machine_name: String,
    pub default_cwd: String,
    pub workspaces: Vec<String>,
    pub default_model: String,
    pub default_mode: ExecMode,
    pub cursor_cli_path: Option<String>,
    #[serde(default)]
    pub cursor_api_key: Option<String>,
    pub paused: bool,
}

impl Default for DesktopConfig {
    fn default() -> Self {
        let host = hostname::get()
            .ok()
            .and_then(|s| s.into_string().ok())
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| "我的电脑".to_string());

        let home = dirs::home_dir()
            .unwrap_or_else(|| PathBuf::from("."))
            .to_string_lossy()
            .to_string();

        Self {
            server_url: "https://api.singzquant.com".to_string(),
            machine_id: None,
            machine_token: None,
            machine_name: host,
            default_cwd: home.clone(),
            workspaces: vec![home],
            default_model: "auto".to_string(),
            default_mode: ExecMode::Agent,
            cursor_cli_path: None,
            cursor_api_key: None,
            paused: false,
        }
    }
}

impl DesktopConfig {
    /// 先完整校验，再交给状态层一次性写入。仅显式设置默认目录时才扩充已有白名单。
    pub(crate) fn checked_workspaces(
        &self,
        default: Option<&str>,
        roots: Option<&[String]>,
    ) -> Result<(String, Vec<String>)> {
        let mut workspaces = Vec::new();
        for raw in roots.unwrap_or(&self.workspaces) {
            let path = workspace_path(raw)?;
            if !workspaces.contains(&path) {
                workspaces.push(path);
            }
        }
        let raw = default.unwrap_or(&self.default_cwd);
        // 允许用户移除最后一个授权目录，同时清空默认值；不回退到用户主目录。
        if raw.is_empty() && workspaces.is_empty() {
            return Ok((String::new(), workspaces));
        }
        let path = workspace_path(raw)?;
        if !workspaces.contains(&path) {
            if default.is_none() {
                bail!("请先选择白名单中的默认工作区");
            }
            workspaces.insert(0, path.clone());
        }
        Ok((path, workspaces))
    }

    pub fn is_paired(&self) -> bool {
        self.machine_id.as_deref().is_some_and(|s| !s.is_empty())
            && self.machine_token.as_deref().is_some_and(|s| !s.is_empty())
    }

    pub fn normalized_server_url(&self) -> String {
        self.server_url.trim().trim_end_matches('/').to_string()
    }

    pub fn ws_url(&self) -> String {
        let base = self.normalized_server_url();
        let ws_base = if let Some(rest) = base.strip_prefix("https://") {
            format!("wss://{rest}")
        } else if let Some(rest) = base.strip_prefix("http://") {
            format!("ws://{rest}")
        } else {
            base
        };
        format!("{ws_base}/v1/xi/desktop/ws")
    }
}

/// ConfigStore 封装配置文件的读写与目录管理。
#[derive(Debug, Clone)]
pub struct ConfigStore {
    dir: PathBuf,
    path: PathBuf,
}

impl ConfigStore {
    pub fn open_default() -> Result<Self> {
        let base = dirs::config_dir()
            .or_else(dirs::home_dir)
            .unwrap_or_else(|| PathBuf::from("."));
        let dir = base.join("xi-desktop");
        fs::create_dir_all(&dir).with_context(|| format!("create config dir {}", dir.display()))?;
        Ok(Self {
            path: dir.join("config.json"),
            dir,
        })
    }

    pub fn data_dir(&self) -> &Path {
        &self.dir
    }

    pub fn load(&self) -> Result<DesktopConfig> {
        if !self.path.exists() {
            let cfg = DesktopConfig::default();
            self.save(&cfg)?;
            return Ok(cfg);
        }
        let raw = fs::read_to_string(&self.path)
            .with_context(|| format!("read config {}", self.path.display()))?;
        let mut cfg: DesktopConfig = serde_json::from_str(&raw)
            .with_context(|| format!("无法解析配置文件 {}", self.path.display()))?;
        if cfg.workspaces.is_empty() && !cfg.default_cwd.is_empty() {
            cfg.workspaces.push(cfg.default_cwd.clone());
        }
        // 旧配置可能包含不同拼写、分隔符或链接；离线磁盘则保留原值，允许从界面移除。
        if let Ok((default, roots)) = cfg.checked_workspaces(None, None) {
            cfg.default_cwd = default;
            cfg.workspaces = roots;
        }
        Ok(cfg)
    }

    pub fn save(&self, cfg: &DesktopConfig) -> Result<()> {
        fs::create_dir_all(&self.dir)?;
        let tmp = self.dir.join("config.json.tmp");
        let raw = serde_json::to_string_pretty(cfg)?;
        fs::write(&tmp, raw)?;
        fs::rename(&tmp, &self.path)?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_and_deduplicates_workspaces_before_saving() {
        let tmp = std::env::temp_dir().join(format!("xi-workspace-{}", uuid::Uuid::new_v4()));
        let dir = tmp.join("Project");
        let file = tmp.join("file");
        fs::create_dir_all(&dir).unwrap();
        fs::write(&file, "").unwrap();
        let path = dir.to_string_lossy().into_owned();
        let cfg = DesktopConfig {
            default_cwd: path.clone(),
            workspaces: vec![path.clone(), dir.join(".").to_string_lossy().into_owned()],
            ..DesktopConfig::default()
        };
        let (default, roots) = cfg.checked_workspaces(None, None).unwrap();
        assert_eq!(roots, vec![default.clone()]);
        let other_case = tmp.join("project");
        if other_case.is_dir() {
            let (actual, roots) = cfg.checked_workspaces(Some(&other_case.to_string_lossy()), None).unwrap();
            assert_eq!(roots, vec![actual]);
        } else {
            fs::create_dir(&other_case).unwrap();
            let (_, roots) = cfg.checked_workspaces(Some(&other_case.to_string_lossy()), None).unwrap();
            assert_eq!(roots.len(), 2);
        }
        for raw in ["", "   ", ".", "relative", &file.to_string_lossy(), &tmp.join("missing").to_string_lossy()] {
            assert!(cfg.checked_workspaces(Some(raw), None).is_err());
            assert!(cfg.checked_workspaces(None, Some(&[raw.into()])).is_err());
        }
        assert!(cfg.checked_workspaces(None, Some(&[])).is_err());
        assert_eq!(cfg.checked_workspaces(Some(""), Some(&[])).unwrap(), (String::new(), vec![]));
        fs::remove_dir_all(tmp).unwrap();
    }
}
