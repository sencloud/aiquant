package xi

import (
	"context"
	"encoding/json"
)

// DesktopConnection 持有本连接注册前的快照。仅 WS 读循环顺序调用 Sync，
// 旧版桌面没有 task_sync 时不据断线推断任务终态。
type DesktopConnection struct {
	svc       *Service
	machineID string
	connID    uint64
	before    []TaskRef
	synced    bool
}

func (s *Service) RegisterDesktop(ctx context.Context, machineID string, sender DesktopSender) (*DesktopConnection, error) {
	unlock := s.hub.lockTasks(machineID)
	defer unlock()
	before, err := s.repo.RunningTasks(ctx, machineID)
	if err != nil {
		return nil, err
	}
	id := s.hub.RegisterDesktop(machineID, sender)
	return &DesktopConnection{svc: s, machineID: machineID, connID: id, before: before}, nil
}

func (c *DesktopConnection) Unregister() {
	c.svc.hub.UnregisterDesktop(c.machineID, c.connID)
}

func (c *DesktopConnection) Sync(ctx context.Context, payload TaskSyncPayload) error {
	if c.synced {
		return nil
	}
	if payload.Tasks == nil {
		return ErrInvalidInput
	}
	reported := make(map[TaskRef]bool, len(payload.Tasks))
	for _, task := range payload.Tasks {
		if task.SessionID == "" || task.TaskID == "" {
			return ErrInvalidInput
		}
		reported[task] = true
	}

	s := c.svc
	unlock := s.hub.lockTasks(c.machineID)
	defer unlock()
	if !s.hub.isCurrent(c.machineID, c.connID) {
		return ErrMachineOffline
	}
	for _, task := range c.before {
		if reported[task] {
			continue
		}
		// 若重放已结单、云端已取消或换成了新任务，数据库 CAS 将忽略本次中断。
		_, err := s.applyTaskEvent(ctx, c.machineID, TaskEventPayload{
			SessionID: task.SessionID, TaskID: task.TaskID, Kind: EventTaskError,
			Data: json.RawMessage(`{"message":"电脑重连后未找到执行中的任务，任务已中断"}`),
		})
		if err != nil {
			return err
		}
	}
	if len(reported) > 0 {
		running, err := s.repo.RunningTasks(ctx, c.machineID)
		if err != nil {
			return err
		}
		for _, task := range running {
			delete(reported, task)
		}
		for task := range reported {
			if err := s.hub.SendToDesktop(ctx, c.machineID, FrameCancelTask, task.TaskID, task); err != nil {
				return err
			}
		}
	}
	c.synced = true
	c.before = nil
	return nil
}
