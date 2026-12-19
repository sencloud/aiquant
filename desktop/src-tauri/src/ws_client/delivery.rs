use std::collections::VecDeque;
use std::sync::Mutex;
use std::time::SystemTime;

use super::*;
use crate::protocol::CancelTaskPayload;
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;

/// 由本次配对而非单次 WebSocket 持有。断线期间按原 ID 保留事件，收到落库确认才移除。
#[derive(Default)]
pub(super) struct Delivery {
    queue: Mutex<Outbox>,
    space: Notify,
    retries: Mutex<VecDeque<Retry>>,
}

#[derive(Default)]
struct Outbox {
    tx: Option<mpsc::UnboundedSender<WsFrame>>,
    events: VecDeque<WsFrame>,
}

impl Delivery {
    pub fn attach(
        &self,
        tx: &mpsc::UnboundedSender<WsFrame>,
        tasks: impl FnOnce() -> Vec<CancelTaskPayload>,
    ) {
        // 与 enqueue 共用锁：任务先入队终态再注销，因此不会出现快照已消失但终态尚未重放。
        let mut queue = self.queue.lock().unwrap();
        for frame in &queue.events {
            let _ = tx.send(frame.clone());
        }
        let _ = tx.send(WsFrame {
            frame_type: FrameType::TaskSync,
            id: String::new(),
            payload: Some(json!({"tasks": tasks()})),
        });
        queue.tx = Some(tx.clone());
    }

    pub fn ack(&self, id: &str) {
        let mut queue = self.queue.lock().unwrap();
        if let Some(i) = queue.events.iter().position(|f| f.id == id) {
            queue.events.remove(i);
            self.space.notify_waiters();
        }
    }

    pub fn bind(&self, frame: WsFrame) {
        if let Some(tx) = &self.queue.lock().unwrap().tx {
            let _ = tx.send(frame);
        }
    }

    pub async fn enqueue(&self, frame: WsFrame, terminal: bool, cancel: &CancellationToken) {
        loop {
            let notified = self.space.notified();
            {
                let mut queue = self.queue.lock().unwrap();
                // 断线时限制流式输出积压；取消或退出仍可以提交终态。
                if terminal || queue.events.len() < 4096 {
                    if let Some(tx) = &queue.tx {
                        let _ = tx.send(frame.clone());
                    }
                    queue.events.push_back(frame);
                    return;
                }
            }
            tokio::select! {
                _ = notified => {}
                _ = cancel.cancelled() => return,
            }
        }
    }

    pub async fn deliver(&self, state: &AppState, session: &str, task: &str, path: &Path) -> Value {
        match upload(state, session, path).await {
            Ok(file) => file,
            Err(err) => {
                let id = uuid::Uuid::new_v4().to_string();
                let mut failure = json!({
                    "filename": path.file_name().unwrap_or_default().to_string_lossy(),
                    "mime_type": guess_mime_type(path),
                    "delivery_error": err.to_string()
                });
                if let Ok(meta) = path.metadata() {
                    failure["size_bytes"] = json!(meta.len());
                    if let Ok(modified) = meta.modified() {
                        let mut retries = self.retries.lock().unwrap();
                        if retries.len() >= 64 {
                            retries.pop_front();
                        }
                        retries.push_back(Retry {
                            id: id.clone(),
                            task: task.into(),
                            session: session.into(),
                            path: path.into(),
                            modified,
                            size: meta.len(),
                            complete: None,
                        });
                        failure["retry_id"] = json!(id);
                    }
                }
                failure
            }
        }
    }

