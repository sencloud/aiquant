-- 旧桌面与云端生成的事件不带 ID，不参与重放去重。
ALTER TABLE xi_events ADD COLUMN event_id TEXT;
CREATE UNIQUE INDEX idx_xi_events_replay
  ON xi_events(session_id, task_id, event_id) WHERE event_id IS NOT NULL;

CREATE INDEX idx_xi_running_machine
  ON xi_sessions(machine_id, id, active_task_id) WHERE status = 'running';
