package main

import (
	"bytes"
	"encoding/binary"
	"net"
	"net/netip"
	"testing"
	"time"
)

var stunTxID = []byte("0123456789ab")

func stunBinding(attrs ...byte) []byte {
	req := binary.BigEndian.AppendUint16(nil, stunRequest)
	req = binary.BigEndian.AppendUint16(req, uint16(len(attrs)))
	req = binary.BigEndian.AppendUint32(req, stunCookie)
	return append(append(req, stunTxID...), attrs...)
}

// parseMapped 按 RFC 5389 独立解出 XOR-MAPPED-ADDRESS。
func parseMapped(t *testing.T, res []byte) netip.AddrPort {
	t.Helper()
	if len(res) < 32 || binary.BigEndian.Uint16(res) != 0x0101 || int(binary.BigEndian.Uint16(res[2:])) != len(res)-20 ||
		!bytes.Equal(res[8:20], stunTxID) || binary.BigEndian.Uint16(res[20:]) != 0x0020 {
		t.Fatalf("应答格式不对: %x", res)
	}
	ip := bytes.Clone(res[28:])
	if want := map[byte]int{1: 4, 2: 16}[res[25]]; len(ip) != want || int(binary.BigEndian.Uint16(res[22:])) != 4+want {
		t.Fatalf("地址长度不对: %x", res)
	}
	key := append([]byte{0x21, 0x12, 0xa4, 0x42}, stunTxID...)
	for i := range ip {
		ip[i] ^= key[i]
	}
	addr, _ := netip.AddrFromSlice(ip)
	return netip.AddrPortFrom(addr, binary.BigEndian.Uint16(res[26:])^0x2112)
}

func TestStunReply(t *testing.T) {
	for in, want := range map[string]string{
		"192.0.2.1:32853":            "192.0.2.1:32853",
		"[::ffff:192.0.2.1]:5":       "192.0.2.1:5",
		"[2001:db8:1234::567]:32853": "[2001:db8:1234::567]:32853",
	} {
		res := stunReply(stunBinding(), netip.MustParseAddrPort(in))
		if got := parseMapped(t, res); got.String() != want {
			t.Errorf("%s → %s", in, got)
		}
		if len(res) > 44 {
			t.Errorf("应答 %d 字节，过大", len(res))
		}
	}
	from := netip.MustParseAddrPort("192.0.2.1:1")
	if stunReply(stunBinding(0x80, 0x22, 0, 4, 't', 'e', 's', 't'), from) == nil {
		t.Error("带属性的请求也应应答")
	}
	response := stunBinding()
	response[0] = 1
	wrongCookie := stunBinding()
	wrongCookie[4] = 0
	wrongLength := stunBinding()
	wrongLength[3] = 4
	for name, req := range map[string][]byte{
		"空包": nil, "太短": stunBinding()[:19], "应答包（防两台服务器互相回弹）": response,
		"cookie 不对": wrongCookie, "长度不符": wrongLength, "长度非 4 倍数": stunBinding(1),
	} {
		if stunReply(req, from) != nil {
			t.Errorf("%s：不应应答", name)
		}
	}
}

func TestStunLimiter(t *testing.T) {
	l := newStunLimiter()
	now := time.Unix(100, 0)
	count := func(ip string, n int) (ok int) {
		for range n {
			if l.allow(netip.MustParseAddr(ip), now) {
				ok++
			}
		}
		return ok
	}
	if got := count("2001:db8::1", 15) + count("2001:db8::2", 15); got != l.perSource {
		t.Fatalf("同一 /64 放行 %d", got)
	}
	if count("192.0.2.1", 1) != 1 {
		t.Fatal("不应影响其他来源")
	}
	now = now.Add(time.Second)
	if count("2001:db8::1", 1) != 1 {
		t.Fatal("下一秒应恢复")
	}
	l.total = 2
	if count("192.0.2.2", 5) != 1 {
		t.Fatal("总量上限没有生效")
	}
}

func TestServeSTUNOverUDP(t *testing.T) {
	for _, host := range []string{"127.0.0.1", "::1"} {
		t.Run(host, func(t *testing.T) {
			conn, err := net.ListenUDP("udp", nil) // 与正式运行相同：一个套接字同时收 IPv4 和 IPv6
			if err != nil {
				t.Fatal(err)
			}
			done := make(chan error, 1)
			go func() { done <- serveSTUN(conn, time.Now) }()
			c, err := net.DialUDP("udp", nil, &net.UDPAddr{IP: net.ParseIP(host), Port: conn.LocalAddr().(*net.UDPAddr).Port})
			if err != nil {
				conn.Close()
				t.Skipf("本机没有该地址: %v", err)
			}
			defer c.Close()
			_ = c.SetDeadline(time.Now().Add(waitLimit))
			_, _ = c.Write([]byte("junk"))
			_, _ = c.Write(stunBinding())
			buf := make([]byte, 100)
			n, err := c.Read(buf)
			if err != nil {
				t.Fatal(err)
			}
			if got := parseMapped(t, buf[:n]); got != c.LocalAddr().(*net.UDPAddr).AddrPort() {
				t.Fatalf("got %s want %s", got, c.LocalAddr())
			}
			conn.Close()
			if <-done == nil {
				t.Fatal("关闭后应返回")
			}
		})
	}
}