    pub async fn retry(&self, state: &AppState, params: Value) -> Result<Value> {
        // 手机只能指定已登记的重试编号，不能指定电脑上的路径。
        let job = self
            .retries
            .lock()
            .unwrap()
            .iter()
            .find(|job| {
                params["retry_id"] == job.id
                    && params["session_id"] == job.session
                    && params["task_id"] == job.task
            })
            .cloned()
            .ok_or_else(|| anyhow::anyhow!("重试已过期，请在电脑上确认文档"))?;
        if let Some(file) = job.complete {
            return Ok(json!({"file": file}));
        }
        let meta = tokio::fs::metadata(&job.path).await?;
        anyhow::ensure!(
            meta.len() == job.size && meta.modified()? == job.modified,
            "原文档已变化，请重新生成"
        );
        let file = upload(state, &job.session, &job.path).await?;
        if let Some(record) = self
            .retries
            .lock()
            .unwrap()
            .iter_mut()
            .find(|r| r.id == job.id)
        {
            record.complete = Some(file.clone());
        }
        Ok(json!({"file": file}))
    }
}

#[derive(Clone)]
struct Retry {
    id: String,
    session: String,
    task: String,
    path: PathBuf,
    size: u64,
    modified: SystemTime,
    complete: Option<Value>,
}

async fn upload(state: &AppState, session: &str, path: &Path) -> Result<Value> {
    use anyhow::Context;
    let cfg = state.config();
    let token = cfg.machine_token.as_deref().context("电脑尚未配对")?;
    let path = tokio::fs::canonicalize(path)
        .await
        .context("找不到已生成文件")?;
    let parent = path.parent().context("无法确定文档目录")?;
    WorkspaceGuard::resolve_allowed(&parent.to_string_lossy(), &cfg.workspaces, &cfg.default_cwd)
        .map_err(|_| anyhow::anyhow!("文件不在允许的工作区内"))?;
    let filename = path
        .file_name()
        .context("缺少文件名")?
        .to_string_lossy()
        .into_owned();
    let mime = guess_mime_type(&path);
    let size = tokio::fs::metadata(&path).await?.len();
    anyhow::ensure!(
        size > 0 && size <= 20 * 1024 * 1024,
        "文档为空或超过 20 MiB"
    );
    let bytes = tokio::fs::read(&path).await.context("读取文档失败")?;
    anyhow::ensure!(bytes.len() as u64 == size, "文档正在修改，请稍后重试");
    let part = reqwest::multipart::Part::bytes(bytes)
        .file_name(filename)
        .mime_str(mime)?;
    let form = reqwest::multipart::Form::new()
        .text("session_id", session.to_string())
        .part("file", part);
    let resp = state
        .http
        .post(format!(
            "{}/v1/xi/desktop/files",
            cfg.normalized_server_url()
        ))
        .bearer_auth(token)
        .multipart(form)
        .send()
        .await
        .context("上传超时或网络不可用")?;
    anyhow::ensure!(
        resp.status().is_success(),
        "上传失败（HTTP {}）",
        resp.status().as_u16()
    );
    let body = resp
        .json::<Value>()
        .await
        .context("服务器返回的文件信息无效")?;
    let mut file = body.get("file").unwrap_or(&body).clone();
    let id = file["id"]
        .as_str()
        .filter(|id| !id.is_empty())
        .context("服务器未返回文件 ID")?
        .to_owned();
    anyhow::ensure!(
        file["size_bytes"].as_u64() == Some(size),
        "上传文件大小不一致"
    );
    file["file_id"] = json!(id);
    Ok(file)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn reconnect_replays_only_unacked_events_before_sync() {
        let out = Delivery::default();
        let (first, mut old) = mpsc::unbounded_channel();
        out.attach(&first, Vec::new);
        assert_eq!(old.try_recv().unwrap().frame_type, FrameType::TaskSync);
        let cancel = CancellationToken::new();
        for id in ["a", "b", "c"] {
            out.enqueue(
                WsFrame {
                    frame_type: FrameType::TaskEvent,
                    id: id.into(),
                    payload: None,
                },
                false,
                &cancel,
            )
            .await;
        }
        out.ack("a");
        drop(old);
        let (second, mut rx) = mpsc::unbounded_channel();
        out.attach(&second, Vec::new);
        assert_eq!(rx.try_recv().unwrap().id, "b");
        assert_eq!(rx.try_recv().unwrap().id, "c");
        assert_eq!(rx.try_recv().unwrap().frame_type, FrameType::TaskSync);
        assert!(rx.try_recv().is_err());
    }
}
