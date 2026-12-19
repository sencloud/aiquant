package xi

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/sencloud/finme-backend/internal/store"
)

// Repository 定义「嘻」领域的持久化契约（Repository Pattern）。
// 业务层仅依赖该接口，不耦合具体 SQL 实现。
type Repository interface {
	// Pair codes
	CreatePairCode(ctx context.Context, code, pollSecret, machineName, osName, arch string, expiresAt, now int64) error
	ClaimPairCode(ctx context.Context, code string, userID int64, machine *Machine, tokenHash, rawToken string, now int64) error
	PollPairCode(ctx context.Context, code, pollSecret string, now int64) (*PairPollResult, error)
	DeleteExpiredPairCodes(ctx context.Context, now int64) error

	// Machines
	GetMachineByTokenHash(ctx context.Context, tokenHash string) (*Machine, error)
	GetMachine(ctx context.Context, machineID string) (*Machine, error)
	ListMachinesByUser(ctx context.Context, userID int64) ([]Machine, error)
	UpdateMachineHello(ctx context.Context, machineID string, hello HelloPayload, now int64) error
	TouchMachineSeen(ctx context.Context, machineID string, now int64) error
	DeleteMachine(ctx context.Context, userID int64, machineID string) error

	// Sessions
	CreateSession(ctx context.Context, s *Session) error
	GetSession(ctx context.Context, sessionID string) (*Session, error)
	ListSessionsByUser(ctx context.Context, userID int64, limit int) ([]Session, error)
	UpdateSessionConfig(ctx context.Context, sessionID string, title, workspacePath, model string, mode ExecMode, now int64) error
	UpdateSessionEngineChat(ctx context.Context, sessionID, engineChatID string, now int64) error
	SetSessionStatus(ctx context.Context, sessionID string, status SessionStatus, activeTaskID string, now int64) error
	DeleteSession(ctx context.Context, userID int64, sessionID string) error

	// Events
	AppendEvent(ctx context.Context, sessionID, taskID string, kind EventKind, payload json.RawMessage, now int64) (*Event, error)
	ListEventsAfter(ctx context.Context, sessionID string, afterSeq int64, limit int) ([]Event, error)

	// Files
	CreateFile(ctx context.Context, f *FileRecord) error
	GetFile(ctx context.Context, fileID string) (*FileRecord, error)
}

// SQLiteRepo 是 Repository 的 SQLite 实现。
type SQLiteRepo struct {
	st *store.Store
}

// NewSQLiteRepo 创建基于现有 store.Store 的仓库实例。
func NewSQLiteRepo(st *store.Store) *SQLiteRepo {
	return &SQLiteRepo{st: st}
}

func (r *SQLiteRepo) CreatePairCode(ctx context.Context, code, pollSecret, machineName, osName, arch string, expiresAt, now int64) error {
	_, err := r.st.DB.ExecContext(ctx, `
		INSERT INTO xi_pair_codes (code, poll_secret, machine_name, os, arch, expires_at, created_at)
		VALUES (?, ?, ?, ?, ?, ?, ?)
	`, code, pollSecret, machineName, osName, arch, expiresAt, now)
	return err
}

func (r *SQLiteRepo) ClaimPairCode(ctx context.Context, code string, userID int64, machine *Machine, tokenHash, rawToken string, now int64) error {
	tx, err := r.st.DB.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()

	var (
		machineName   string
		osName        string
		arch          string
		claimedUserID sql.NullInt64
		expiresAt     int64
	)
	err = tx.QueryRowContext(ctx, `
		SELECT machine_name, os, arch, claimed_user_id, expires_at
		FROM xi_pair_codes WHERE code = ?
	`, code).Scan(&machineName, &osName, &arch, &claimedUserID, &expiresAt)
	if errors.Is(err, sql.ErrNoRows) {
		return ErrNotFound
	}
	if err != nil {
		return err
	}
	if claimedUserID.Valid {
		return ErrPairAlreadyUsed
	}
	if expiresAt < now {
		return ErrPairExpired
	}

	if machine.Name == "" {
		machine.Name = machineName
	}
	machine.OS = osName
	machine.Arch = arch
	machine.UserID = userID
	machine.LastSeenAt = now
	machine.CreatedAt = now

	_, err = tx.ExecContext(ctx, `
		INSERT INTO xi_machines (id, user_id, name, os, arch, token_hash, default_cwd, workspaces_json, models_json, agent_version, paused, last_seen_at, created_at)
		VALUES (?, ?, ?, ?, ?, ?, '', '[]', '[]', '', 0, ?, ?)
	`, machine.ID, userID, machine.Name, machine.OS, machine.Arch, tokenHash, now, now)
	if err != nil {
		return err
	}

	_, err = tx.ExecContext(ctx, `
		UPDATE xi_pair_codes
		SET claimed_user_id = ?, machine_id = ?, issued_token = ?
		WHERE code = ?
	`, userID, machine.ID, rawToken, code)
	if err != nil {
		return err
	}

	return tx.Commit()
}

