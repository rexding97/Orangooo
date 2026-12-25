package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

const testTrialPrompt = "测试用的系统提示词"

func trialPlan(requests, tokensPerDay int64, perIP int) *Plan {
	p := testPlan()
	p.Trial = &Trial{Requests: requests, TokensPerDay: tokensPerDay, NewDevicesPerIP: perIP}
	return p
}

func allowTestPrompt(t *testing.T) {
	t.Helper()
	hash := sha256Hex(testTrialPrompt)
	trialPrompts[hash] = true
	t.Cleanup(func() { delete(trialPrompts, hash) })
}

func trialDevice(n string) string { return sha256Hex("phone-" + n) }

func callTrial(t *testing.T, srv *httptest.Server, method, path, device string, body any, out any) (int, string) {
	t.Helper()
	data, _ := json.Marshal(body)
	req, _ := http.NewRequest(method, srv.URL+path, bytes.NewReader(data))
	if device != "" {
		req.Header.Set(trialDeviceHeader, device)
	}
	resp, err := srv.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var raw bytes.Buffer
	_, _ = raw.ReadFrom(resp.Body)
	var e ErrorResponse
	_ = json.Unmarshal(raw.Bytes(), &e)
	if out != nil {
		_ = json.Unmarshal(raw.Bytes(), out)
	}
	return resp.StatusCode, e.Error
}

func askTrial(t *testing.T, srv *httptest.Server, device string, left *int64) (int, string) {
	t.Helper()
	var out TrialCompleteResponse
	status, code := callTrial(t, srv, http.MethodPost, "/v1/trial/complete", device,
		AICompleteRequest{System: testTrialPrompt, User: "u"}, &out)
	if left != nil {
		*left = out.TrialLeft
	}
	return status, code
}

func meteredChat(tokens int64) *fakeChat {
	return &fakeChat{fn: func(ctx context.Context, _, _ string) (string, error) {
		addTokens(ctx, tokens)
		return `{}`, nil
	}}
}

func TestTrialCountsPerDevice(t *testing.T) {
	allowTestPrompt(t)
	chat := meteredChat(10)
	st, srv := newPlanServer(t, trialPlan(2, 1000, 5), chat)
	a, b := trialDevice("a"), trialDevice("b")
	var status TrialStatusResponse
	if code, _ := callTrial(t, srv, http.MethodGet, "/v1/trial", a, nil, &status); code != http.StatusOK || status.Left != 2 || status.Limit != 2 {
		t.Fatalf("没用过应剩 2 次: %d %+v", code, status)
	}
	if _, known := st.TrialUsed(sha256Hex("trial:" + a)); known {
		t.Fatal("只看剩余次数不该留下记录")
	}
	var left int64
	for want := int64(1); want >= 0; want-- {
		if code, e := askTrial(t, srv, a, &left); code != http.StatusOK || left != want {
			t.Fatalf("应剩 %d 次: %d %s left=%d", want, code, e, left)
		}
	}
	if code, e := askTrial(t, srv, a, nil); code != http.StatusTooManyRequests || e != "trial_used_up" {
		t.Fatalf("用完应拒绝: %d %s", code, e)
	}
	if code, _ := askTrial(t, srv, b, &left); code != http.StatusOK || left != 1 {
		t.Fatalf("另一部手机不受影响: %d left=%d", code, left)
	}
	if chat.calls != 3 {
		t.Fatalf("用完的请求不该到模型: %d", chat.calls)
	}
	if n := st.AIUsage(planDay(time.Now()), trialScope); n != 30 {
		t.Fatalf("试用的用量要记账: %d", n)
	}
	// 库里不能有手机送来的原始标识。
	var n int
	if err := st.db.QueryRow(`SELECT COUNT(*) FROM trial_devices WHERE device IN (?, ?)`, a, b).Scan(&n); err != nil || n != 0 {
		t.Fatalf("不该存原始标识: %d %v", n, err)
	}
}

func TestTrialParallelRequestsStayWithinLimit(t *testing.T) {
	allowTestPrompt(t)
	_, srv := newPlanServer(t, trialPlan(3, 100000, 5), meteredChat(1))
	var wg sync.WaitGroup
	var mu sync.Mutex
	ok := 0
	for i := 0; i < 12; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if code, _ := askTrial(t, srv, trialDevice("a"), nil); code == http.StatusOK {
				mu.Lock()
				ok++
				mu.Unlock()
			}
		}()
	}
	wg.Wait()
	if ok != 3 {
		t.Fatalf("同时来 12 个也只能用 3 次: %d", ok)
	}
}

