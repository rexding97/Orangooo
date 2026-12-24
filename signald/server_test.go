package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
)

const waitLimit = 5 * time.Second

type clock struct {
	mu sync.Mutex
	t  time.Time
}

func (c *clock) now() time.Time { c.mu.Lock(); defer c.mu.Unlock(); return c.t }
func (c *clock) add(d time.Duration) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.t = c.t.Add(d)
}

type syncBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.b.Write(p)
}
func (b *syncBuffer) String() string { b.mu.Lock(); defer b.mu.Unlock(); return b.b.String() }

type device struct {
	priv ed25519.PrivateKey
	pub  ed25519.PublicKey
	id   string
}

func newDeviceFromSeed(seed []byte) device {
	priv := ed25519.NewKeyFromSeed(seed)
	pub := priv.Public().(ed25519.PublicKey)
	return device{priv: priv, pub: pub, id: hashText(pub)}
}

func newDevice(t *testing.T) device {
	t.Helper()
	seed := make([]byte, 32)
	if _, err := rand.Read(seed); err != nil {
		t.Fatal(err)
	}
	return newDeviceFromSeed(seed)
}

func (d device) authFields(nonce string, watch ...string) map[string]any {
	ids := make([]any, len(watch))
	for i, id := range watch {
		ids[i] = id
	}
	return map[string]any{
		"type": "auth", "device_id": d.id, "pubkey": b64(d.pub), "nonce": nonce,
		"ts_ms": json.Number("1"), "watch": ids,
	}
}

func (d device) sign(t *testing.T, fields map[string]any) []byte {
	t.Helper()
	input, err := signingInput("auth", fields)
	if err != nil {
		t.Fatal(err)
	}
	fields["sig"] = b64(ed25519.Sign(d.priv, input))
	return encode(fields)
}

type harness struct {
	t     *testing.T
	s     *server
	http  *httptest.Server
	clock *clock
	logs  *syncBuffer
}

func newHarness(t *testing.T, edit func(*config)) *harness {
	t.Helper()
	h := &harness{t: t, clock: &clock{t: time.UnixMilli(1_798_000_000_000)}, logs: &syncBuffer{}}
	cfg := defaultConfig()
	cfg.Now, cfg.StunPort = h.clock.now, 50012
	cfg.MaxConnsPerIP, cfg.MaxDialsPerMin = 200, 1000
	if edit != nil {
		edit(&cfg)
	}
	h.s = newServer(cfg, log.New(h.logs, "", 0))
	h.http = httptest.NewServer(h.s.handler())
	t.Cleanup(h.http.Close)
	return h
}

type client struct {
	t    *testing.T
	conn *websocket.Conn
	dev  device
}

func (h *harness) dial(header http.Header) (*client, *http.Response, error) {
	ctx, cancel := context.WithTimeout(context.Background(), waitLimit)
	defer cancel()
	conn, resp, err := websocket.Dial(ctx, h.http.URL+"/v1/ws", &websocket.DialOptions{HTTPHeader: header})
	if err != nil {
		return nil, resp, err
	}
	conn.SetReadLimit(1 << 20)
	h.t.Cleanup(func() { _ = conn.CloseNow() })
	return &client{t: h.t, conn: conn}, resp, nil
}

func (h *harness) mustDial() *client {
	h.t.Helper()
	c, _, err := h.dial(nil)
	if err != nil {
		h.t.Fatal(err)
	}
	return c
}

// login 完成认证，返回 ready 里的在线列表。
func (h *harness) login(d device, watch ...string) (*client, []any) {
	h.t.Helper()
	c := h.mustDial()
	c.dev = d
	c.sendRaw(d.sign(h.t, d.authFields(c.read()["nonce"].(string), watch...)))
	ready := c.read()
	if ready["type"] != "ready" {
		h.t.Fatalf("ready=%v", ready)
	}
	return c, ready["online"].([]any)
}

func (c *client) sendRaw(b []byte) {
	c.t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), waitLimit)
	defer cancel()
	if err := c.conn.Write(ctx, websocket.MessageText, b); err != nil {
		c.t.Fatalf("write: %v", err)
	}
}

func (c *client) send(v map[string]any) { c.t.Helper(); c.sendRaw(encode(v)) }

