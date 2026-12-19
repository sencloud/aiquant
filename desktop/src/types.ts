export type ConnectionStatus = "unpaired" | "connecting" | "online" | "reconnecting";
export type ExecMode = "agent" | "plan" | "ask";

export interface DesktopConfig {
  server_url: string;
  machine_id: string | null;
  machine_token: string | null;
  machine_name: string;
  default_cwd: string;
  workspaces: string[];
  default_model: string;
  default_mode: ExecMode;
  cursor_cli_path: string | null;
  cursor_api_key: string | null;
  paused: boolean;
}

export interface ActiveTaskInfo {
  task_id: string;
  session_id: string;
  workspace: string;
  prompt_preview: string;
  started_at: string;
}

export interface ActivityItem {
  id: string;
  ts: string;
  level: "info" | "task" | "warn" | "error";
  title: string;
  detail: string;
  task_id: string | null;
}

export interface AppSnapshot {
  status: ConnectionStatus;
  status_message: string;
  config: DesktopConfig;
  active_tasks: ActiveTaskInfo[];
  activities: ActivityItem[];
}

export interface RunnerHealth {
  engine: string;
  available: boolean;
  executable: string;
  version: string;
  message: string;
}

export interface ModelOption {
  id: string;
  label: string;
}

export interface CursorUpdateResult {
  updated: boolean;
  up_to_date: boolean;
  before_version: string;
  after_version: string;
  output: string;
}

export interface PairRequestResp {
  code: string;
  poll_secret: string;
  qr_payload: string;
  expires_at: number;
}

export interface PairPollResp {
  status: "pending" | "claimed" | "expired";
  machine_id: string;
  machine_token: string;
}
