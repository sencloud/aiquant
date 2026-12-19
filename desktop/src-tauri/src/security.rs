//! 安全护栏（Policy / Guard Pattern）与本地审计日志。

use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};

use anyhow::{bail, Result};
use chrono::Local;
use serde::Serialize;

/// 去除 Windows `fs::canonicalize` 附加的 `\\?\` UNC verbatim 路径前缀，
/// 避免展示丑陋以及 `cmd.exe` / Node CLI / Git 工具因 verbatim 路径报错。
pub fn strip_verbatim_prefix(path: PathBuf) -> PathBuf {
    #[cfg(target_os = "windows")]
    {
        if let Some(s) = path.to_str() {
            if let Some(unc) = s.strip_prefix(r"\\?\UNC\") {
                return PathBuf::from(format!(r"\\{unc}"));
            }
            if let Some(rest) = s.strip_prefix(r"\\?\") {
                return PathBuf::from(rest);
            }
        }
    }
    path
}

/// WorkspaceGuard 校验远程请求的目标目录是否落在允许的工作区白名单内，
/// 阻断目录穿越（`..`）与越权系统路径访问。
pub struct WorkspaceGuard;

impl WorkspaceGuard {
    pub fn resolve_allowed(requested: &str, allowed_roots: &[String], fallback: &str) -> Result<PathBuf> {
        let target_raw = if requested.trim().is_empty() {
            fallback
        } else {
            requested.trim()
        };
        if target_raw.is_empty() {
            bail!("未配置可用工作目录");
        }
        let target = fs::canonicalize(Path::new(target_raw))
            .map_err(|e| anyhow::anyhow!("工作目录不存在或无法访问 ({target_raw}): {e}"))?;

        if !target.is_dir() {
            bail!("目标路径不是目录: {}", strip_verbatim_prefix(target).display());
        }

        // 若未配置白名单，仅允许 fallback 目录树；若配置了白名单，必须在任一白名单根目录之内。
        let roots: Vec<&str> = if allowed_roots.is_empty() {
            vec![fallback]
        } else {
            allowed_roots.iter().map(String::as_str).collect()
        };

        for root in roots {
            if let Ok(canon_root) = fs::canonicalize(Path::new(root)) {
                if target == canon_root || target.starts_with(&canon_root) {
                    return Ok(strip_verbatim_prefix(target));
                }
            }
        }
        bail!(
            "安全拦截：目录 {} 不在桌面端允许的工作区白名单中",
            strip_verbatim_prefix(target).display()
        )
    }
}

/// AuditLogger 以 JSONL 格式将每条远程任务与 RPC 调用落盘留痕。
#[derive(Debug, Clone)]
pub struct AuditLogger {
    path: PathBuf,
}

#[derive(Serialize)]
struct AuditEntry<'a> {
    ts: String,
    kind: &'a str,
    session_id: &'a str,
    task_id: &'a str,
    workspace: &'a str,
    detail: &'a str,
}

impl AuditLogger {
    pub fn new(base_dir: &Path) -> Self {
        Self {
            path: base_dir.join("audit.jsonl"),
        }
    }

    pub fn record(&self, kind: &str, session_id: &str, task_id: &str, workspace: &str, detail: &str) {
        let entry = AuditEntry {
            ts: Local::now().to_rfc3339(),
            kind,
            session_id,
            task_id,
            workspace,
            detail,
        };
        if let Ok(line) = serde_json::to_string(&entry) {
            if let Ok(mut f) = OpenOptions::new().create(true).append(true).open(&self.path) {
                let _ = writeln!(f, "{line}");
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn guard_allows_subdir_and_blocks_outside() {
        let tmp = std::env::temp_dir().join(format!("xi-guard-test-{}", uuid::Uuid::new_v4()));
        let allowed = tmp.join("allowed");
        let sub = allowed.join("sub");
        let outside = tmp.join("outside");
        fs::create_dir_all(&sub).unwrap();
        fs::create_dir_all(&outside).unwrap();

        let roots = vec![allowed.to_string_lossy().to_string()];
        let resolved = WorkspaceGuard::resolve_allowed(
            &sub.to_string_lossy(),
            &roots,
            &allowed.to_string_lossy(),
        )
        .unwrap();
        assert!(!resolved.to_string_lossy().starts_with(r"\\?\"));

        assert!(WorkspaceGuard::resolve_allowed(
            &outside.to_string_lossy(),
            &roots,
            &allowed.to_string_lossy()
        )
        .is_err());

        let _ = fs::remove_dir_all(&tmp);
    }
}