func (c *client) read() map[string]any {
	c.t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), waitLimit)
	defer cancel()
	_, raw, err := c.conn.Read(ctx)
	if err != nil {
		c.t.Fatalf("read: %v", err)
	}
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil {
		c.t.Fatal(err)
	}
	return m
}

// expect 断言下一条消息恰好等于 want（多出的字段也算不符，防止泄露）。
func (c *client) expect(want map[string]any) {
	c.t.Helper()
	got := c.read()
	if g, w := string(encode(got)), string(encode(want)); g != w {
		c.t.Fatalf("got  %s\nwant %s", g, w)
	}
}

// quiet 断言没有积压的消息：下一条必须是自己 ping 的回应。
func (c *client) quiet() {
	c.t.Helper()
	c.send(map[string]any{"type": "ping"})
	c.expect(map[string]any{"type": "pong"})
}

func (c *client) expectClose(code int, reason string) {
	c.t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), waitLimit)
	defer cancel()
	for {
		_, _, err := c.conn.Read(ctx)
		if err == nil {
			continue
		}
		if got := websocket.CloseStatus(err); int(got) != code || !strings.Contains(err.Error(), reason) {
			c.t.Fatalf("close=%d err=%v want %d %s", got, err, code, reason)
		}
		return
	}
}

func okResult(id string) map[string]any {
	return map[string]any{"type": "result", "id": id, "ok": true}
}

func errResult(id, code string) map[string]any {
	return map[string]any{"type": "result", "id": id, "ok": false, "error": code}
}

func presenceOf(id string, online bool) map[string]any {
	return map[string]any{"type": "presence", "device_id": id, "online": online}
}

func signalTo(id, to string) map[string]any {
	return map[string]any{"type": "signal", "id": id, "to": to, "body": map[string]any{"sdp": "<v=0>&"}}
}

func signalFrom(from string) map[string]any {
	return map[string]any{"type": "signal", "from": from, "body": map[string]any{"sdp": "<v=0>&"}}
}

func TestReadyAndHealthz(t *testing.T) {
	h := newHarness(t, nil)
	d := newDevice(t)
	c := h.mustDial()
	challenge := c.read()
	if nonce, ok := decodeB64(challenge["nonce"].(string)); challenge["type"] != "challenge" || !ok || len(nonce) != 32 {
		t.Fatalf("challenge=%v", challenge)
	}
	c.sendRaw(d.sign(t, d.authFields(challenge["nonce"].(string))))
	c.expect(map[string]any{"type": "ready", "server_time_ms": h.clock.now().UnixMilli(), "stun_port": 50012, "online": []any{}})

	resp, err := http.Get(h.http.URL + "/healthz")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	var health map[string]any
	if err := json.Unmarshal(body, &health); err != nil || resp.StatusCode != 200 || health["ok"] != true || len(health) != 2 {
		t.Fatalf("%d %s", resp.StatusCode, body)
	}
}

func TestPresenceOnlyWhenMutual(t *testing.T) {
	h := newHarness(t, nil)
	a, b, x := newDevice(t), newDevice(t), newDevice(t)
	ca, _ := h.login(a, b.id)
	// x 单方面关注 a：双方都不应知道对方。
	cx, online := h.login(x, a.id)
	if len(online) != 0 {
		t.Fatalf("单方面关注看到了在线: %v", online)
	}
	ca.quiet()

	cb, online := h.login(b, a.id)
	if len(online) != 1 || online[0] != a.id {
		t.Fatalf("online=%v", online)
	}
	ca.expect(presenceOf(b.id, true))

	// a 改为也关注 x：双方都收到上线。
	ca.send(map[string]any{"type": "watch", "watch": []string{b.id, x.id}})
	ca.expect(presenceOf(x.id, true))
	cx.expect(presenceOf(a.id, true))
	// a 不再关注 x：对 x 来说与下线没有区别。
	ca.send(map[string]any{"type": "watch", "watch": []string{b.id}})
	cx.expect(presenceOf(a.id, false))
	ca.quiet()

	_ = cb.conn.Close(websocket.StatusNormalClosure, "")
	ca.expect(presenceOf(b.id, false))
	cx.quiet()
}