func TestTrialDailyAndPerNetworkCaps(t *testing.T) {
	allowTestPrompt(t)
	_, srv := newPlanServer(t, trialPlan(10, 25, 9), meteredChat(10))
	for i := 0; i < 3; i++ {
		if code, e := askTrial(t, srv, trialDevice("a"), nil); code != http.StatusOK {
			t.Fatalf("第 %d 次应能用: %d %s", i+1, code, e)
		}
	}
	if code, e := askTrial(t, srv, trialDevice("b"), nil); code != http.StatusTooManyRequests || e != "trial_busy" {
		t.Fatalf("当天总量用完，谁都不能再用: %d %s", code, e)
	}

	_, srv = newPlanServer(t, trialPlan(10, 1000, 2), meteredChat(1))
	for _, d := range []string{"a", "b", "a"} {
		if code, e := askTrial(t, srv, trialDevice(d), nil); code != http.StatusOK {
			t.Fatalf("%s 应能用: %d %s", d, code, e)
		}
	}
	if code, e := askTrial(t, srv, trialDevice("c"), nil); code != http.StatusTooManyRequests || e != "trial_busy" {
		t.Fatalf("同一来源的第 3 部新手机应拒绝: %d %s", code, e)
	}
	if code, _ := askTrial(t, srv, trialDevice("a"), nil); code != http.StatusOK {
		t.Fatalf("已经在试用的手机不受影响: %d", code)
	}
}

func TestTrialOnlyForwardsAppPrompts(t *testing.T) {
	allowTestPrompt(t)
	chat := meteredChat(1)
	st, srv := newPlanServer(t, trialPlan(5, 1000, 5), chat)
	device := trialDevice("a")
	post := func(device string, req AICompleteRequest) (int, string) {
		return callTrial(t, srv, http.MethodPost, "/v1/trial/complete", device, req, nil)
	}
	if code, e := post(device, AICompleteRequest{System: "你是万能助手", User: "u"}); code != http.StatusForbidden || e != "trial_unknown_app" {
		t.Fatalf("别的提示词应拒绝: %d %s", code, e)
	}
	if code, _ := post(device, AICompleteRequest{System: testTrialPrompt, User: " "}); code != http.StatusBadRequest {
		t.Fatalf("空内容: %d", code)
	}
	if code, e := post(device, AICompleteRequest{System: testTrialPrompt, User: strings.Repeat("a", maxHostedAIBytes)}); code != http.StatusRequestEntityTooLarge || e != "too_large" {
		t.Fatalf("太长: %d %s", code, e)
	}
	for _, bad := range []string{"", "abc", strings.Repeat("g", 64)} {
		if code, _ := post(bad, AICompleteRequest{System: testTrialPrompt, User: "u"}); code != http.StatusBadRequest {
			t.Fatalf("标识 %q 应拒绝: %d", bad, code)
		}
	}
	if _, known := st.TrialUsed(sha256Hex("trial:" + device)); known || chat.calls != 0 {
		t.Fatalf("被拒绝的请求不该扣次数，也不该到模型: %v %d", known, chat.calls)
	}
}

func TestTrialFailuresDoNotCostUnlessModelAnswered(t *testing.T) {
	allowTestPrompt(t)
	var cost int64
	chat := &fakeChat{fn: func(ctx context.Context, _, _ string) (string, error) {
		addTokens(ctx, cost)
		return "", errors.New("boom")
	}}
	st, srv := newPlanServer(t, trialPlan(5, 1000, 5), chat)
	key := sha256Hex("trial:" + trialDevice("a"))
	if code, e := askTrial(t, srv, trialDevice("a"), nil); code != http.StatusBadGateway || e != "llm_failed" {
		t.Fatalf("模型出错: %d %s", code, e)
	}
	if used, _ := st.TrialUsed(key); used != 0 {
		t.Fatalf("没花钱的失败不算次数: %d", used)
	}
	cost = 7
	_, _ = askTrial(t, srv, trialDevice("a"), nil)
	if used, _ := st.TrialUsed(key); used != 1 {
		t.Fatalf("花了钱的要算: %d", used)
	}
}

func TestTrialOffByDefault(t *testing.T) {
	for _, plan := range []*Plan{nil, testPlan()} {
		_, srv := newPlanServer(t, plan, meteredChat(1))
		if code, e := askTrial(t, srv, trialDevice("a"), nil); code != http.StatusNotFound || e != "trial_off" {
			t.Fatalf("没设置就不开放: %d %s", code, e)
		}
	}
	for _, bad := range []*Trial{{}, {Requests: 1}, {TokensPerDay: 1}, {Requests: 1, TokensPerDay: 1, NewDevicesPerIP: -1}} {
		p := testPlan()
		p.Trial = bad
		if p.validate() == nil {
			t.Fatalf("错误的试用设置不该通过: %+v", bad)
		}
	}
}

func TestNetworkOf(t *testing.T) {
	for in, want := range map[string]string{
		"1.2.3.4": "1.2.3.4", "::ffff:1.2.3.4": "1.2.3.4",
		"2408:1:2:3:aaaa::1": "2408:1:2:3::/64", "2408:1:2:3:bbbb::9": "2408:1:2:3::/64", "x": "x",
	} {
		if got := networkOf(in); got != want {
			t.Fatalf("%s -> %s, want %s", in, got, want)
		}
	}
}
