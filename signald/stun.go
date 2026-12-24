package main

import (
	"encoding/binary"
	"errors"
	"net"
	"net/netip"
	"time"
)

const (
	stunHeader    = 20
	stunCookie    = 0x2112A442
	stunRequest   = 0x0001
	stunSuccess   = 0x0101
	stunXorMapped = 0x0020
)

// stunReply 对合法的 Binding 请求返回应答，其他一律返回 nil。
// 应答只含来源地址（IPv4 32 字节、IPv6 44 字节），几乎不能用来放大流量。
func stunReply(req []byte, from netip.AddrPort) []byte {
	if len(req) < stunHeader || binary.BigEndian.Uint16(req) != stunRequest ||
		binary.BigEndian.Uint32(req[4:]) != stunCookie {
		return nil
	}
	if n := int(binary.BigEndian.Uint16(req[2:])); n%4 != 0 || n != len(req)-stunHeader {
		return nil
	}
	ip := from.Addr().Unmap()
	family, addr := byte(1), ip.AsSlice()
	if ip.Is6() {
		family = 2
	}
	res := make([]byte, 0, 44)
	res = binary.BigEndian.AppendUint16(res, stunSuccess)
	res = binary.BigEndian.AppendUint16(res, uint16(8+len(addr)))
	res = append(res, req[4:stunHeader]...) // cookie + 事务编号
	res = binary.BigEndian.AppendUint16(res, stunXorMapped)
	res = binary.BigEndian.AppendUint16(res, uint16(4+len(addr)))
	res = append(res, 0, family)
	res = binary.BigEndian.AppendUint16(res, from.Port()^uint16(stunCookie>>16))
	for i, b := range addr {
		res = append(res, b^req[4+i])
	}
	return res
}

// stunLimiter 按来源和总量限速。来源地址可以伪造，限速是为了不被借去打别人。
// 每秒清空一次，来源记录最多 total 条，内存有上限。
type stunLimiter struct {
	perSource, total int // 每秒
	second           int64
	used             int
	sources          map[string]int
}

func newStunLimiter() *stunLimiter {
	return &stunLimiter{perSource: 20, total: 2000, sources: make(map[string]int)}
}

func (l *stunLimiter) allow(ip netip.Addr, now time.Time) bool {
	if sec := now.Unix(); sec != l.second {
		l.second, l.used = sec, 0
		clear(l.sources)
	}
	key := ipKey(ip)
	if l.used >= l.total || l.sources[key] >= l.perSource {
		return false
	}
	l.used++
	l.sources[key]++
	return true
}

// serveSTUN 一直运行到 conn 被关闭。
func serveSTUN(conn *net.UDPConn, now func() time.Time) error {
	limiter := newStunLimiter()
	buf := make([]byte, 1500)
	for {
		n, from, err := conn.ReadFromUDPAddrPort(buf)
		if err != nil {
			if errors.Is(err, net.ErrClosed) {
				return err
			}
			time.Sleep(10 * time.Millisecond) // 个别系统会把 ICMP 错误报在这里，不能因此退出
			continue
		}
		if reply := stunReply(buf[:n], from); reply != nil && from.Port() != 0 && limiter.allow(from.Addr(), now()) {
			_, _ = conn.WriteToUDPAddrPort(reply, from)
		}
	}
}