func TestSignalForwarding(t *testing.T) {
	h := newHarness(t, nil)
	a, b, x := newDevice(t), newDevice(t), newDevice(t)
	ca, _ := h.login(a, b.id, x.id)
	cb, _ := h.login(b, a.id)
	cx, _ := h.login(x)
	ca.expect(presenceOf(b.id, true))

	ca.send(signalTo("1", b.id))
	ca.expect(okResult("1"))
	cb.expect(signalFrom(a.id))

	// 未互相关注、不存在、离线：回复完全一样。
	for _, to := range []string{x.id, newDevice(t).id} {
		ca.send(signalTo("2", to))
		ca.expect(errResult("2", errPeerOffline))
	}
	cx.send(signalTo("3", a.id))
	cx.expect(errResult("3", errPeerOffline))
	_ = cb.conn.Close(websocket.StatusNormalClosure, "")
	ca.expect(presenceOf(b.id, false))
	ca.send(signalTo("2", b.id))
	ca.expect(errResult("2", errPeerOffline))
}

func TestNewConnectionReplacesOld(t *testing.T) {
	h := newHarness(t, nil)
	a, b := newDevice(t), newDevice(t)
	old, _ := h.login(a, b.id)
	cb, _ := h.login(b, a.id)
	old.expect(presenceOf(b.id, true))
	fresh, online := h.login(a, b.id)
	if len(online) != 1 {
		t.Fatalf("online=%v", online)
	}
	old.expectClose(closeReplaced, "replaced")
	// 旧连接注销后不能把新连接弄下线，也不应让对方看到闪断。
	cb.quiet()
	cb.send(signalTo("1", a.id))
	cb.expect(okResult("1"))
	fresh.expect(signalFrom(b.id))
}

func TestInviteAndKnock(t *testing.T) {
	h := newHarness(t, nil)
	a, b := newDevice(t), newDevice(t)
	ca, _ := h.login(a)
	cb, _ := h.login(b)
	token := []byte("one-time-token-16")
	hash := hashText(token)
	open := func(ttl int) map[string]any {
		return map[string]any{"type": "invite_open", "id": "o", "token_hash": hash, "ttl_ms": ttl}
	}
	knock := map[string]any{"type": "knock", "id": "k", "token": b64(token), "body": map[string]any{"n": 1}}
	knocked := map[string]any{"type": "knock", "from": b.id, "token_hash": hash, "body": map[string]any{"n": 1}}

	cb.send(knock)
	cb.expect(errResult("k", errInviteExpired))
	for _, ttl := range []int{0, -1, maxInviteTTLMs + 1} {
		ca.send(open(ttl))
		ca.expect(errResult("o", errBadRequest))
	}
	ca.send(open(maxInviteTTLMs))
	ca.expect(okResult("o"))
	// 敲门之前不能互发。
	ca.send(signalTo("s", b.id))
	ca.expect(errResult("s", errPeerOffline))
	cb.send(knock)
	cb.expect(okResult("k"))
	ca.expect(knocked)
	// 敲门后双向可发，但不会因此看到对方在线状态。
	ca.send(signalTo("s", b.id))
	ca.expect(okResult("s"))
	cb.expect(signalFrom(a.id))
	cb.send(signalTo("s", a.id))
	cb.expect(okResult("s"))
	ca.expect(signalFrom(b.id))

	// 别人关不掉邀请；自己关掉后立即失效。
	closeMsg := map[string]any{"type": "invite_close", "id": "c", "token_hash": hash}
	cb.send(closeMsg)
	cb.expect(okResult("c"))
	cb.send(signalTo("s", a.id))
	cb.expect(okResult("s"))
	ca.expect(signalFrom(b.id))
	ca.send(closeMsg)
	ca.expect(okResult("c"))
	cb.send(signalTo("s", a.id))
	cb.expect(errResult("s", errPeerOffline))
	cb.send(knock)
	cb.expect(errResult("k", errInviteExpired))

	// 到期后失效。
	ca.send(open(30_000))
	ca.expect(okResult("o"))
	cb.send(knock)
	cb.expect(okResult("k"))
	ca.expect(knocked)
	h.clock.add(30 * time.Second)
	ca.send(signalTo("s", b.id))
	ca.expect(errResult("s", errPeerOffline))
	cb.send(knock)
	cb.expect(errResult("k", errInviteExpired))
}