func (r *SQLiteRepo) PollPairCode(ctx context.Context, code, pollSecret string, now int64) (*PairPollResult, error) {
	tx, err := r.st.DB.BeginTx(ctx, nil)
	if err != nil {
		return nil, err
	}
	defer func() { _ = tx.Rollback() }()

	var (
		storedSecret  string
		claimedUserID sql.NullInt64
		machineID     sql.NullString
		issuedToken   string
		expiresAt     int64
	)
	err = tx.QueryRowContext(ctx, `
		SELECT poll_secret, claimed_user_id, machine_id, issued_token, expires_at
		FROM xi_pair_codes WHERE code = ?
	`, code).Scan(&storedSecret, &claimedUserID, &machineID, &issuedToken, &expiresAt)
	if errors.Is(err, sql.ErrNoRows) {
		return &PairPollResult{Status: "expired"}, nil
	}
	if err != nil {
		return nil, err
	}
	if storedSecret != pollSecret {
		return nil, ErrForbidden
	}
	if claimedUserID.Valid && machineID.Valid && issuedToken != "" {
		// 一次性取走明文 token 后立即删除记录，防止二次窃取。
		if _, err := tx.ExecContext(ctx, `DELETE FROM xi_pair_codes WHERE code = ?`, code); err != nil {
			return nil, err
		}
		if err := tx.Commit(); err != nil {
			return nil, err
		}
		return &PairPollResult{
			Status:       "claimed",
			MachineID:    machineID.String,
			MachineToken: issuedToken,
		}, nil
	}
	if expiresAt < now {
		_, _ = tx.ExecContext(ctx, `DELETE FROM xi_pair_codes WHERE code = ?`, code)
		_ = tx.Commit()
		return &PairPollResult{Status: "expired"}, nil
	}
	return &PairPollResult{Status: "pending"}, nil
}

func (r *SQLiteRepo) DeleteExpiredPairCodes(ctx context.Context, now int64) error {
	_, err := r.st.DB.ExecContext(ctx, `DELETE FROM xi_pair_codes WHERE expires_at < ?`, now)
	return err
}

func (r *SQLiteRepo) GetMachineByTokenHash(ctx context.Context, tokenHash string) (*Machine, error) {
	row := r.st.DB.QueryRowContext(ctx, `
		SELECT id, user_id, name, os, arch, default_cwd, workspaces_json, models_json, agent_version, paused, last_seen_at, created_at
		FROM xi_machines WHERE token_hash = ?
	`, tokenHash)
	return scanMachine(row)
}

func (r *SQLiteRepo) GetMachine(ctx context.Context, machineID string) (*Machine, error) {
	row := r.st.DB.QueryRowContext(ctx, `
		SELECT id, user_id, name, os, arch, default_cwd, workspaces_json, models_json, agent_version, paused, last_seen_at, created_at
		FROM xi_machines WHERE id = ?
	`, machineID)
	return scanMachine(row)
}

