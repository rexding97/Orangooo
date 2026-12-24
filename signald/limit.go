package main

import (
	"net/netip"
	"time"
)

// windowLimiter 是滑动窗口限次。不加锁，由调用方保证串行。
type windowLimiter struct {
	max    int
	window time.Duration
	hits   map[string][]time.Time
}

func newWindowLimiter(max int, window time.Duration) *windowLimiter {
	return &windowLimiter{max: max, window: window, hits: make(map[string][]time.Time)}
}

func (l *windowLimiter) allow(key string, now time.Time) bool {
	hits := l.hits[key]
	for len(hits) > 0 && now.Sub(hits[0]) >= l.window {
		hits = hits[1:]
	}
	if len(hits) >= l.max {
		l.hits[key] = hits
		return false
	}
	l.hits[key] = append(hits, now)
	return true
}

func (l *windowLimiter) sweep(now time.Time) {
	for key, hits := range l.hits {
		if len(hits) == 0 || now.Sub(hits[len(hits)-1]) >= l.window {
			delete(l.hits, key)
		}
	}
}

// ipKey 把地址归成限流用的键：IPv6 按 /64，否则换后缀就能绕过。
func ipKey(ip netip.Addr) string {
	ip = ip.Unmap().WithZone("")
	if ip.Is6() {
		if p, err := ip.Prefix(64); err == nil {
			return p.String()
		}
	}
	return ip.String()
}
