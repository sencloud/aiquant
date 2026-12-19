import { useEffect, useMemo, useRef, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { open } from "@tauri-apps/plugin-dialog";
import { QRCodeSVG } from "qrcode.react";
import {
  Activity,
  ArrowUpCircle,
  Cpu,
  FolderOpen,
  KeyRound,
  LayoutDashboard,
  Pause,
  Play,
  RefreshCw,
  Settings,
  Square,
  Trash2,
  Unlink,
} from "lucide-react";

import type {
  AppSnapshot,
  CursorUpdateResult,
  DesktopConfig,
  ExecMode,
  ModelOption,
  PairPollResp,
  PairRequestResp,
  RunnerHealth,
} from "./types";

type NavTab = "dashboard" | "activity" | "workspaces" | "settings";

const autoModel: ModelOption = { id: "auto", label: "Auto（自动路由）" };

// 持久化路径以 Rust 解析后的结果为准；兼容旧配置中的 Windows 分隔符与大小写。
function sameWorkspace(a: string, b: string) {
  if (a === b) return true;
  if (!navigator.platform.startsWith("Win")) return false;
  const key = (path: string) => path.replace(/\//g, "\\").replace(/\\+$/, "").toLowerCase();
  return key(a) === key(b);
}

export default function App() {
  const [tab, setTab] = useState<NavTab>("dashboard");
  const [snap, setSnap] = useState<AppSnapshot | null>(null);
  const [health, setHealth] = useState<RunnerHealth | null>(null);
  const [models, setModels] = useState<ModelOption[]>([autoModel]);
  const healthRequest = useRef(0);
  const modelsRequest = useRef(0);
  const loginPending = useRef(false);
  const upgrading = useRef(false);
  const [loadingModels, setLoadingModels] = useState(false);
  const [modelSearch, setModelSearch] = useState("");
  const [pair, setPair] = useState<PairRequestResp | null>(null);
  const [pairError, setPairError] = useState<string>("");
  const [saving, setSaving] = useState(false);
  const [savedHint, setSavedHint] = useState("");
  const [settingsError, setSettingsError] = useState("");
  const [upgradingCli, setUpgradingCli] = useState(false);
  const [upgradeNotice, setUpgradeNotice] = useState<{
    kind: "ok" | "info" | "error";
    text: string;
  } | null>(null);

  // 设置页表单状态
  const [serverUrl, setServerUrl] = useState("");
  const [machineName, setMachineName] = useState("");
  const [cursorPath, setCursorPath] = useState("");
  const [cursorApiKey, setCursorApiKey] = useState("");
  const [defaultMode, setDefaultMode] = useState<ExecMode>("agent");
  const [defaultModel, setDefaultModel] = useState("auto");
  const [cwdDraft, setCwdDraft] = useState<string | null>(null);
  const [savingWorkspace, setSavingWorkspace] = useState(false);
  const defaultCwdInput = cwdDraft ?? snap?.config.default_cwd ?? "";

  const loadHealth = async () => {
    const request = ++healthRequest.current;
    setHealth(null);
    try {
      const h = await invoke<RunnerHealth>("check_cursor_health");
      if (healthRequest.current === request) setHealth(h);
    } catch (e) {
      if (healthRequest.current === request) {
        setHealth({ engine: "cursor", available: false, executable: "", version: "", message: `检测失败：${String(e)}` });
      }
    }
  };

  const loadModels = async () => {
    const request = ++modelsRequest.current;
    setModels([autoModel]);
    setLoadingModels(true);
    try {
      const list = await invoke<ModelOption[]>("list_cursor_models");
      if (modelsRequest.current === request && list.length > 0) {
        setModels(list);
      }
    } catch {
      // 保留 Auto 兜底，不能复用上一账号的可用列表。
    } finally {
      if (modelsRequest.current === request) setLoadingModels(false);
    }
  };

  useEffect(() => {
    let disposed = false;
    let initialized = false;
    const applySnapshot = (s: AppSnapshot) => {
      if (disposed) return;
      setSnap(s);
      if (initialized) return;
      initialized = true;
      setServerUrl(s.config.server_url);
      setMachineName(s.config.machine_name);
      setCursorPath(s.config.cursor_cli_path ?? "");
      setCursorApiKey(s.config.cursor_api_key ?? "");
      setDefaultMode(s.config.default_mode);
      setDefaultModel(s.config.default_model || "auto");
    };
    const unlistenState = listen<AppSnapshot>("xi://state", (ev) => applySnapshot(ev.payload));
    unlistenState.then(async () => {
      if (disposed) return;
      const initial = await invoke<AppSnapshot>("get_snapshot");
      if (!initialized) applySnapshot(initial);
    });
    const unlistenUpgrade = listen<string>("xi://cli-upgrade", (ev) => {
      if (!disposed && upgrading.current) setUpgradeNotice({ kind: "info", text: ev.payload });
    });
    const onFocus = () => {
      if (!loginPending.current) return;
      loginPending.current = false;
      loadHealth();
      loadModels();
    };
    window.addEventListener("focus", onFocus);
    return () => {
      disposed = true;
      window.removeEventListener("focus", onFocus);
      unlistenState.then((u) => u());
      unlistenUpgrade.then((u) => u());
    };
  }, []);

  useEffect(() => {
    if (!snap) return;
    setModelSearch("");
    setUpgradeNotice(null);
    loadHealth();
    loadModels();
    return () => {
      healthRequest.current++;
      modelsRequest.current++;
    };
  }, [!!snap, snap?.config.cursor_cli_path, snap?.config.cursor_api_key]);

  // 未配对时自动申请配对码并每 2 秒轮询是否已被手机认领
  const refreshPairCode = async () => {
    setPairError("");
    try {
      const res = await invoke<PairRequestResp>("request_pair_code");
      setPair(res);
    } catch (e) {
      setPairError(String(e));
    }
  };

  useEffect(() => {
    if (!snap) return;
    if (snap.status !== "unpaired") {
      setPair(null);
      return;
    }
    if (!pair) {
      refreshPairCode();
      return;
    }
    const timer = window.setInterval(async () => {
      try {
        const res = await invoke<PairPollResp>("poll_pair_code", {
          code: pair.code,
          pollSecret: pair.poll_secret,
        });
        if (res.status === "expired") {
          setPair(null);
        }
      } catch {
        // 下次轮询重试
      }
    }, 2000);
    return () => window.clearInterval(timer);
  }, [snap?.status, pair]);

  const filteredModels = useMemo(() => {
    const kw = modelSearch.trim().toLowerCase();
    const base = kw
      ? models.filter(
          (m) =>
            m.id.toLowerCase().includes(kw) ||
            m.label.toLowerCase().includes(kw),
        )
      : models;
    // 确保当前已选模型始终在下拉选项中可见
    if (defaultModel && !base.some((m) => m.id === defaultModel)) {
      const existing = models.find((m) => m.id === defaultModel);
      return [
        existing ?? { id: defaultModel, label: `${defaultModel}（自定义）` },
        ...base,
      ];
    }
    return base;
  }, [models, modelSearch, defaultModel]);

  if (!snap) {
    return <div className="main">正在初始化「嘻」桌面端…</div>;
  }

  const currentModelLabel =
    models.find((m) => m.id === snap.config.default_model)?.label ??
    snap.config.default_model ??
    "Auto（自动路由）";

  const togglePause = async () => {
    await invoke("update_settings", {
      input: { paused: !snap.config.paused },
    });
  };

  const saveWorkspaces = async (input: { default_cwd: string; workspaces?: string[] }, clearDraft = false) => {
    setSavingWorkspace(true);
    try {
      const updated = await invoke<DesktopConfig>("update_settings", { input });
      setSnap((prev) => prev && ({
        ...prev,
        config: { ...prev.config, default_cwd: updated.default_cwd, workspaces: updated.workspaces },
      }));
      if (clearDraft) setCwdDraft(null);
    } catch (e) {
      alert(`工作区保存失败：${String(e)}`);
    } finally {
      setSavingWorkspace(false);
    }
  };

  const addWorkspace = async () => {
    const picked = await open({
      directory: true,
      multiple: false,
      title: "选择允许手机访问的工作目录",
    });
    if (typeof picked !== "string" || !picked) return;
    await saveWorkspaces({
      workspaces: [...snap.config.workspaces, picked],
      default_cwd: snap.config.default_cwd || picked,
    });
  };

  const pickDefaultWorkspace = async () => {
    const picked = await open({
      directory: true,
      multiple: false,
      defaultPath: snap.config.default_cwd || undefined,
      title: "选择默认工作区目录",
    });
    if (typeof picked !== "string" || !picked) return;
    await setDefaultWorkspace(picked);
  };

  const removeWorkspace = async (dir: string) => {
    const next = snap.config.workspaces.filter((w) => !sameWorkspace(w, dir));
    const nextDefault =
      sameWorkspace(snap.config.default_cwd, dir) ? (next[0] ?? "") : snap.config.default_cwd;
    await saveWorkspaces({ workspaces: next, default_cwd: nextDefault });
  };

  const setDefaultWorkspace = async (dir: string) => {
    const trimmed = dir.trim();
    if (!trimmed) return;
    await saveWorkspaces({ default_cwd: trimmed }, true);
  };

  const launchCursorLogin = async () => {
    loginPending.current = true;
    try {
      await invoke("launch_cursor_login");
    } catch (e) {
      loginPending.current = false;
      alert(`启动登录失败：${String(e)}`);
    }
  };

  const upgradeCursorCli = async () => {
    upgrading.current = true;
    setUpgradingCli(true);
    setUpgradeNotice({
      kind: "info",
      text: "正在执行 agent update 检查并下载最新版本，请稍候…",
    });
    try {
      const res = await invoke<CursorUpdateResult>("upgrade_cursor_cli");
      if (res.updated) {
        setUpgradeNotice({
          kind: "ok",
          text: `升级成功：${res.before_version} → ${res.after_version}`,
        });
      } else {
        setUpgradeNotice({
          kind: "info",
          text: res.up_to_date
            ? `当前已是最新版本（${res.after_version}）`
            : `当前版本为 ${res.after_version}，未确认有更新。`,
        });
      }
    } catch (e) {
      setUpgradeNotice({
        kind: "error",
        text: `升级失败：${String(e)}`,
      });
    } finally {
      upgrading.current = false;
      setUpgradingCli(false);
      loadHealth();
      loadModels();
    }
  };

  const saveSettings = async () => {
    setSaving(true);
    setSavedHint("");
    setSettingsError("");
    try {
      const updated = await invoke<DesktopConfig>("update_settings", {
        input: {
          server_url: serverUrl,
          machine_name: machineName,
          cursor_cli_path: cursorPath,
          cursor_api_key: cursorApiKey,
          default_mode: defaultMode,
          default_model: defaultModel.trim() || "auto",
        },
      });
      if (updated.cursor_cli_path === snap.config.cursor_cli_path &&
          updated.cursor_api_key === snap.config.cursor_api_key) {
        loadHealth();
        loadModels();
      } else {
        setSnap((prev) => prev && ({
          ...prev,
          config: {
            ...prev.config,
            cursor_cli_path: updated.cursor_cli_path,
            cursor_api_key: updated.cursor_api_key,
          },
        }));
      }
      setSavedHint("设置已保存");
      window.setTimeout(() => setSavedHint(""), 2500);
    } catch (e) {
      setSettingsError(`保存失败：${String(e)}`);
    } finally {
      setSaving(false);
    }
  };

  const statusLabel: Record<AppSnapshot["status"], string> = {
    unpaired: "未配对",
    connecting: "连接中",
    online: "在线待命",
    reconnecting: "重连中",
  };

  return (
    <div className="layout">
      <aside className="sidebar">
        <div className="brand">
          <div className="brand-mark">嘻</div>
          <div>
            <div className="brand-title">嘻 · 桌面端</div>
            <div className="brand-sub">Cursor 超级 Agent</div>
          </div>
        </div>

        <button
          className={`nav-btn ${tab === "dashboard" ? "active" : ""}`}
          onClick={() => setTab("dashboard")}
        >
          <LayoutDashboard size={16} /> 总览与连接
        </button>
        <button
          className={`nav-btn ${tab === "activity" ? "active" : ""}`}
          onClick={() => setTab("activity")}
        >
          <Activity size={16} /> 任务与日志 ({snap.active_tasks.length})
        </button>
        <button
          className={`nav-btn ${tab === "workspaces" ? "active" : ""}`}
          onClick={() => setTab("workspaces")}
        >
          <FolderOpen size={16} /> 工作区白名单
        </button>
        <button
          className={`nav-btn ${tab === "settings" ? "active" : ""}`}
          onClick={() => setTab("settings")}
        >
          <Settings size={16} /> 引擎与设置
        </button>

        <div className="status-pill">
          <span className={`dot ${snap.status}`} />
          <span>{snap.config.paused ? "已暂停接单" : statusLabel[snap.status]}</span>
        </div>
      </aside>

      <main className="main">
        {tab === "dashboard" && (
          <>
            <div className="page-header">
              <h1 className="page-title">总览与手机连接</h1>
              {snap.status !== "unpaired" && (
                <div className="row">
                  <button className="btn" onClick={togglePause}>
                    {snap.config.paused ? <Play size={14} /> : <Pause size={14} />}
                    {snap.config.paused ? "恢复接单" : "暂停接单"}
                  </button>
                  <button
                    className="btn btn-danger"
                    onClick={() => invoke("unpair_device")}
                  >
                    <Unlink size={14} /> 解除绑定
                  </button>
                </div>
              )}
            </div>

            {snap.status === "unpaired" ? (
              <div className="card">
                <h2 className="card-title">绑定手机「嘻」App</h2>
                <div className="pair-box">
                  <div
                    style={{
                      padding: 12,
                      background: "#fff",
                      border: "1px solid var(--border-dim)",
                      borderRadius: 10,
                    }}
                  >
                    {pair ? (
                      <QRCodeSVG value={pair.qr_payload} size={148} />
                    ) : (
                      <div style={{ width: 148, height: 148, display: "grid", placeItems: "center" }}>
                        <span className="muted">获取中…</span>
                      </div>
                    )}
                  </div>
                  <div>
                    <div className="muted">打开手机 App 第一页签「嘻」，输入下方 6 位配对码即可连上这台电脑：</div>
                    <div className="pair-code">{pair?.code ?? "------"}</div>
                    {pairError && <div className="badge error">{pairError}</div>}
                    <div className="row" style={{ marginTop: 12 }}>
                      <button className="btn" onClick={refreshPairCode}>
                        <RefreshCw size={14} /> 刷新配对码
                      </button>
                    </div>
                  </div>
                </div>
              </div>
            ) : (
              <div className="card">
                <div className="row-between">
                  <div>
                    <h2 className="card-title" style={{ marginBottom: 4 }}>
                      {snap.config.machine_name}
                    </h2>
                    <div className="muted">{snap.status_message}</div>
                  </div>
                  <span className={`badge ${snap.status === "online" ? "ok" : "warn"}`}>
                    {snap.config.paused ? "已暂停" : statusLabel[snap.status]}
                  </span>
                </div>
                <div className="row-between" style={{ marginTop: 14 }}>
                  <div className="muted">
                    默认工作区：<span className="mono">{snap.config.default_cwd || "未设置"}</span>
                  </div>
                  <button className="btn" disabled={savingWorkspace} onClick={pickDefaultWorkspace}>
                    <FolderOpen size={14} /> 修改默认工作区
                  </button>
                </div>
              </div>
            )}

            <div className="card">
              <div className="row-between">
                <div>
                  <h2 className="card-title" style={{ marginBottom: 4 }}>
                    Cursor Agent 引擎状态
                  </h2>
                  <div className="muted">
                    {health?.message ?? "正在检测本机 Cursor Agent CLI…"}
                  </div>
                  {health?.executable && (
                    <div className="mono muted" style={{ marginTop: 4 }}>
                      {health.executable} {health.version ? `(${health.version})` : ""}
                    </div>
                  )}
                </div>
                <div className="row">
                  <span className={`badge ${!health ? "warn" : health.available ? "ok" : "error"}`}>
                    {!health ? "检测中" : health.available ? "已就绪" : "未就绪"}
                  </span>
                  {health && !health.available && health.version && (
                    <button className="btn btn-primary" disabled={upgradingCli} onClick={launchCursorLogin}>
                      <KeyRound size={14} /> 登录 Cursor
                    </button>
                  )}
                  {health?.version && (
                    <button
                      className="btn"
                      disabled={upgradingCli || saving}
                      onClick={upgradeCursorCli}
                    >
                      <ArrowUpCircle size={14} /> {upgradingCli ? "升级中…" : "升级 CLI"}
                    </button>
                  )}
                  <button
                    className="btn"
                    disabled={upgradingCli || !health}
                    onClick={() => {
                      loadHealth();
                      loadModels();
                    }}
                  >
                    <RefreshCw size={14} /> 重新检测
                  </button>
                </div>
              </div>
              {upgradeNotice && (
                <div
                  style={{
                    marginTop: 12,
                    padding: "8px 12px",
                    borderRadius: 8,
                    fontSize: 12,
                    background:
                      upgradeNotice.kind === "ok"
                        ? "#dcfce7"
                        : upgradeNotice.kind === "error"
                          ? "#fee2e2"
                          : "var(--brand-soft)",
                    color:
                      upgradeNotice.kind === "ok"
                        ? "var(--ok)"
                        : upgradeNotice.kind === "error"
                          ? "var(--danger)"
                          : "var(--brand)",
                  }}
                >
                  {upgradeNotice.text}
                </div>
              )}
              <div
                className="row-between"
                style={{
                  marginTop: 14,
                  paddingTop: 12,
                  borderTop: "1px solid var(--border-dim)",
                }}
              >
                <div className="muted">
                  默认执行模型：
                  <strong style={{ color: "var(--text-primary)", marginRight: 6 }}>
                    {currentModelLabel}
                  </strong>
                  <span className="mono">({snap.config.default_model || "auto"})</span>
                </div>
                <button className="btn" onClick={() => setTab("settings")}>
                  <Cpu size={14} /> 切换模型
                </button>
              </div>
            </div>

            {snap.active_tasks.length > 0 && (
              <div className="card">
                <h2 className="card-title">正在执行的任务</h2>
                {snap.active_tasks.map((t) => (
                  <div key={t.task_id} className="list-item">
                    <div>
                      <div style={{ fontWeight: 600, fontSize: 13 }}>{t.prompt_preview}</div>
                      <div className="muted mono">
                        {t.started_at} · {t.workspace}
                      </div>
                    </div>
                    <button
                      className="btn btn-danger"
                      onClick={() => invoke("cancel_running_task", { taskId: t.task_id })}
                    >
                      <Square size={13} /> 停止
                    </button>
                  </div>
                ))}
              </div>
            )}
          </>
        )}

        {tab === "activity" && (
          <>
            <div className="page-header">
              <h1 className="page-title">实时任务与审计流</h1>
            </div>
            <div className="card">
              {snap.activities.length === 0 ? (
                <div className="muted">暂无执行记录。从手机「嘻」页签发一条消息试试。</div>
              ) : (
                snap.activities.map((a) => (
                  <div key={a.id} className="list-item">
                    <div>
                      <div className="row">
                        <span className={`badge ${a.level === "error" ? "error" : a.level === "warn" ? "warn" : ""}`}>
                          {a.ts}
                        </span>
                        <strong style={{ fontSize: 13 }}>{a.title}</strong>
                      </div>
                      {a.detail && (
                        <div className="muted mono" style={{ marginTop: 4 }}>
                          {a.detail}
                        </div>
                      )}
                    </div>
                  </div>
                ))
              )}
            </div>
          </>
        )}

        {tab === "workspaces" && (
          <>
            <div className="page-header">
              <h1 className="page-title">工作区白名单</h1>
              <button className="btn btn-primary" disabled={savingWorkspace} onClick={addWorkspace}>
                <FolderOpen size={14} /> 添加允许目录
              </button>
            </div>

            <div className="card">
              <div className="row-between" style={{ marginBottom: 10 }}>
                <div>
                  <h2 className="card-title" style={{ marginBottom: 2 }}>
                    默认工作区
                  </h2>
                  <div className="muted">
                    手机端新建会话或未指定目录时，Agent 默认在此目录下运行（修改后会自动加入下方白名单）。
                  </div>
                </div>
                <button className="btn btn-primary" disabled={savingWorkspace} onClick={pickDefaultWorkspace}>
                  <FolderOpen size={14} /> 选择目录
                </button>
              </div>
              <div className="row">
                <input
                  className="mono"
                  style={{
                    flex: 1,
                    padding: "9px 12px",
                    borderRadius: 7,
                    border: "1px solid var(--border-dim)",
                  }}
                  value={defaultCwdInput}
                  disabled={savingWorkspace}
                  onChange={(e) => setCwdDraft(e.target.value === snap.config.default_cwd ? null : e.target.value)}
                  placeholder="输入默认工作区路径，例如 D:\GitHub\aiquant"
                />
                <button
                  className="btn"
                  disabled={
                    savingWorkspace || !defaultCwdInput.trim() ||
                    sameWorkspace(defaultCwdInput.trim(), snap.config.default_cwd)
                  }
                  onClick={() => setDefaultWorkspace(defaultCwdInput)}
                >
                  保存默认
                </button>
              </div>
            </div>

            <div className="card">
              <div className="muted" style={{ marginBottom: 12 }}>
                安全护栏：手机端只能访问下方白名单内的目录及其子目录，防止越权修改系统文件。
              </div>
              {snap.config.workspaces.map((dir) => (
                <div key={dir} className="list-item">
                  <div className="mono">{dir}</div>
                  <div className="row">
                    {sameWorkspace(snap.config.default_cwd, dir) ? (
                      <span className="badge ok">默认工作区</span>
                    ) : (
                      <button className="btn" disabled={savingWorkspace} onClick={() => setDefaultWorkspace(dir)}>
                        设为默认
                      </button>
                    )}
                    <button className="btn btn-danger" disabled={savingWorkspace} onClick={() => removeWorkspace(dir)}>
                      <Trash2 size={14} />
                    </button>
                  </div>
                </div>
              ))}
            </div>
          </>
        )}

        {tab === "settings" && (
          <>
            <div className="page-header">
              <h1 className="page-title">引擎与连接设置</h1>
            </div>
            <div className="card">
              <div className="field">
                <div className="row-between" style={{ marginBottom: 6 }}>
                  <label style={{ marginBottom: 0 }}>
                    Cursor 默认执行模型（共 {models.length} 个可用）
                  </label>
                  <button
                    className="btn"
                    style={{ padding: "4px 10px", fontSize: 12 }}
                    disabled={loadingModels}
                    onClick={loadModels}
                  >
                    <RefreshCw size={12} /> {loadingModels ? "拉取中…" : "刷新模型列表"}
                  </button>
                </div>
                <input
                  value={modelSearch}
                  onChange={(e) => setModelSearch(e.target.value)}
                  placeholder="输入关键词快速筛选模型，例如 opus / sonnet / codex / gemini / composer / grok / deepseek"
                  style={{ marginBottom: 8 }}
                />
                <select
                  value={defaultModel}
                  onChange={(e) => setDefaultModel(e.target.value)}
                >
                  {filteredModels.map((m) => (
                    <option key={m.id} value={m.id}>
                      {m.label} ({m.id})
                    </option>
                  ))}
                </select>
                <div className="muted" style={{ marginTop: 6 }}>
                  手机端未指定具体模型（Auto）时，任务默认通过 <span className="mono">--model {defaultModel}</span> 执行。
                  {modelSearch.trim() && ` 当前筛选匹配 ${filteredModels.length} 项。`}
                </div>
              </div>

              <div className="field">
                <label>默认执行模式</label>
                <select
                  value={defaultMode}
                  onChange={(e) => setDefaultMode(e.target.value as ExecMode)}
                >
                  <option value="agent">全权执行（Agent · --force）</option>
                  <option value="plan">先规划方案（Plan · 仅分析不改文件）</option>
                  <option value="ask">只读问答（Ask）</option>
                </select>
              </div>

              <div className="field">
                <label>本机显示名称</label>
                <input value={machineName} onChange={(e) => setMachineName(e.target.value)} />
              </div>

              <div className="field">
                <label>云端中继地址（API Base URL）</label>
                <input value={serverUrl} onChange={(e) => setServerUrl(e.target.value)} />
              </div>

              <div className="field">
                <label>Cursor Agent CLI 自定义路径（留空则自动探测）</label>
                <input
                  value={cursorPath}
                  placeholder="例如 C:\Users\...\AppData\Local\cursor-agent\agent.cmd"
                  onChange={(e) => setCursorPath(e.target.value)}
                />
              </div>

              <div className="field">
                <label>Cursor API Key（可选；留空则使用本机 agent login 登录态）</label>
                <input
                  type="password"
                  value={cursorApiKey}
                  placeholder="key_...（可在 cursor.com/dashboard 创建，或点击总览页「登录 Cursor」）"
                  onChange={(e) => setCursorApiKey(e.target.value)}
                />
              </div>

              <div className="row">
                <button className="btn btn-primary" disabled={saving || upgradingCli} onClick={saveSettings}>
                  {saving ? "保存中…" : "保存并应用"}
                </button>
                {savedHint && <span className="badge ok">{savedHint}</span>}
                {settingsError && <span className="badge error">{settingsError}</span>}
              </div>
            </div>
          </>
        )}
      </main>
    </div>
  );
}
