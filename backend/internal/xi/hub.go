package xi

import (
	"context"
	"encoding/json"
	"hash/fnv"
	"sync"
	"time"
)

// DesktopSender 抽象一条桌面端长连接的发送通道（依赖倒置，便于单测注入内存通道）。
type DesktopSender interface {
	SendFrame(ctx context.Context, frame WSFrame) error
	Close() error
}

// Hub 是三端实时通信的中介者与事件总线（Mediator + Observer Pattern）。
//
// 职责：
//  1. 维护 machineID -> 当前活跃桌面连接（同设备重连自动顶掉旧连接）；
//  2. 维护 sessionID -> 手机 SSE 订阅者集合，广播持久化后的事件；
//  3. 维护 callID -> 同步 RPC 等待通道（Request-Reply Correlation）。
type Hub struct {
	mu       sync.RWMutex
	machines map[string]*desktopEntry
	subs     map[string]map[uint64]chan Event
	nextSub  uint64
	pending  map[string]chan RPCResultPayload

	// 分片锁隔离同一台电脑的连接切换、派发与取消，不持有全局锁等待网络。
	taskLocks [128]sync.Mutex
}

type desktopEntry struct {
	sender DesktopSender
	connID uint64
}

// NewHub 创建一个新的 Hub。
func NewHub() *Hub {
	return &Hub{
		machines: make(map[string]*desktopEntry),
		subs:     make(map[string]map[uint64]chan Event),
		pending:  make(map[string]chan RPCResultPayload),
	}
}

func (h *Hub) lockTasks(machineID string) func() {
	hash := fnv.New32a()
	_, _ = hash.Write([]byte(machineID))
	mu := &h.taskLocks[hash.Sum32()%uint32(len(h.taskLocks))]
	mu.Lock()
	return mu.Unlock
}

func (h *Hub) isCurrent(machineID string, connID uint64) bool {
	h.mu.RLock()
	defer h.mu.RUnlock()
	entry := h.machines[machineID]
	return entry != nil && entry.connID == connID
}

// RegisterDesktop 注册桌面连接，返回唯一 connID 供断连时精确反注册（避免误删新连接）。
func (h *Hub) RegisterDesktop(machineID string, sender DesktopSender) uint64 {
	h.mu.Lock()
	h.nextSub++
	connID := h.nextSub
	prev := h.machines[machineID]
	h.machines[machineID] = &desktopEntry{sender: sender, connID: connID}
	h.mu.Unlock()

	if prev != nil {
		_ = prev.sender.Close()
	}
	return connID
}

// UnregisterDesktop 仅在 connID 匹配当前活跃连接时移除。
func (h *Hub) UnregisterDesktop(machineID string, connID uint64) {
	h.mu.Lock()
	defer h.mu.Unlock()
	cur := h.machines[machineID]
	if cur != nil && cur.connID == connID {
		delete(h.machines, machineID)
	}
}

// DisconnectDesktop 强制断开指定电脑（例如用户在手机端解绑设备）。
func (h *Hub) DisconnectDesktop(machineID string) {
	h.mu.Lock()
	cur := h.machines[machineID]
	delete(h.machines, machineID)
	h.mu.Unlock()
	if cur != nil {
		_ = cur.sender.Close()
	}
}

// IsOnline 判断电脑当前是否在线。
func (h *Hub) IsOnline(machineID string) bool {
	h.mu.RLock()
	_, ok := h.machines[machineID]
	h.mu.RUnlock()
	return ok
}

// SendToDesktop 向指定在线电脑发送一帧消息。
func (h *Hub) SendToDesktop(ctx context.Context, machineID string, frameType FrameType, id string, payload any) error {
	h.mu.RLock()
	entry := h.machines[machineID]
	h.mu.RUnlock()
	if entry == nil {
		return ErrMachineOffline
	}
	var raw json.RawMessage
	if payload != nil {
		b, err := json.Marshal(payload)
		if err != nil {
			return err
		}
		raw = b
	}
	return entry.sender.SendFrame(ctx, WSFrame{
		Type:    frameType,
		ID:      id,
		Payload: raw,
	})
}

// CallRPC 向桌面端发起一次同步 RPC，并等待结果或超时。
func (h *Hub) CallRPC(ctx context.Context, machineID string, call RPCCallPayload, timeout time.Duration) (*RPCResultPayload, error) {
	if timeout <= 0 {
		timeout = 15 * time.Second
	}
	ch := make(chan RPCResultPayload, 1)
	h.mu.Lock()
	h.pending[call.CallID] = ch
	h.mu.Unlock()
	defer func() {
		h.mu.Lock()
		delete(h.pending, call.CallID)
		h.mu.Unlock()
	}()

	if err := h.SendToDesktop(ctx, machineID, FrameRPCCall, call.CallID, call); err != nil {
		return nil, err
	}

	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case res := <-ch:
		return &res, nil
	case <-timer.C:
		return nil, ErrRPCTimeout
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

// ResolveRPC 在桌面端回传 rpc_result 时唤醒对应的调用方。
func (h *Hub) ResolveRPC(res RPCResultPayload) {
	h.mu.RLock()
	ch := h.pending[res.CallID]
	h.mu.RUnlock()
	if ch != nil {
		select {
		case ch <- res:
		default:
		}
	}
}

// Subscribe 合并唤醒信号。通道中的事件并不代表最新 seq，SSE 必须按数据库顺序补拉。
func (h *Hub) Subscribe(sessionID string) (<-chan Event, func()) {
	ch := make(chan Event, 1)
	h.mu.Lock()
	h.nextSub++
	subID := h.nextSub
	if h.subs[sessionID] == nil {
		h.subs[sessionID] = make(map[uint64]chan Event)
	}
	h.subs[sessionID][subID] = ch
	h.mu.Unlock()

	cancel := func() {
		h.mu.Lock()
		if m := h.subs[sessionID]; m != nil {
			delete(m, subID)
			if len(m) == 0 {
				delete(h.subs, sessionID)
			}
		}
		h.mu.Unlock()
	}
	return ch, cancel
}

// PublishEvent 将新事件广播给该会话的所有活跃订阅者（慢订阅者非阻塞跳过，后续通过 after_seq 补拉）。
func (h *Hub) PublishEvent(ev Event) {
	h.mu.RLock()
	m := h.subs[ev.SessionID]
	if len(m) == 0 {
		h.mu.RUnlock()
		return
	}
	channels := make([]chan Event, 0, len(m))
	for _, ch := range m {
		channels = append(channels, ch)
	}
	h.mu.RUnlock()

	for _, ch := range channels {
		select {
		case ch <- ev:
		default:
		}
	}
}