func TestInviteSurvivesReconnectAndOwnerOffline(t *testing.T) {
	h := newHarness(t, nil)
	a, b := newDevice(t), newDevice(t)
	ca, _ := h.login(a)
	cb, _ := h.login(b)
	token := []byte("token")
	ca.send(map[string]any{"type": "invite_open", "id": "1", "token_hash": hashText(token), "ttl_ms": 60_000})
	ca.expect(okResult("1"))
	h.s.hub.mu.Lock()
	sess := h.s.hub.sessions[a.id]
	h.s.hub.mu.Unlock()
	h.s.hub.unregister(sess)
	knock := map[string]any{"type": "knock", "id": "k", "token": b64(token), "body": map[string]any{}}
	cb.send(knock)
	cb.expect(errResult("k", errPeerOffline))
	ca, _ = h.login(a)
	cb.send(knock)
	cb.expect(okResult("k"))
	if got := ca.read(); got["type"] != "knock" {
		t.Fatalf("got=%v", got)
	}
}

func TestBadRequestsKeepConnection(t *testing.T) {
	h := newHarness(t, nil)
	c, _ := h.login(newDevice(t))
	peer := newDevice(t).id
	tooMany := make([]string, maxWatch+1)
	for i := range tooMany {
		tooMany[i] = hashText([]byte{byte(i)})
	}
	for _, tc := range []struct{ raw, id string }{
		{`nope`, ""},
		{`[]`, ""},
		{`{"type":"unknown","id":"x"}`, "x"},
		{`{"type":"signal","id":7}`, ""},
		{`{"type":"signal","to":"` + peer + `","body":{}}`, ""},
		{`{"type":"signal","id":"x","to":"short","body":{}}`, "x"},
		{`{"type":"signal","id":"x","to":"` + peer + `"}`, "x"},
		{`{"type":"signal","id":"x","to":"` + peer + `","body":"text"}`, "x"},
		{`{"type":"signal","id":"x","to":"` + peer + "\",\"body\":{\"a\":\"\xff\"}}", ""}, // 编码不对就整条不解析，也就没有请求号
		{`{"type":"signal","id":"` + strings.Repeat("i", maxRequestID+1) + `"}`, ""},
		{`{"type":"invite_open","id":"x","token_hash":"` + peer + `","ttl_ms":1.5}`, "x"},
		{`{"type":"invite_open","id":"x","token_hash":"bad","ttl_ms":1}`, "x"},
		{`{"type":"invite_close","id":"x","token_hash":"bad"}`, "x"},
		{`{"type":"knock","id":"x","token":"==","body":{}}`, "x"},
		{`{"type":"knock","id":"x","token":"","body":{}}`, "x"},
		{`{"type":"watch"}`, ""},
		{`{"type":"watch","watch":["bad"]}`, ""},
		{string(encode(map[string]any{"type": "watch", "id": "w", "watch": tooMany})), "w"},
	} {
		c.sendRaw([]byte(tc.raw))
		got := c.read()
		if string(encode(got)) != string(encode(errResult(tc.id, errBadRequest))) {
			t.Errorf("%q → %v", tc.raw, got)
		}
	}
	c.quiet()
}

func TestMessageSizeLimits(t *testing.T) {
	h := newHarness(t, nil)
	a, b := newDevice(t), newDevice(t)
	ca, _ := h.login(a, b.id)
	cb, _ := h.login(b, a.id)
	ca.expect(presenceOf(b.id, true))
	sized := func(total int) []byte {
		head := `{"type":"signal","id":"1","to":"` + b.id + `","body":{"x":"`
		return []byte(head + strings.Repeat("a", total-len(head)-3) + `"}}`)
	}
	ca.sendRaw(sized(maxMessageBytes))
	ca.expect(okResult("1"))
	cb.read()
	ca.sendRaw(sized(maxMessageBytes + 1))
	ca.expect(errResult("1", errTooLarge))
	cb.quiet()
	ca.sendRaw(sized(maxFrameBytes + 1))
	ca.expectClose(int(websocket.StatusMessageTooBig), "")
}

