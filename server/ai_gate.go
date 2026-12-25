package main

import (
	"context"
	"sync"
)

// aiGateQueue 是一个人最多排着几个 AI 请求（含正在跑的那个）。
// App 正常用最多同时来三四个：两张截图在识别，助手又问了一句。
const aiGateQueue = 5

// aiGate 让同一个人的 AI 请求一个一个来：额度是先查后记，
// 不排队的话一个人同时发一堆请求，能一口气超出额度很多，也会把别人的名额占光。
type aiGate struct {
	mu    sync.Mutex
	lanes map[string]*aiLane
}

type aiLane struct {
	turn  chan struct{}
	count int
}

func newAIGate() *aiGate { return &aiGate{lanes: map[string]*aiLane{}} }

// enter 等到轮到 who 为止；排得太长或等到 ctx 结束时返回 false。
func (g *aiGate) enter(ctx context.Context, who string) (func(), bool) {
	g.mu.Lock()
	lane := g.lanes[who]
	if lane == nil {
		lane = &aiLane{turn: make(chan struct{}, 1)}
		g.lanes[who] = lane
	}
	if lane.count >= aiGateQueue {
		g.mu.Unlock()
		return nil, false
	}
	lane.count++
	g.mu.Unlock()

	leave := func() {
		g.mu.Lock()
		defer g.mu.Unlock()
		if lane.count--; lane.count == 0 {
			delete(g.lanes, who)
		}
	}
	select {
	case lane.turn <- struct{}{}:
		return func() { <-lane.turn; leave() }, true
	case <-ctx.Done():
		leave()
		return nil, false
	}
}