func (r *SQLiteRepo) ListMachinesByUser(ctx context.Context, userID int64) ([]Machine, error) {
	rows, err := r.st.DB.QueryContext(ctx, `
		SELECT id, user_id, name, os, arch, default_cwd, workspaces_json, models_json, agent_version, paused, last_seen_at, created_at
		FROM xi_machines WHERE user_id = ?
		ORDER BY created_at DESC
	`, userID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make([]Machine, 0)
	for rows.Next() {
		m, err := scanMachine(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, *m)
	}
	return out, rows.Err()
}

func (r *SQLiteRepo) UpdateMachineHello(ctx context.Context, machineID string, hello HelloPayload, now int64) error {
	wsJSON, _ := json.Marshal(nonNilStrings(hello.Workspaces))
	modelsJSON, _ := json.Marshal(nonNilStrings(hello.Models))
	pausedInt := 0
	if hello.Paused {
		pausedInt = 1
	}
	_, err := r.st.DB.ExecContext(ctx, `
		UPDATE xi_machines
		SET name = CASE WHEN ? != '' THEN ? ELSE name END,
		    os = CASE WHEN ? != '' THEN ? ELSE os END,
		    arch = CASE WHEN ? != '' THEN ? ELSE arch END,
		    default_cwd = ?,
		    workspaces_json = ?,
		    models_json = ?,
		    agent_version = ?,
		    paused = ?,
		    last_seen_at = ?
		WHERE id = ?
	`, hello.Name, hello.Name, hello.OS, hello.OS, hello.Arch, hello.Arch,
		hello.DefaultCwd, string(wsJSON), string(modelsJSON), hello.AgentVersion, pausedInt, now, machineID)
	return err
}

func (r *SQLiteRepo) TouchMachineSeen(ctx context.Context, machineID string, now int64) error {
	_, err := r.st.DB.ExecContext(ctx, `UPDATE xi_machines SET last_seen_at = ? WHERE id = ?`, now, machineID)
	return err
}

func (r *SQLiteRepo) DeleteMachine(ctx context.Context, userID int64, machineID string) error {
	res, err := r.st.DB.ExecContext(ctx, `DELETE FROM xi_machines WHERE id = ? AND user_id = ?`, machineID, userID)
	if err != nil {
		return err
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return ErrNotFound
	}
	return nil
}

func (r *SQLiteRepo) CreateSession(ctx context.Context, s *Session) error {
	_, err := r.st.DB.ExecContext(ctx, `
		INSERT INTO xi_sessions (id, user_id, machine_id, title, workspace_path, engine, model, mode, engine_chat_id, active_task_id, status, updated_at, created_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
	`, s.ID, s.UserID, s.MachineID, s.Title, s.WorkspacePath, s.Engine, s.Model, string(s.Mode), s.EngineChatID, s.ActiveTaskID, string(s.Status), s.UpdatedAt, s.CreatedAt)
	return err
}

func (r *SQLiteRepo) GetSession(ctx context.Context, sessionID string) (*Session, error) {
	row := r.st.DB.QueryRowContext(ctx, `
		SELECT s.id, s.user_id, s.machine_id, COALESCE(m.name, ''), s.title, s.workspace_path, s.engine, s.model, s.mode, s.engine_chat_id, s.active_task_id, s.status, s.updated_at, s.created_at
		FROM xi_sessions s
		LEFT JOIN xi_machines m ON m.id = s.machine_id
		WHERE s.id = ?
	`, sessionID)
	return scanSession(row)
}

func (r *SQLiteRepo) ListSessionsByUser(ctx context.Context, userID int64, limit int) ([]Session, error) {
	if limit <= 0 || limit > 200 {
		limit = 50
	}
	rows, err := r.st.DB.QueryContext(ctx, `
		SELECT s.id, s.user_id, s.machine_id, COALESCE(m.name, ''), s.title, s.workspace_path, s.engine, s.model, s.mode, s.engine_chat_id, s.active_task_id, s.status, s.updated_at, s.created_at
		FROM xi_sessions s
		LEFT JOIN xi_machines m ON m.id = s.machine_id
		WHERE s.user_id = ?
		ORDER BY s.updated_at DESC
		LIMIT ?
	`, userID, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make([]Session, 0)
	for rows.Next() {
		s, err := scanSession(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, *s)
	}
	return out, rows.Err()
}

func (r *SQLiteRepo) UpdateSessionConfig(ctx context.Context, sessionID string, title, workspacePath, model string, mode ExecMode, now int64) error {
	_, err := r.st.DB.ExecContext(ctx, `
		UPDATE xi_sessions
		SET title = ?, workspace_path = ?, model = ?, mode = ?, updated_at = ?
		WHERE id = ?
	`, title, workspacePath, model, string(mode), now, sessionID)
	return err
}

func (r *SQLiteRepo) UpdateSessionEngineChat(ctx context.Context, sessionID, engineChatID string, now int64) error {
	_, err := r.st.DB.ExecContext(ctx, `
		UPDATE xi_sessions SET engine_chat_id = ?, updated_at = ? WHERE id = ?
	`, engineChatID, now, sessionID)
	return err
}

func (r *SQLiteRepo) SetSessionStatus(ctx context.Context, sessionID string, status SessionStatus, activeTaskID string, now int64) error {
	_, err := r.st.DB.ExecContext(ctx, `
		UPDATE xi_sessions SET status = ?, active_task_id = ?, updated_at = ? WHERE id = ?
	`, string(status), activeTaskID, now, sessionID)
	return err
}

func (r *SQLiteRepo) DeleteSession(ctx context.Context, userID int64, sessionID string) error {
	res, err := r.st.DB.ExecContext(ctx, `DELETE FROM xi_sessions WHERE id = ? AND user_id = ?`, sessionID, userID)
	if err != nil {
		return err
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return ErrNotFound
	}
	return nil
}

func (r *SQLiteRepo) AppendEvent(ctx context.Context, sessionID, taskID string, kind EventKind, payload json.RawMessage, now int64) (*Event, error) {
	if len(payload) == 0 {
		payload = json.RawMessage(`{}`)
	}
	res, err := r.st.DB.ExecContext(ctx, `
		INSERT INTO xi_events (session_id, task_id, kind, payload_json, created_at)
		VALUES (?, ?, ?, ?, ?)
	`, sessionID, taskID, string(kind), string(payload), now)
	if err != nil {
		return nil, err
	}
	seq, err := res.LastInsertId()
	if err != nil {
		return nil, fmt.Errorf("append event last insert id: %w", err)
	}
	return &Event{
		Seq:       seq,
		SessionID: sessionID,
		TaskID:    taskID,
		Kind:      kind,
		Data:      payload,
		CreatedAt: now,
	}, nil
}

func (r *SQLiteRepo) ListEventsAfter(ctx context.Context, sessionID string, afterSeq int64, limit int) ([]Event, error) {
	if limit <= 0 || limit > 1000 {
		limit = 500
	}
	rows, err := r.st.DB.QueryContext(ctx, `
		SELECT seq, session_id, task_id, kind, payload_json, created_at
		FROM xi_events
		WHERE session_id = ? AND seq > ?
		ORDER BY seq ASC
		LIMIT ?
	`, sessionID, afterSeq, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	out := make([]Event, 0)
	for rows.Next() {
		var (
			ev      Event
			kindStr string
			raw     string
		)
		if err := rows.Scan(&ev.Seq, &ev.SessionID, &ev.TaskID, &kindStr, &raw, &ev.CreatedAt); err != nil {
			return nil, err
		}
		ev.Kind = EventKind(kindStr)
		ev.Data = json.RawMessage(raw)
		out = append(out, ev)
	}
	return out, rows.Err()
}

func (r *SQLiteRepo) CreateFile(ctx context.Context, f *FileRecord) error {
	_, err := r.st.DB.ExecContext(ctx, `
		INSERT INTO xi_files (id, user_id, session_id, filename, mime_type, size_bytes, disk_path, created_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?)
	`, f.ID, f.UserID, f.SessionID, f.Filename, f.MimeType, f.SizeBytes, f.DiskPath, f.CreatedAt)
	return err
}

func (r *SQLiteRepo) GetFile(ctx context.Context, fileID string) (*FileRecord, error) {
	var f FileRecord
	err := r.st.DB.QueryRowContext(ctx, `
		SELECT id, user_id, session_id, filename, mime_type, size_bytes, disk_path, created_at
		FROM xi_files WHERE id = ?
	`, fileID).Scan(&f.ID, &f.UserID, &f.SessionID, &f.Filename, &f.MimeType, &f.SizeBytes, &f.DiskPath, &f.CreatedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrNotFound
	}
	if err != nil {
		return nil, err
	}
	return &f, nil
}

type rowScanner interface {
	Scan(dest ...any) error
}

func scanMachine(sc rowScanner) (*Machine, error) {
	var (
		m          Machine
		wsJSON     string
		modelsJSON string
		pausedInt  int
	)
	err := sc.Scan(
		&m.ID, &m.UserID, &m.Name, &m.OS, &m.Arch,
		&m.DefaultCwd, &wsJSON, &modelsJSON, &m.AgentVersion,
		&pausedInt, &m.LastSeenAt, &m.CreatedAt,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrNotFound
	}
	if err != nil {
		return nil, err
	}
	m.Paused = pausedInt != 0
	_ = json.Unmarshal([]byte(wsJSON), &m.Workspaces)
	_ = json.Unmarshal([]byte(modelsJSON), &m.Models)
	m.Workspaces = nonNilStrings(m.Workspaces)
	m.Models = nonNilStrings(m.Models)
	return &m, nil
}

func scanSession(sc rowScanner) (*Session, error) {
	var (
		s         Session
		modeStr   string
		statusStr string
	)
	err := sc.Scan(
		&s.ID, &s.UserID, &s.MachineID, &s.MachineName,
		&s.Title, &s.WorkspacePath, &s.Engine, &s.Model,
		&modeStr, &s.EngineChatID, &s.ActiveTaskID, &statusStr,
		&s.UpdatedAt, &s.CreatedAt,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, ErrNotFound
	}
	if err != nil {
		return nil, err
	}
	s.Mode = ExecMode(modeStr)
	s.Status = SessionStatus(statusStr)
	return &s, nil
}

func nonNilStrings(in []string) []string {
	if in == nil {
		return []string{}
	}
	return in
}

func nowMillis() int64 {
	return time.Now().UnixMilli()
}
