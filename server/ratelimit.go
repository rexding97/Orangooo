package main

import (
	"net"
	"net/http"
	"strings"
	"sync"
	"time"
)

// attemptLimiter is a small in-memory sliding-window limiter for auth endpoints.
// It protects a self-hosted instance from password/invite-code brute force and
// registration spam without adding a Redis dependency. Limits reset on restart.
type attemptLimiter struct {
	mu     sync.Mutex
	hits   map[string][]time.Time
	max    int
	window time.Duration
}

func newAttemptLimiter(max int, window time.Duration) *attemptLimiter {
	return &attemptLimiter{hits: make(map[string][]time.Time), max: max, window: window}
}

func (l *attemptLimiter) Allow(key string) bool {
	if l == nil || l.max <= 0 {
		return true
	}
	now := time.Now()
	cutoff := now.Add(-l.window)
	l.mu.Lock()
	defer l.mu.Unlock()
	items := l.hits[key]
	kept := items[:0]
	for _, t := range items {
		if t.After(cutoff) {
			kept = append(kept, t)
		}
	}
	if len(kept) >= l.max {
		l.hits[key] = kept
		return false
	}
	l.hits[key] = append(kept, now)
	// Opportunistic cleanup so a busy instance does not grow the map forever.
	if len(l.hits) > 2048 {
		for k, list := range l.hits {
			if len(list) == 0 || list[len(list)-1].Before(cutoff) {
				delete(l.hits, k)
			}
		}
	}
	return true
}

func requestClientIP(r *http.Request) string {
	host, _, err := net.SplitHostPort(strings.TrimSpace(r.RemoteAddr))
	if err != nil {
		host = strings.TrimSpace(r.RemoteAddr)
	}
	// Behind a local reverse proxy (Caddy/Nginx) preserve per-client limits.
	if host == "127.0.0.1" || host == "::1" || host == "localhost" {
		if xff := strings.TrimSpace(r.Header.Get("X-Forwarded-For")); xff != "" {
			if first, _, ok := strings.Cut(xff, ","); ok {
				xff = strings.TrimSpace(first)
			} else {
				xff = strings.TrimSpace(xff)
			}
			if xff != "" {
				return xff
			}
		}
	}
	return host
}
