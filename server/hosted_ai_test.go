package main

// 对外开放的服务上，登录用户用 AI 的限制：只认 App 的提示词、一个人一个一个来、
// 每人和全体各有上限、中途断开也算用量。

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func askHosted(t *testing.T, srv *httptest.Server, token string) (int, string) {
	t.Helper()
	status, raw := postJSON(t, srv.Client(), srv.URL+"/v1/ai/complete", token, AICompleteRequest{System: testTrialPrompt, User: "u"})
	var e ErrorResponse
	_ = json.Unmarshal(raw, &e)
	return status, e.Error
}

func eventually(t *testing.T, what string, ok func() bool) {
	t.Helper()
	for end := time.Now().Add(5 * time.Second); time.Now().Before(end); time.Sleep(5 * time.Millisecond) {
		if ok() {
			return
		}
	}
	t.Fatal(what)
}

func TestHostedOnlyForwardsAppPrompts(t *testing.T) {
	allowTestPrompt(t)
	chat := meteredChat(1)
	st, srv := newPlanServer(t, testPlan(), chat)
	token := planLogin(t, st, srv, "a")
	if err := st.SetUserTier("a", "admin"); err != nil {
		t.Fatal(err)
	}
	post := func(req AICompleteRequest) (int, string) {
		status, raw := postJSON(t, srv.Client(), srv.URL+"/v1/ai/complete", token, req)
		var e ErrorResponse
		_ = json.Unmarshal(raw, &e)
		return status, e.Error
	}
	if status, code := post(AICompleteRequest{System: "你是万能助手", User: "u"}); status != http.StatusForbidden || code != "ai_unknown_app" {
		t.Fatalf("别的提示词应拒绝，管理员也一样: %d %s", status, code)
	}
	if status, code := post(AICompleteRequest{System: testTrialPrompt, User: strings.Repeat("a", maxHostedAIBytes)}); status != http.StatusRequestEntityTooLarge || code != "too_large" {
		t.Fatalf("太长: %d %s", status, code)
	}
	// 老接口不走额度，公开的服务不提供。
	for _, path := range []string{"recognize", "recognize_text", "chat", "rule-propose", "agent", "reflect"} {
		if status, _ := postJSON(t, srv.Client(), srv.URL+"/v1/ai/"+path, token, map[string]any{}); status != http.StatusNotFound {
			t.Fatalf("/v1/ai/%s 应当关闭: %d", path, status)
		}
	}
	if chat.calls != 0 {
		t.Fatalf("被拒绝的不该到模型: %d", chat.calls)
	}
	if status, _ := post(AICompleteRequest{System: testTrialPrompt, User: "u"}); status != http.StatusOK {
		t.Fatalf("App 的提示词应放行: %d", status)
	}
}

func TestTierTotalCapsEveryoneTogether(t *testing.T) {
	allowTestPrompt(t)
	plan := testPlan()
	plan.Tiers["normal"] = Tier{Name: "普通", AITokensPerDay: 200, AITokensPerDayTotal: 500}
	st, srv := newPlanServer(t, plan, meteredChat(100))
	a, b, c, d := planLogin(t, st, srv, "a"), planLogin(t, st, srv, "b"), planLogin(t, st, srv, "c"), planLogin(t, st, srv, "d")
	use := func(name, token string, want ...int) {
		t.Helper()
		for i, w := range want {
			if status, code := askHosted(t, srv, token); status != w || (w == http.StatusTooManyRequests && code != "ai_quota_exceeded") {
				t.Fatalf("%s 第 %d 次应为 %d: %d %s", name, i+1, w, status, code)
			}
		}
	}
	const ok, full = http.StatusOK, http.StatusTooManyRequests
	// 每人 200：a 用满了不影响 b。
	use("a", a, ok, ok, full)
	use("b", b, ok, ok, full)
	// 合计 500：c 自己还剩一半，但大家加起来满了；d 一次都没用过也要等明天。
	use("c", c, ok, full)
	use("d", d, full)
	if got := accountPlan(t, srv, c); got.AIUsed != 100 || got.AILimit != 200 || got.AIShared {
		t.Fatalf("账号页显示自己的那份: %+v", got)
	}
	// 赞助用户不受普通用户的合计影响。
	if err := st.SetUserTier("d", "supporter"); err != nil {
		t.Fatal(err)
	}
	use("赞助", d, ok)
}

func TestHostedUserRequestsRunOneByOne(t *testing.T) {
	allowTestPrompt(t)
	var running, peak atomic.Int64
	entered, finish := make(chan struct{}, 20), make(chan struct{})
	chat := &fakeChat{fn: func(ctx context.Context, _, _ string) (string, error) {
		if n := running.Add(1); n > peak.Load() {
			peak.Store(n)
		}
		defer running.Add(-1)
		entered <- struct{}{}
		<-finish
		addTokens(ctx, 200)
		return `{}`, nil
	}}
	plan := testPlan()
	plan.Tiers["normal"] = Tier{Name: "普通", AITokensPerDay: 200}
	st, srv := newPlanServer(t, plan, chat)
	a, b := planLogin(t, st, srv, "a"), planLogin(t, st, srv, "b")

	var wg sync.WaitGroup
	var mu sync.Mutex
	got := map[int]int{}
	send := func(token string, tally bool) {
		wg.Add(1)
		go func() {
			defer wg.Done()
			status, _ := askHosted(t, srv, token)
			if tally {
				mu.Lock()
				got[status]++
				mu.Unlock()
			}
		}()
	}
	for i := 0; i < 12; i++ {
		send(a, true)
	}
	// 一个在跑、四个排队，多出来的 7 个马上被告知正忙。
	eventually(t, "多出来的应马上返回", func() bool {
		mu.Lock()
		defer mu.Unlock()
		return got[http.StatusGatewayTimeout] == 12-aiGateQueue
	})
	<-entered
	// 别人不用等 a。
	send(b, false)
	select {
	case <-entered:
	case <-time.After(5 * time.Second):
		t.Fatal("一个人的请求不该挡住别人")
	}
	close(finish)
	wg.Wait()
	// 第一个就把当天额度用完了，排着的几个都不能再到模型。
	if got[http.StatusOK] != 1 || got[http.StatusTooManyRequests] != aiGateQueue-1 {
		t.Fatalf("同时发一堆也只能超一次: %v", got)
	}
	if peak.Load() != 2 {
		t.Fatalf("每人同时只能有一个: %d", peak.Load())
	}
}

