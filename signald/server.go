package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/json"
	"log"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/coder/websocket"
)

// 关闭码。4401、4409 是与手机端约定的。
const (
	closeGoingAway  = 1001
	closePolicy     = 1008
	closeAuthFailed = 4401
	closeReplaced   = 4409
)

type config struct {
	AccessKey      string
	TrustedProxies []netip.Prefix
	StunPort       int

	MaxConnsPerIP  int           // 同一来源同时在线的连接数
	MaxConns       int           // 全部连接数
	MaxDialsPerMin int           // 同一来源每分钟新建的连接数
	MsgsPerMin     int           // 每设备每分钟消息数
	AuthTimeout    time.Duration // 连上后多久没认证就断开
	IdleTimeout    time.Duration // 多久没有任何消息就断开
	WriteTimeout   time.Duration

	Now func() time.Time
}

func defaultConfig() config {
	return config{
		MaxConnsPerIP:  20,
		MaxConns:       2000,
		MaxDialsPerMin: 60,
		MsgsPerMin:     60,
		AuthTimeout:    5 * time.Second,
		IdleTimeout:    10 * time.Minute,
		WriteTimeout:   10 * time.Second,
		Now:            time.Now,
	}
}

type server struct {
	cfg    config
	hub    *hub
	logger *log.Logger

	mu        sync.Mutex
	conns     map[string]int
	total     int
	dials     *windowLimiter
	lastSweep time.Time
}

func newServer(cfg config, logger *log.Logger) *server {
	h := newHub(cfg.Now, cfg.MsgsPerMin)
	h.stunPort = cfg.StunPort
	return &server{
		cfg: cfg, hub: h, logger: logger,
		conns: make(map[string]int), dials: newWindowLimiter(cfg.MaxDialsPerMin, time.Minute),
		lastSweep: cfg.Now(),
	}
}

