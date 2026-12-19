-- 嘻（Xi）远程超级 Agent：电脑设备、配对码、会话、事件流与中转文件。

CREATE TABLE IF NOT EXISTS xi_machines (
  id              TEXT PRIMARY KEY,
  user_id         INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  name            TEXT NOT NULL,
  os              TEXT NOT NULL,
  arch            TEXT NOT NULL,
  token_hash      TEXT NOT NULL UNIQUE,
  default_cwd     TEXT NOT NULL DEFAULT '',
  workspaces_json TEXT NOT NULL DEFAULT '[]',
  models_json     TEXT NOT NULL DEFAULT '[]',
  agent_version   TEXT NOT NULL DEFAULT '',
  paused          INTEGER NOT NULL DEFAULT 0,
  last_seen_at    INTEGER NOT NULL,
  created_at      INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_xi_machines_user
  ON xi_machines(user_id, created_at DESC);

CREATE TABLE IF NOT EXISTS xi_pair_codes (
  code            TEXT PRIMARY KEY,
  poll_secret     TEXT NOT NULL,
  machine_name    TEXT NOT NULL,
  os              TEXT NOT NULL,
  arch            TEXT NOT NULL,
  claimed_user_id INTEGER REFERENCES users(id) ON DELETE CASCADE,
  machine_id      TEXT,
  issued_token    TEXT NOT NULL DEFAULT '',
  expires_at      INTEGER NOT NULL,
  created_at      INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_xi_pair_codes_expires
  ON xi_pair_codes(expires_at);

CREATE TABLE IF NOT EXISTS xi_sessions (
  id              TEXT PRIMARY KEY,
  user_id         INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  machine_id      TEXT NOT NULL REFERENCES xi_machines(id) ON DELETE CASCADE,
  title           TEXT NOT NULL,
  workspace_path  TEXT NOT NULL,
  engine          TEXT NOT NULL DEFAULT 'cursor',
  model           TEXT NOT NULL DEFAULT 'auto',
  mode            TEXT NOT NULL DEFAULT 'agent',
  engine_chat_id  TEXT NOT NULL DEFAULT '',
  active_task_id  TEXT NOT NULL DEFAULT '',
  status          TEXT NOT NULL DEFAULT 'idle',
  updated_at      INTEGER NOT NULL,
  created_at      INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_xi_sessions_user_updated
  ON xi_sessions(user_id, updated_at DESC);

CREATE TABLE IF NOT EXISTS xi_events (
  seq             INTEGER PRIMARY KEY AUTOINCREMENT,
  session_id      TEXT NOT NULL REFERENCES xi_sessions(id) ON DELETE CASCADE,
  task_id         TEXT NOT NULL,
  kind            TEXT NOT NULL,
  payload_json    TEXT NOT NULL,
  created_at      INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_xi_events_session_seq
  ON xi_events(session_id, seq);

CREATE TABLE IF NOT EXISTS xi_files (
  id              TEXT PRIMARY KEY,
  user_id         INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  session_id      TEXT NOT NULL,
  filename        TEXT NOT NULL,
  mime_type       TEXT NOT NULL,
  size_bytes      INTEGER NOT NULL,
  disk_path       TEXT NOT NULL,
  created_at      INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_xi_files_session
  ON xi_files(session_id, created_at DESC);
