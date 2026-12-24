package main

import (
	"encoding/json"
	"fmt"
	"testing"
	"time"
)

func testSession(id string, watch ...string) *session {
	set := make(map[string]struct{})
	for _, w := range watch {
		set[w] = struct{}{}
	}
	return &session{id: id, watch: set, out: make(chan []byte, sendQueue), closeWith: func(int, string) {}}
}

func TestInviteQuotas(t *testing.T) {
	c := &clock{t: time.Unix(1000, 0)}
	h := newHub(c.now, 60)
	owner, other := testSession("owner"), testSession("other")
	h.register(owner)
	h.register(other)
	for i := range maxInvitesPerDevice {
		if code := h.openInvite(owner, fmt.Sprint(i), time.Minute); code != "" {
			t.Fatal(code)
		}
	}
	if code := h.openInvite(owner, "more", time.Minute); code != errRateLimited {
		t.Fatalf("code=%q", code)
	}
	if code := h.openInvite(owner, "0", time.Minute); code != "" {
		t.Fatalf("续期不应占新名额: %q", code)
	}
	if code := h.openInvite(other, "0", time.Minute); code != errBadRequest {
		t.Fatalf("不能覆盖别人的邀请: %q", code)
	}
	if code := h.knock(owner, "0", []byte(`{}`)); code != errBadRequest {
		t.Fatalf("不能敲自己的门: %q", code)
	}
	for i := range maxGuestsPerInvite + 1 {
		guest := testSession(fmt.Sprint("guest", i))
		h.register(guest)
		want := ""
		if i == maxGuestsPerInvite {
			want = errRateLimited
		}
		if code := h.knock(guest, "0", []byte(`{}`)); code != want {
			t.Fatalf("guest %d: %q", i, code)
		}
	}
	c.add(time.Minute)
	if code := h.openInvite(owner, "more", time.Minute); code != "" {
		t.Fatalf("过期的邀请应让出名额: %q", code)
	}
}

// 过期内容必须真的从内存里消失。
func TestSweepFreesMemory(t *testing.T) {
	c := &clock{t: time.Unix(1000, 0)}
	h := newHub(c.now, 60)
	for i := range 100 {
		s := testSession(fmt.Sprint(i))
		h.register(s)
		h.allow(s)
		h.openInvite(s, fmt.Sprint("t", i), time.Minute)
		h.unregister(s)
	}
	c.add(2 * time.Minute)
	last := testSession("last")
	h.register(last)
	if len(h.sessions) != 1 || len(h.invites) != 0 || len(h.byOwner) != 0 || len(h.limiter.hits) != 0 {
		t.Fatalf("sessions=%d invites=%d owners=%d hits=%d", len(h.sessions), len(h.invites), len(h.byOwner), len(h.limiter.hits))
	}
}

// 对方收不动时不能拖住别人，也不能谎报成功。
func TestSlowConsumerIsDropped(t *testing.T) {
	h := newHub(time.Now, 60)
	a, b := testSession("a", "b"), testSession("b", "a")
	closed := make(chan string, sendQueue)
	b.closeWith = func(_ int, reason string) { closed <- reason }
	h.register(b)
	h.register(a) // b 的队列里已有 ready 和 presence
	for i := range sendQueue - 2 {
		if code := h.signal(a, "b", []byte(`{}`)); code != "" {
			t.Fatalf("%d: %s", i, code)
		}
	}
	if code := h.signal(a, "b", []byte(`{}`)); code != errPeerOffline {
		t.Fatalf("code=%q", code)
	}
	if reason := <-closed; reason != "slow_consumer" {
		t.Fatal(reason)
	}
}

// 顶替时关注列表变了，对方看到的状态要跟着变。
func TestReplacementUpdatesPresence(t *testing.T) {
	h := newHub(time.Now, 60)
	b := testSession("b", "a")
	h.register(b)
	h.register(testSession("a", "b"))
	h.register(testSession("a"))
	<-b.out // ready
	for _, want := range []bool{true, false} {
		var p presenceMessage
		if err := json.Unmarshal(<-b.out, &p); err != nil || p.DeviceID != "a" || p.Online != want {
			t.Fatalf("presence=%+v want online=%v", p, want)
		}
	}
	if len(b.out) != 0 {
		t.Fatal("多余的通知")
	}
}
