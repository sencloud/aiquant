package xi

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"

	"github.com/jmoiron/sqlx"
)

// StartTask 先用条件更新抢占会话，再在同一事务中写入首条消息。
// SQLite 事务的第一条语句即为写操作，避免并发读事务升级写锁。
func (r *SQLiteRepo) StartTask(ctx context.Context, sess *Session, taskID string, payload json.RawMessage, now int64) (*Event, error) {
	ev := &Event{SessionID: sess.ID, TaskID: taskID, Kind: EventUserMsg, Data: payload, CreatedAt: now}
	err := r.st.Tx(ctx, func(tx *sqlx.Tx) error {
		err := tx.QueryRowContext(ctx, `
			UPDATE xi_sessions SET status = 'running', active_task_id = ?, updated_at = ?,
			    title = CASE WHEN title = '新任务' THEN ? ELSE title END, model = ?, mode = ?
			WHERE id = ? AND user_id = ? AND machine_id = ? AND status <> 'running' AND active_task_id = ''
			RETURNING engine_chat_id, workspace_path
		`, taskID, now, sess.Title, sess.Model, sess.Mode, sess.ID, sess.UserID, sess.MachineID).
			Scan(&sess.EngineChatID, &sess.WorkspacePath)
		if errors.Is(err, sql.ErrNoRows) {
			return ErrSessionBusy
		}
		if err != nil {
			return err
		}
		return tx.QueryRowContext(ctx, `
			INSERT INTO xi_events (session_id, task_id, kind, payload_json, created_at)
			VALUES (?, ?, ?, ?, ?) RETURNING seq
		`, ev.SessionID, taskID, ev.Kind, string(payload), now).Scan(&ev.Seq)
	})
	if err != nil {
		return nil, err
	}
	return ev, nil
}

// ApplyTaskEvent 仅接受该电脑当前活跃任务的事件。迟到或重放返回 (nil, nil)，
// 终态与会话解锁必须一起提交，提交失败时上层不得广播或 ACK。
func (r *SQLiteRepo) ApplyTaskEvent(ctx context.Context, machineID string, p TaskEventPayload, now int64) (*Event, error) {
	if p.TaskID == "" {
		return nil, nil
	}
	if len(p.Data) == 0 {
		p.Data = json.RawMessage(`{}`)
	}
	var ev *Event
	err := r.st.Tx(ctx, func(tx *sqlx.Tx) error {
		var seq int64
		err := tx.QueryRowContext(ctx, `
			INSERT INTO xi_events (session_id, task_id, kind, payload_json, created_at, event_id)
			SELECT id, active_task_id, ?, ?, ?, NULLIF(?, '')
			FROM xi_sessions WHERE id = ? AND machine_id = ? AND status = 'running' AND active_task_id = ?
			ON CONFLICT(session_id, task_id, event_id) WHERE event_id IS NOT NULL DO NOTHING
			RETURNING seq
		`, p.Kind, string(p.Data), now, p.EventID, p.SessionID, machineID, p.TaskID).Scan(&seq)
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		ev = &Event{Seq: seq, SessionID: p.SessionID, TaskID: p.TaskID, Kind: p.Kind, Data: p.Data, CreatedAt: now}
		if !p.Kind.IsTerminal() {
			return nil
		}
		status := SessionIdle
		if p.Kind == EventTaskError {
			status = SessionError
		}
		res, err := tx.ExecContext(ctx, `
			UPDATE xi_sessions SET status = ?, active_task_id = '', updated_at = ?
			WHERE id = ? AND machine_id = ? AND status = 'running' AND active_task_id = ?
		`, status, now, p.SessionID, machineID, p.TaskID)
		if err != nil {
			return err
		}
		n, err := res.RowsAffected()
		if err != nil {
			return err
		}
		if n != 1 {
			return fmt.Errorf("xi: terminal event updated %d sessions", n)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return ev, nil
}

func (r *SQLiteRepo) TerminalEvent(ctx context.Context, sessionID, taskID string) (*Event, error) {
	ev, err := scanEvent(r.st.DB.QueryRowContext(ctx, `
		SELECT seq, session_id, task_id, kind, payload_json, created_at
		FROM xi_events WHERE session_id = ? AND (? = '' OR task_id = ?)
		  AND kind IN ('task_done', 'task_error', 'task_cancelled')
		ORDER BY seq DESC LIMIT 1
	`, sessionID, taskID, taskID))
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	return ev, err
}

func scanEvent(row rowScanner) (*Event, error) {
	var ev Event
	var raw string
	if err := row.Scan(&ev.Seq, &ev.SessionID, &ev.TaskID, &ev.Kind, &raw, &ev.CreatedAt); err != nil {
		return nil, err
	}
	ev.Data = json.RawMessage(raw)
	return &ev, nil
}

func (r *SQLiteRepo) RunningTasks(ctx context.Context, machineID string) ([]TaskRef, error) {
	rows, err := r.st.DB.QueryContext(ctx, `
		SELECT id, active_task_id FROM xi_sessions
		WHERE machine_id = ? AND status = 'running' AND active_task_id <> ''
	`, machineID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var tasks []TaskRef
	for rows.Next() {
		var task TaskRef
		if err := rows.Scan(&task.SessionID, &task.TaskID); err != nil {
			return nil, err
		}
		tasks = append(tasks, task)
	}
	return tasks, rows.Err()
}

// CompleteArtifactRetry 只替换指定的失败卡片，保持原序号及任务终态不变。
func (r *SQLiteRepo) CompleteArtifactRetry(ctx context.Context, machineID, taskID, retryID string, file *FileRecord) error {
	res, err := r.st.DB.ExecContext(ctx, `
		UPDATE xi_events SET payload_json = json_object(
			'file_id', ?, 'filename', ?, 'mime_type', ?, 'size_bytes', ?, 'retry_id', ?)
		WHERE session_id = ? AND task_id = ? AND kind = 'artifact'
		  AND json_extract(payload_json, '$.retry_id') = ?
		  AND (json_extract(payload_json, '$.delivery_error') IS NOT NULL
		       OR json_extract(payload_json, '$.file_id') = ?)
		  AND EXISTS (SELECT 1 FROM xi_sessions WHERE id = ? AND machine_id = ? AND user_id = ?)
	`, file.ID, file.Filename, file.MimeType, file.SizeBytes, retryID, file.SessionID, taskID,
		retryID, file.ID, file.SessionID, machineID, file.UserID)
	if err != nil {
		return err
	}
	n, err := res.RowsAffected()
	if err == nil && n == 0 {
		return ErrNotFound
	}
	return err
}
