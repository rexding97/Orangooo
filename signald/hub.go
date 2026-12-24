package main

import (
	"sync"
	"time"
)

const (
	maxInvitesPerDevice = 8
	maxGuestsPerInvite  = 8
	maxInvites          = 10_000
	sweepInterval       = time.Minute
	// sendQueue 是每个连接最多积压的消息数；积压满说明对方已收不动。
	sendQueue = 64
)

// session 是一个已认证的连接。watch 由 hub 的锁保护。
type session struct {
	id    string
	watch map[string]struct{}
	out   chan []byte
	// closeWith 断开连接；会等网络，不得在持有 hub 锁时直接调用。
	closeWith func(code int, reason string)
}

func (s *session) send(msg []byte) bool {
	select {
	case s.out <- msg:
		return true
	default:
		go s.closeWith(closePolicy, "slow_consumer")
		return false
	}
}

// invite 是一次配对邀请，只存在内存里。
type invite struct {
	owner   string
	expires time.Time
	guests  map[string]struct{} // 敲过门的设备，邀请有效期内可与 owner 互发信令
}

// hub 保存全部在线状态。所有内容都只在内存，重启即清空。
type hub struct {
	now      func() time.Time
	stunPort int

	mu        sync.Mutex
	sessions  map[string]*session
	invites   map[string]*invite            // 口令摘要 → 邀请
	byOwner   map[string]map[string]*invite // 设备 → 它开的邀请
	limiter   *windowLimiter
	lastSweep time.Time
	closed    bool
}

func newHub(now func() time.Time, perMinute int) *hub {
	return &hub{
		now:       now,
		sessions:  make(map[string]*session),
		invites:   make(map[string]*invite),
		byOwner:   make(map[string]map[string]*invite),
		limiter:   newWindowLimiter(perMinute, time.Minute),
		lastSweep: now(),
	}
}

func (h *hub) mutual(a, b *session) bool {
	if a == nil || b == nil {
		return false
	}
	_, ab := a.watch[b.id]
	_, ba := b.watch[a.id]
	return ab && ba
}

// mutualPeers 返回与 s 互相关注且在线的设备。
func (h *hub) mutualPeers(s *session) map[string]*session {
	peers := make(map[string]*session)
	if s == nil {
		return peers
	}
	for id := range s.watch {
		if peer := h.sessions[id]; h.mutual(s, peer) {
			peers[id] = peer
		}
	}
	return peers
}

func presence(id string, online bool) []byte {
	return encode(presenceMessage{Type: "presence", DeviceID: id, Online: online})
}

// notifyChange 把互相关注关系的变化告诉对方。
func notifyChange(id string, before, after map[string]*session) {
	for peerID, peer := range after {
		if before[peerID] == nil {
			peer.send(presence(id, true))
		}
	}
	for peerID, peer := range before {
		if after[peerID] == nil {
			peer.send(presence(id, false))
		}
	}
}

// register 登记新连接并放入 ready；同一设备的旧连接被顶替。
func (h *hub) register(s *session) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.closed {
		return false
	}
	h.sweep()
	old := h.sessions[s.id]
	before := h.mutualPeers(old)
	h.sessions[s.id] = s
	after := h.mutualPeers(s)
	online := make([]string, 0, len(after))
	for id := range after {
		online = append(online, id)
	}
	s.send(encode(readyMessage{
		Type: "ready", ServerTimeMs: h.now().UnixMilli(), StunPort: h.stunPort, Online: online,
	}))
	notifyChange(s.id, before, after)
	if old != nil {
		go old.closeWith(closeReplaced, "replaced")
	}
	return true
}

func (h *hub) unregister(s *session) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.sessions[s.id] != s {
		return // 已被新连接顶替
	}
	before := h.mutualPeers(s)
	delete(h.sessions, s.id)
	notifyChange(s.id, before, nil)
}

// closeAll 用于停机。
func (h *hub) closeAll() {
	h.mu.Lock()
	h.closed = true
	all := make([]*session, 0, len(h.sessions))
	for _, s := range h.sessions {
		all = append(all, s)
	}
	h.mu.Unlock()
	var wg sync.WaitGroup
	for _, s := range all {
		wg.Go(func() { s.closeWith(closeGoingAway, "shutdown") })
	}
	wg.Wait()
}

