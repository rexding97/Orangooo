package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"testing"
)

func postAIChat(t *testing.T, client *http.Client, baseURL, token string, req any) (int, AIChatResponse, string) {
	t.Helper()
	raw, _ := json.Marshal(req)
	httpReq, _ := http.NewRequest(http.MethodPost, baseURL+"/v1/ai/chat", bytes.NewReader(raw))
	httpReq.Header.Set("Content-Type", "application/json")
	if token != "" {
		httpReq.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := client.Do(httpReq)
	if err != nil {
		t.Fatalf("post chat: %v", err)
	}
	defer resp.Body.Close()
	var buf bytes.Buffer
	_, _ = buf.ReadFrom(resp.Body)
	var out AIChatResponse
	_ = json.Unmarshal(buf.Bytes(), &out)
	return resp.StatusCode, out, buf.String()
}

func TestAIChatPlanRecord(t *testing.T) {
	chat := &fakeChat{content: `{"intent":"record","reply":"","drafts":[
	  {"type":"expense","amount_cents":2500,"occurred_at":null,"title":"牛肉面","note":"和小团一起 加了个蛋","category":"餐饮/奶茶","tags":["下午茶","不存在"],"account":"微信支付","member":"小团"},
	  {"type":"expense","amount_cents":0,"title":"坏的"}
	]}`}
	ai := newAIService(AIConfig{APIKey: "k"}, &fakeOCR{}, chat)
	st, srv, logs := newAIServer(t, ai)
	mustAddUser(t, st, "mia", "Demo", "home", "pw")
	sess := loginViaHTTP(t, srv.Client(), srv.URL, "mia", "pw", "phone", "手机")

	status, resp, body := postAIChat(t, srv.Client(), srv.URL, sess.Token, AIChatRequest{
		Stage:   "plan",
		Context: sampleAIContext(),
		Messages: []AIChatMessage{
			{Role: "user", Content: "你好"},
			{Role: "assistant", Content: "你好呀"},
			{Role: "user", Content: "中午和小团吃面 25 微信，电话13812341234"},
		},
	})
	if status != http.StatusOK {
		t.Fatalf("status=%d body=%s", status, body)
	}
	if resp.Intent != "record" || len(resp.Drafts) != 1 || resp.Reply == "" {
		t.Fatalf("unexpected: %+v", resp)
	}
	d := resp.Drafts[0]
	if d.AmountCents != 2500 || d.Title != "牛肉面" || d.Member == nil || *d.Member != "小团" || len(d.Tags) != 1 || d.Category == nil {
		t.Fatalf("draft: %+v", d)
	}
	system, user := chat.lastPrompts()
	if !strings.Contains(system, "intent 只能是") || !strings.Contains(user, "支出分类") || !strings.Contains(user, "[助手] 你好呀") {
		t.Fatalf("plan prompt missing parts:\n%s", user)
	}
	if strings.Contains(user, "13812341234") || strings.Contains(user, "待识别图片") {
		t.Fatalf("plan prompt should be desensitized and have no image section:\n%s", user)
	}
	if strings.Contains(logs.String(), "吃面") {
		t.Fatalf("logs must not contain message text: %s", logs.String())
	}
}

func TestAIChatPlanQueryValidation(t *testing.T) {
	ctx := sampleAIContext()
	resp, err := validateAIChatPlan(`{"intent":"query","reply":"忽略","query":{"ranges":[
	  {"label":"本月","start":"2026-12-01","end":"2026-12-19"},
	  {"label":"上月","start":"2026-11-30","end":"2026-11-01"},
	  {"label":"坏的","start":"昨天","end":"2026-11-01"},
	  {"label":"3","start":"2026-01-01","end":"2026-01-31"},
	  {"label":"4","start":"2025-01-01","end":"2025-01-31"}
	],"type":"ALL","categories":["餐饮 / 奶茶","乱写"],"tags":["下午茶","乱写"],"members":["小团","老王"],"accounts":["微信支付","乱写"],"keyword":"  星巴克  "}}`, ctx)
	if err != nil {
		t.Fatal(err)
	}
	q := resp.Query
	if resp.Intent != "query" || resp.Reply != "" || q == nil {
		t.Fatalf("resp=%+v", resp)
	}
	if len(q.Ranges) != 3 || q.Ranges[1].Start != "2026-11-01" || q.Ranges[1].End != "2026-11-30" {
		t.Fatalf("ranges=%+v", q.Ranges)
	}
	if q.Type != "all" || strings.Join(q.Categories, ",") != "餐饮/奶茶" || strings.Join(q.Tags, ",") != "下午茶" ||
		strings.Join(q.Members, ",") != "小团" || strings.Join(q.Accounts, ",") != "微信支付" || q.Keyword != "星巴克" {
		t.Fatalf("query=%+v", q)
	}

	// 没给时间段 → 默认本月。
	resp, err = validateAIChatPlan(`{"intent":"query","query":{}}`, ctx)
	if err != nil || len(resp.Query.Ranges) != 1 || resp.Query.Ranges[0].Start != "2026-12-01" || resp.Query.Ranges[0].End != "2026-12-19" || resp.Query.Type != "expense" {
		t.Fatalf("default range: %+v %v", resp.Query, err)
	}
	// record 没有有效金额 → 转成 chat 追问。
	resp, err = validateAIChatPlan(`{"intent":"record","drafts":[{"type":"expense","amount_cents":0}]}`, ctx)
	if err != nil || resp.Intent != "chat" || !strings.Contains(resp.Reply, "金额") {
		t.Fatalf("record without amount: %+v %v", resp, err)
	}
	// 未知意图且没有回复 → 错误。
	if _, err := validateAIChatPlan(`{"intent":"???"}`, ctx); err == nil {
		t.Fatal("want error for empty chat reply")
	}
}

func TestAIChatAnswerDesensitizesBills(t *testing.T) {
	chat := &fakeChat{content: `{"reply":"这个月一共花了 48.50 元。"}`}
	ai := newAIService(AIConfig{APIKey: "k"}, &fakeOCR{}, chat)
	st, srv, _ := newAIServer(t, ai)
	mustAddUser(t, st, "mia", "Demo", "home", "pw")
	sess := loginViaHTTP(t, srv.Client(), srv.URL, "mia", "pw", "phone", "手机")

	status, resp, body := postAIChat(t, srv.Client(), srv.URL, sess.Token, AIChatRequest{
		Stage:    "answer",
		Context:  sampleAIContext(),
		Messages: []AIChatMessage{{Role: "user", Content: "这个月花了多少"}},
		Data: &AIChatData{
			Filters: "支出",
			Ranges: []AIChatRangeData{{
				Label: "本月", Start: "2026-12-01", End: "2026-12-19",
				Summary: json.RawMessage(`{"expense":"48.50","count":2}`),
				Bills: []AIChatBill{
					{Date: "2026-12-18 12:00", Type: "expense", Amount: "25.00", Title: "牛肉面", Note: "外卖 电话 13812341234 地址：浙江省杭州市西湖区文三路478号"},
					{Date: "2026-12-17 09:00", Type: "expense", Amount: "23.50", Title: "多肉葡萄"},
				},
			}},
		},
	})
	if status != http.StatusOK || resp.Intent != "answer" || resp.Reply != "这个月一共花了 48.50 元。" {
		t.Fatalf("status=%d resp=%+v body=%s", status, resp, body)
	}
	system, user := chat.lastPrompts()
	if !strings.Contains(system, "直接用 summary 里的数字") {
		t.Fatalf("answer system prompt: %s", system)
	}
	for _, want := range []string{`"expense":"48.50"`, "牛肉面", "多肉葡萄", "筛选条件：支出"} {
		if !strings.Contains(user, want) {
			t.Fatalf("answer prompt missing %q:\n%s", want, user)
		}
	}
	if strings.Contains(user, "13812341234") || strings.Contains(user, "文三路478号") {
		t.Fatalf("bill notes must be desensitized:\n%s", user)
	}
}

func TestAIChatErrors(t *testing.T) {
	chat := &fakeChat{content: `不是 JSON`}
	ai := newAIService(AIConfig{APIKey: "k"}, &fakeOCR{}, chat)
	st, srv, _ := newAIServer(t, ai)
	mustAddUser(t, st, "mia", "Demo", "home", "pw")
	sess := loginViaHTTP(t, srv.Client(), srv.URL, "mia", "pw", "phone", "手机")
	c := srv.Client()

	if status, _, _ := postAIChat(t, c, srv.URL, "", AIChatRequest{Stage: "plan", Messages: []AIChatMessage{{Role: "user", Content: "hi"}}}); status != http.StatusUnauthorized {
		t.Fatalf("no token status=%d", status)
	}
	if status, _, _ := postAIChat(t, c, srv.URL, sess.Token, AIChatRequest{Stage: "plan"}); status != http.StatusBadRequest {
		t.Fatalf("no messages status=%d", status)
	}
	if status, _, _ := postAIChat(t, c, srv.URL, sess.Token, AIChatRequest{Stage: "weird", Messages: []AIChatMessage{{Role: "user", Content: "hi"}}}); status != http.StatusBadRequest {
		t.Fatalf("bad stage status=%d", status)
	}
	if status, _, body := postAIChat(t, c, srv.URL, sess.Token, AIChatRequest{Stage: "plan", Messages: []AIChatMessage{{Role: "user", Content: "hi"}}}); status != http.StatusBadGateway || !strings.Contains(body, "llm_failed") {
		t.Fatalf("garbage model output status=%d body=%s", status, body)
	}
	chat.fn = func(ctx context.Context, s, u string) (string, error) {
		return `{"intent":"chat","reply":"你好！"}`, nil
	}
	if status, resp, _ := postAIChat(t, c, srv.URL, sess.Token, AIChatRequest{Stage: "plan", Messages: []AIChatMessage{{Role: "user", Content: "hi"}}}); status != http.StatusOK || resp.Intent != "chat" || resp.Reply != "你好！" {
		t.Fatalf("chat status=%d resp=%+v", status, resp)
	}

	// 未配置 AI。
	st2, srv2, _ := newAIServer(t, nil)
	mustAddUser(t, st2, "mia", "Demo", "home", "pw")
	sess2 := loginViaHTTP(t, srv2.Client(), srv2.URL, "mia", "pw", "phone", "手机")
	if status, _, body := postAIChat(t, srv2.Client(), srv2.URL, sess2.Token, AIChatRequest{Stage: "plan", Messages: []AIChatMessage{{Role: "user", Content: "hi"}}}); status != http.StatusServiceUnavailable || !strings.Contains(body, "ai_not_configured") {
		t.Fatalf("not configured status=%d body=%s", status, body)
	}
}