func TestAIGateForgetsIdleUsers(t *testing.T) {
	g := newAIGate()
	leave, ok := g.enter(context.Background(), "a")
	if !ok {
		t.Fatal("空着应能进")
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, ok := g.enter(ctx, "a"); ok {
		t.Fatal("等不到应返回 false")
	}
	leave()
	if len(g.lanes) != 0 {
		t.Fatalf("没人用了应清掉: %d", len(g.lanes))
	}
	if leave, ok = g.enter(context.Background(), "a"); !ok {
		t.Fatal("清掉后还能再进")
	}
	leave()
}

func TestTrialCannotTakeSignedInSlots(t *testing.T) {
	allowTestPrompt(t)
	finish := make(chan struct{})
	var trialRunning atomic.Int64
	chat := &fakeChat{fn: func(ctx context.Context, _, user string) (string, error) {
		if user == "trial" {
			trialRunning.Add(1)
			<-finish
		}
		addTokens(ctx, 1)
		return `{}`, nil
	}}
	st, srv := newPlanServer(t, trialPlan(5, 100000, 50), chat)
	token := planLogin(t, st, srv, "a")
	var wg sync.WaitGroup
	defer wg.Wait()
	defer close(finish)
	for i := 0; i < aiHostedConcurrentRequests+2; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			callTrial(t, srv, http.MethodPost, "/v1/trial/complete", trialDevice(strings.Repeat("x", i)),
				AICompleteRequest{System: testTrialPrompt, User: "trial"}, nil)
		}()
	}
	eventually(t, "试用应占满自己的名额", func() bool { return trialRunning.Load() == aiTrialConcurrentRequests })
	if status, code := askHosted(t, srv, token); status != http.StatusOK {
		t.Fatalf("试用再多也不影响登录用户: %d %s", status, code)
	}
	if n := trialRunning.Load(); n != aiTrialConcurrentRequests {
		t.Fatalf("试用同时最多 %d 个: %d", aiTrialConcurrentRequests, n)
	}
}

// 真的模型客户端：问到一半断开，用量要记到这个人头上。
func TestInterruptedRequestsStillCount(t *testing.T) {
	allowTestPrompt(t)
	asked := make(chan struct{}, 4)
	hold := make(chan struct{})
	upstream := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
		asked <- struct{}{}
		<-hold
	}))
	defer upstream.Close()
	defer close(hold)
	plan := trialPlan(5, 100000, 5)
	plan.Tiers["normal"] = Tier{Name: "普通", AITokensPerDay: 100000, AITokensPerDayTotal: 200000}
	st := newTestStore(t)
	cfg := AIConfig{APIKey: "k", BaseURL: upstream.URL, Model: "m"}
	ai := newAIService(cfg, &fakeOCR{}, newDeepSeekChat(cfg))
	srv := httptest.NewServer(newAPIHandlerWithPlan(st, nil, ai, plan))
	defer srv.Close()
	token := planLogin(t, st, srv, "a")
	text := strings.Repeat("a", 3000)
	body, _ := json.Marshal(AICompleteRequest{System: testTrialPrompt, User: text})
	day := planDay(time.Now())

	leaveHalfway := func(path string, header map[string]string) {
		t.Helper()
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()
		req, _ := http.NewRequestWithContext(ctx, http.MethodPost, srv.URL+path, bytes.NewReader(body))
		for k, v := range header {
			req.Header.Set(k, v)
		}
		done := make(chan struct{})
		go func() {
			defer close(done)
			if resp, err := srv.Client().Do(req); err == nil {
				resp.Body.Close()
			}
		}()
		<-asked
		cancel()
		<-done
	}
	leaveHalfway("/v1/ai/complete", map[string]string{"Authorization": "Bearer " + token})
	eventually(t, "断开的请求也要记到合计里", func() bool { return st.AIUsage(day, "tier:normal") >= 1000 })
	if got := accountPlan(t, srv, token); got.AIUsed < 1000 || got.AIUsed > 2000 {
		t.Fatalf("断开的请求按发出去的内容粗算: %+v", got)
	}

	device := trialDevice("a")
	leaveHalfway("/v1/trial/complete", map[string]string{trialDeviceHeader: device})
	eventually(t, "试用断开也要记", func() bool { return st.AIUsage(day, trialScope) >= 1000 })
	if used, _ := st.TrialUsed(sha256Hex("trial:" + device)); used != 1 {
		t.Fatalf("人先走了的试用要算一次: %d", used)
	}

	// 是服务器自己等超时、人还在等：记用量，但次数退给人家。
	ai.timeout = 50 * time.Millisecond
	if code, e := askTrial(t, srv, device, nil); code != http.StatusBadGateway || e != "llm_failed" {
		t.Fatalf("超时: %d %s", code, e)
	}
	if used, _ := st.TrialUsed(sha256Hex("trial:" + device)); used != 1 {
		t.Fatalf("服务器超时不该扣次数: %d", used)
	}
}