func (s *server) handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"ok":true,"version":"` + version + `"}`))
	})
	mux.HandleFunc("GET /v1/ws", s.handleWS)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		defer func() {
			if recover() != nil {
				// 标准库默认会把来源地址和堆栈写进日志，这里只留一个标记。
				s.logger.Print("msg=internal_error")
				panic(http.ErrAbortHandler)
			}
		}()
		mux.ServeHTTP(w, r)
	})
}

// acquire 占用一个连接名额；返回的 release 必须调用一次。
func (s *server) acquire(key string) (release func(), ok bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := s.cfg.Now()
	if now.Sub(s.lastSweep) >= sweepInterval {
		s.lastSweep = now
		s.dials.sweep(now)
	}
	if !s.dials.allow(key, now) || s.conns[key] >= s.cfg.MaxConnsPerIP || s.total >= s.cfg.MaxConns {
		return nil, false
	}
	s.conns[key]++
	s.total++
	return func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		s.total--
		if s.conns[key]--; s.conns[key] == 0 {
			delete(s.conns, key)
		}
	}, true
}

func (s *server) accessAllowed(r *http.Request) bool {
	if s.cfg.AccessKey == "" {
		return true
	}
	scheme, key, _ := strings.Cut(r.Header.Get("Authorization"), " ")
	got, want := sha256.Sum256([]byte(key)), sha256.Sum256([]byte(s.cfg.AccessKey))
	return subtle.ConstantTimeCompare(got[:], want[:]) == 1 && strings.EqualFold(scheme, "Bearer")
}

func (s *server) handleWS(w http.ResponseWriter, r *http.Request) {
	release, ok := s.acquire(ipKey(clientIP(r, s.cfg.TrustedProxies)))
	if !ok {
		http.Error(w, "too many connections", http.StatusTooManyRequests)
		return
	}
	defer release()
	pinged := make(chan struct{}, 1)
	conn, err := websocket.Accept(w, r, &websocket.AcceptOptions{
		OnPingReceived: func(context.Context, []byte) bool {
			// 手机端用 WebSocket 自带的 ping 保活也算有消息。
			select {
			case pinged <- struct{}{}:
			default:
			}
			return true
		},
	})
	if err != nil {
		return
	}
	defer conn.CloseNow()
	// 口令不对也先完成握手再关：手机端拿得到 4401，拿不到握手阶段的 HTTP 状态。
	if !s.accessAllowed(r) {
		_ = conn.Close(closeAuthFailed, "access_key")
		return
	}
	ctx, cancel := context.WithCancel(context.WithoutCancel(r.Context()))
	defer cancel()
	sess, ok := s.authenticate(ctx, conn)
	if !ok {
		return
	}
	go s.writeLoop(ctx, conn, sess)
	if !s.hub.register(sess) {
		sess.closeWith(closeGoingAway, "shutdown")
		return
	}
	defer s.hub.unregister(sess)
	s.readLoop(ctx, conn, sess, pinged)
}

func (s *server) authenticate(ctx context.Context, conn *websocket.Conn) (*session, bool) {
	// 直接给 Read 设期限的话，库会不带关闭码地断开，所以用定时器主动关。
	timer := time.AfterFunc(s.cfg.AuthTimeout, func() { _ = conn.Close(closeAuthFailed, "auth_timeout") })
	defer timer.Stop()
	raw := make([]byte, 32)
	_, _ = rand.Read(raw) // 自 Go 1.24 起不会返回错误
	nonce := b64(raw)
	if s.write(ctx, conn, encode(challengeMessage{Type: "challenge", Nonce: nonce})) != nil {
		return nil, false
	}
	conn.SetReadLimit(maxMessageBytes)
	typ, msg, err := conn.Read(ctx)
	if err != nil {
		return nil, false
	}
	if !timer.Stop() {
		return nil, false
	}
	if typ != websocket.MessageText || !utf8.Valid(msg) {
		_ = conn.Close(closeAuthFailed, "bad_auth")
		return nil, false
	}
	id, watch, err := verifyAuth(msg, nonce)
	if err != nil {
		_ = conn.Close(closeAuthFailed, "bad_auth")
		return nil, false
	}
	return &session{
		id: id, watch: watch, out: make(chan []byte, sendQueue),
		closeWith: func(code int, reason string) { _ = conn.Close(websocket.StatusCode(code), reason) },
	}, true
}

func (s *server) write(ctx context.Context, conn *websocket.Conn, msg []byte) error {
	ctx, cancel := context.WithTimeout(ctx, s.cfg.WriteTimeout)
	defer cancel()
	return conn.Write(ctx, websocket.MessageText, msg)
}

func (s *server) writeLoop(ctx context.Context, conn *websocket.Conn, sess *session) {
	for {
		select {
		case <-ctx.Done():
			return
		case msg := <-sess.out:
			if s.write(ctx, conn, msg) != nil {
				_ = conn.CloseNow() // 让 readLoop 立即返回并注销
				return
			}
		}
	}
}

func (s *server) readLoop(ctx context.Context, conn *websocket.Conn, sess *session, pinged <-chan struct{}) {
	conn.SetReadLimit(maxFrameBytes)
	idle := time.AfterFunc(s.cfg.IdleTimeout, func() { sess.closeWith(closeGoingAway, "idle") })
	defer idle.Stop()
	go func() {
		for {
			select {
			case <-ctx.Done():
				return
			case <-pinged:
				if idle.Stop() {
					idle.Reset(s.cfg.IdleTimeout)
				}
			}
		}
	}()
	strikes := 0
	for {
		typ, msg, err := conn.Read(ctx)
		if err != nil {
			return
		}
		if idle.Stop() {
			idle.Reset(s.cfg.IdleTimeout)
		}
		if s.handleMessage(sess, typ == websocket.MessageText, msg) {
			strikes = 0
		} else if strikes++; strikes >= s.cfg.MsgsPerMin {
			// 被限流后还一直发，不再逐条答复。
			sess.closeWith(closePolicy, errRateLimited)
			return
		}
	}
}

// handleMessage 处理一条消息；返回 false 表示被限流。
func (s *server) handleMessage(sess *session, isText bool, raw []byte) bool {
	var msg clientMessage
	parsed := isText && utf8.Valid(raw) && json.Unmarshal(raw, &msg) == nil
	if len(msg.ID) > maxRequestID {
		msg.ID, parsed = "", false
	}
	reply := func(code string) {
		sess.send(encode(resultMessage{Type: "result", ID: msg.ID, OK: code == "", Error: code}))
	}
	if !s.hub.allow(sess) {
		reply(errRateLimited)
		return false
	}
	if len(raw) > maxMessageBytes {
		reply(errTooLarge)
		return true
	}
	if !parsed {
		reply(errBadRequest)
		return true
	}
	switch msg.Type {
	case "ping":
		sess.send([]byte(`{"type":"pong"}`))
		return true
	case "pong":
		return true
	case "watch":
		// 约定里 watch 没有请求号，成功时不答复。
		if watch, ok := watchSet(sess.id, msg.Watch); ok && msg.Watch != nil {
			s.hub.setWatch(sess, watch)
		} else {
			reply(errBadRequest)
		}
		return true
	}
	reply(s.handleRequest(sess, msg))
	return true
}

func (s *server) handleRequest(sess *session, msg clientMessage) string {
	if msg.ID == "" {
		return errBadRequest
	}
	hasBody := len(msg.Body) > 0 && msg.Body[0] == '{'
	switch msg.Type {
	case "signal":
		if !hasBody || !isHash(msg.To) {
			return errBadRequest
		}
		return s.hub.signal(sess, msg.To, msg.Body)
	case "invite_open":
		if !isHash(msg.TokenHash) || msg.TTLMs <= 0 || msg.TTLMs > maxInviteTTLMs {
			return errBadRequest
		}
		return s.hub.openInvite(sess, msg.TokenHash, time.Duration(msg.TTLMs)*time.Millisecond)
	case "invite_close":
		if !isHash(msg.TokenHash) {
			return errBadRequest
		}
		s.hub.closeInvite(sess, msg.TokenHash)
		return ""
	case "knock":
		token, ok := decodeB64(msg.Token)
		if !hasBody || !ok || len(token) == 0 || len(msg.Token) > maxTokenChars {
			return errBadRequest
		}
		return s.hub.knock(sess, hashText(token), msg.Body)
	}
	return errBadRequest
}

// clientIP 取来源地址。只有对端是配置过的可信代理时才看 X-Forwarded-For，
// 并从右往左跳过可信代理：左边的内容是客户端自己可以随便写的。
func clientIP(r *http.Request, trusted []netip.Prefix) netip.Addr {
	peer, err := netip.ParseAddrPort(r.RemoteAddr)
	if err != nil {
		return netip.Addr{}
	}
	ip := peer.Addr().Unmap()
	hops := strings.Split(strings.Join(r.Header.Values("X-Forwarded-For"), ","), ",")
	for i := len(hops) - 1; i >= 0 && isTrusted(ip, trusted); i-- {
		next, err := netip.ParseAddr(strings.TrimSpace(hops[i]))
		if err != nil {
			break
		}
		ip = next.Unmap()
	}
	return ip
}

func isTrusted(ip netip.Addr, trusted []netip.Prefix) bool {
	for _, p := range trusted {
		if p.Contains(ip.WithZone("")) {
			return true
		}
	}
	return false
}