func TestRateLimitPerDevice(t *testing.T) {
	h := newHarness(t, nil)
	d := newDevice(t)
	c, _ := h.login(d)
	for range 60 {
		c.quiet()
	}
	ping := map[string]any{"type": "ping"}
	c.send(ping)
	c.expect(errResult("", errRateLimited))
	// 重连不能清零。
	c, _ = h.login(d)
	c.send(signalTo("9", newDevice(t).id))
	c.expect(errResult("9", errRateLimited))
	h.clock.add(time.Minute)
	c.quiet()
	// 被限流后仍不停发送会被断开。边发边收，免得先因为积压被断开。
	for range 59 {
		c.send(ping)
		c.expect(map[string]any{"type": "pong"})
	}
	for range 59 {
		c.send(ping)
		c.expect(errResult("", errRateLimited))
	}
	c.send(ping)
	c.expectClose(closePolicy, errRateLimited)
}

func TestUnauthenticatedIsClosed(t *testing.T) {
	h := newHarness(t, func(c *config) { c.AuthTimeout = 50 * time.Millisecond })
	c := h.mustDial()
	c.read()
	c.expectClose(closeAuthFailed, "auth_timeout")
	if defaultConfig().AuthTimeout != 5*time.Second || defaultConfig().IdleTimeout != 10*time.Minute {
		t.Fatal("默认时限与约定不符")
	}

	h = newHarness(t, nil)
	d := newDevice(t)
	first := h.mustDial()
	auth := d.sign(t, d.authFields(first.read()["nonce"].(string)))
	replay := h.mustDial()
	replay.read()
	replay.sendRaw(auth) // 别的连接的 nonce
	replay.expectClose(closeAuthFailed, "bad_auth")
	first.sendRaw([]byte(`{"type":"signal"}`))
	first.expectClose(closeAuthFailed, "bad_auth")
}

func TestIdleTimeout(t *testing.T) {
	h := newHarness(t, func(c *config) { c.IdleTimeout = 300 * time.Millisecond })
	c, _ := h.login(newDevice(t))
	active, _ := h.login(newDevice(t))
	pinger, _ := h.login(newDevice(t))
	pctx, cancel := context.WithTimeout(context.Background(), waitLimit)
	defer cancel()
	pinger.conn.CloseRead(pctx) // 后台读取，收得到 pong
	for range 8 {
		time.Sleep(60 * time.Millisecond)
		active.quiet()
		if err := pinger.conn.Ping(pctx); err != nil { // WebSocket 自带的 ping 也算活动
			t.Fatal(err)
		}
	}
	c.expectClose(closeGoingAway, "idle")
}

func TestAccessKey(t *testing.T) {
	h := newHarness(t, func(c *config) { c.AccessKey = "secret-key" })
	for _, header := range []string{"", "Bearer wrong", "Basic secret-key", "secret-key"} {
		c, _, err := h.dial(http.Header{"Authorization": {header}})
		if err != nil {
			t.Fatal(err)
		}
		c.expectClose(closeAuthFailed, "access_key")
	}
	c, _, err := h.dial(http.Header{"Authorization": {"Bearer secret-key"}})
	if err != nil {
		t.Fatal(err)
	}
	if c.read()["type"] != "challenge" {
		t.Fatal("正确口令应放行")
	}
}

func TestConnectionLimits(t *testing.T) {
	h := newHarness(t, func(c *config) {
		c.MaxConnsPerIP = 2
		c.TrustedProxies = []netip.Prefix{netip.MustParsePrefix("127.0.0.0/8")}
	})
	from := func(ip string) http.Header { return http.Header{"X-Forwarded-For": {ip}} }
	dial := func(ip string, want bool) *client {
		t.Helper()
		c, resp, err := h.dial(from(ip))
		if (err == nil) != want || (!want && (resp == nil || resp.StatusCode != http.StatusTooManyRequests)) {
			t.Fatalf("%s: err=%v want ok=%v", ip, err, want)
		}
		return c
	}
	first := dial("2001:db8::1", true)
	dial("2001:db8::2", true)
	dial("2001:db8::3", false) // 同一 /64 算同一来源
	dial("2001:db8:0:1::1", true)
	dial("192.0.2.1", true)
	// 断开后名额要还回来。
	_ = first.conn.CloseNow()
	for deadline := time.Now().Add(waitLimit); ; time.Sleep(5 * time.Millisecond) {
		h.s.mu.Lock()
		n := h.s.conns["2001:db8::/64"]
		h.s.mu.Unlock()
		if n == 1 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("断开后名额没有释放")
		}
	}
	dial("2001:db8::3", true)

	h = newHarness(t, func(c *config) { c.MaxConns = 1 })
	h.mustDial()
	if _, resp, err := h.dial(nil); err == nil || resp.StatusCode != http.StatusTooManyRequests {
		t.Fatal("总连接数上限没有生效")
	}
	h = newHarness(t, func(c *config) { c.MaxDialsPerMin = 1 })
	h.mustDial()
	if _, _, err := h.dial(nil); err == nil {
		t.Fatal("新建连接频率上限没有生效")
	}
	h.clock.add(time.Minute)
	h.mustDial()
}