// allow 给设备记一条消息。计数跟设备走，重连不会清零。
func (h *hub) allow(s *session) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.sweep()
	return h.limiter.allow(s.id, h.now())
}

// setWatch 整体替换关注列表。
func (h *hub) setWatch(s *session, watch map[string]struct{}) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.sessions[s.id] != s {
		return
	}
	before := h.mutualPeers(s)
	s.watch = watch
	after := h.mutualPeers(s)
	notifyChange(s.id, before, after)
	for id := range after {
		if before[id] == nil {
			s.send(presence(id, true))
		}
	}
}

// signal 转发信令，返回错误码；空串表示成功。
// 没有关系、不存在、离线都返回 peer_offline，不让人借此探测谁在线。
func (h *hub) signal(s *session, to string, body []byte) string {
	h.mu.Lock()
	defer h.mu.Unlock()
	peer := h.sessions[to]
	if h.sessions[s.id] != s || peer == nil || (!h.mutual(s, peer) && !h.paired(s.id, to)) {
		return errPeerOffline
	}
	if !peer.send(encode(forwardMessage{Type: "signal", From: s.id, Body: body})) {
		return errPeerOffline
	}
	return ""
}

func (h *hub) paired(a, b string) bool {
	now := h.now()
	for _, pair := range [2][2]string{{a, b}, {b, a}} {
		for _, inv := range h.byOwner[pair[0]] {
			if _, ok := inv.guests[pair[1]]; ok && now.Before(inv.expires) {
				return true
			}
		}
	}
	return false
}

func (h *hub) openInvite(s *session, tokenHash string, ttl time.Duration) string {
	h.mu.Lock()
	defer h.mu.Unlock()
	expires := h.now().Add(ttl)
	for hash := range h.byOwner[s.id] {
		h.liveInvite(hash) // 清掉自己过期的，免得占名额
	}
	if inv := h.liveInvite(tokenHash); inv != nil {
		if inv.owner != s.id {
			return errBadRequest
		}
		inv.expires = expires
		return ""
	}
	if len(h.byOwner[s.id]) >= maxInvitesPerDevice || len(h.invites) >= maxInvites {
		return errRateLimited
	}
	inv := &invite{owner: s.id, expires: expires, guests: make(map[string]struct{})}
	h.invites[tokenHash] = inv
	if h.byOwner[s.id] == nil {
		h.byOwner[s.id] = make(map[string]*invite)
	}
	h.byOwner[s.id][tokenHash] = inv
	return ""
}

// closeInvite 可重复调用；不是自己的邀请时什么也不做。
func (h *hub) closeInvite(s *session, tokenHash string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if inv := h.invites[tokenHash]; inv != nil && inv.owner == s.id {
		h.dropInvite(tokenHash, inv)
	}
}

func (h *hub) knock(s *session, tokenHash string, body []byte) string {
	h.mu.Lock()
	defer h.mu.Unlock()
	inv := h.liveInvite(tokenHash)
	if inv == nil {
		return errInviteExpired
	}
	if inv.owner == s.id {
		return errBadRequest
	}
	owner := h.sessions[inv.owner]
	if owner == nil || h.sessions[s.id] != s {
		return errPeerOffline
	}
	_, again := inv.guests[s.id]
	if !again && len(inv.guests) >= maxGuestsPerInvite {
		return errRateLimited
	}
	if !owner.send(encode(forwardMessage{Type: "knock", From: s.id, TokenHash: tokenHash, Body: body})) {
		return errPeerOffline
	}
	inv.guests[s.id] = struct{}{}
	return ""
}

func (h *hub) liveInvite(tokenHash string) *invite {
	inv := h.invites[tokenHash]
	if inv != nil && !h.now().Before(inv.expires) {
		h.dropInvite(tokenHash, inv)
		return nil
	}
	return inv
}

func (h *hub) dropInvite(tokenHash string, inv *invite) {
	delete(h.invites, tokenHash)
	delete(h.byOwner[inv.owner], tokenHash)
	if len(h.byOwner[inv.owner]) == 0 {
		delete(h.byOwner, inv.owner)
	}
}

// sweep 定期清掉过期的邀请和限流记录，内存不会一直涨。
func (h *hub) sweep() {
	now := h.now()
	if now.Sub(h.lastSweep) < sweepInterval {
		return
	}
	h.lastSweep = now
	h.limiter.sweep(now)
	for hash := range h.invites {
		h.liveInvite(hash)
	}
}