func TestClientIP(t *testing.T) {
	trusted := []netip.Prefix{netip.MustParsePrefix("127.0.0.1/32"), netip.MustParsePrefix("10.0.0.0/8")}
	for _, tc := range []struct {
		name, remote string
		xff          []string
		want         string
	}{
		{"直连时忽略伪造的头", "203.0.113.9:1", []string{"1.1.1.1"}, "203.0.113.9"},
		{"可信代理", "127.0.0.1:1", []string{"198.51.100.7"}, "198.51.100.7"},
		{"映射地址", "[::ffff:127.0.0.1]:1", []string{"198.51.100.7"}, "198.51.100.7"},
		{"客户端自带的左侧内容不可信", "127.0.0.1:1", []string{"1.1.1.1, 198.51.100.7"}, "198.51.100.7"},
		{"多级可信代理", "127.0.0.1:1", []string{"1.1.1.1, 198.51.100.7", "10.0.0.2"}, "198.51.100.7"},
		{"没有头", "127.0.0.1:1", nil, "127.0.0.1"},
		{"内容不合法", "127.0.0.1:1", []string{"198.51.100.7, garbage"}, "127.0.0.1"},
	} {
		r := httptest.NewRequest("GET", "/", nil)
		r.RemoteAddr = tc.remote
		r.Header["X-Forwarded-For"] = tc.xff
		if got := clientIP(r, trusted); got.String() != tc.want {
			t.Errorf("%s: got %s want %s", tc.name, got, tc.want)
		}
	}
}

// 隐私要求：日志里不能有口令、编号、消息内容和来源地址。
func TestLogsContainNothingSensitive(t *testing.T) {
	h := newHarness(t, func(c *config) { c.AccessKey = "secret-key" })
	header := http.Header{"Authorization": {"Bearer secret-key"}}
	a, b := newDevice(t), newDevice(t)
	login := func(d device) *client {
		c, _, err := h.dial(header)
		if err != nil {
			t.Fatal(err)
		}
		c.sendRaw(d.sign(t, d.authFields(c.read()["nonce"].(string))))
		c.read()
		return c
	}
	ca, cb := login(a), login(b)
	token := []byte("pair-token")
	ca.send(map[string]any{"type": "invite_open", "id": "1", "token_hash": hashText(token), "ttl_ms": 1000})
	ca.read()
	cb.send(map[string]any{"type": "knock", "id": "2", "token": b64(token), "body": map[string]any{"x": "private-body"}})
	cb.read()
	ca.read()
	cb.sendRaw([]byte("garbage private-body"))
	cb.read()
	cb.send(signalTo("3", newDevice(t).id))
	cb.read()
	if got := h.logs.String(); got != "" {
		t.Fatalf("正常收发不应产生日志: %q", got)
	}

	// 内部出错时也只留固定标记，不带来源地址和堆栈。
	h = newHarness(t, nil)
	h.s.conns = nil // 制造一次 panic
	func() {
		defer func() { _ = recover() }()
		h.s.handler().ServeHTTP(httptest.NewRecorder(), httptest.NewRequest("GET", "/v1/ws?private-body", nil))
	}()
	if got := strings.TrimSpace(h.logs.String()); got != "msg=internal_error" {
		t.Fatalf("log=%q", got)
	}
}
