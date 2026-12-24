package main

import (
	"encoding/json"
	"net/http"
	"strings"
	"testing"
)

func TestAICompleteForwardsVerbatim(t *testing.T) {
	chat := &fakeChat{content: `{"ok":true}`}
	st, srv, logs := newAIServer(t, newAIService(AIConfig{APIKey: "k", Model: "m1"}, &fakeOCR{}, chat))
	mustAddUser(t, st, "u", "U", "home", "pw")
	token := loginViaHTTP(t, srv.Client(), srv.URL, "u", "pw", "d", "d").Token
	url := srv.URL + "/v1/ai/complete"

	status, raw := postJSON(t, srv.Client(), url, token, AICompleteRequest{System: "说明书", User: "秘密内容"})
	var out AICompleteResponse
	if err := json.Unmarshal(raw, &out); err != nil || status != http.StatusOK || out.Content != `{"ok":true}` || out.Model != "m1" {
		t.Fatalf("status=%d body=%s", status, raw)
	}
	if system, user := chat.lastPrompts(); system != "说明书" || user != "秘密内容" {
		t.Fatalf("应原样转发: %q %q", system, user)
	}
	if strings.Contains(logs.String(), "秘密内容") {
		t.Fatal("日志不能记内容")
	}
	if status, _ := postJSON(t, srv.Client(), url, "", AICompleteRequest{System: "a", User: "b"}); status != http.StatusUnauthorized {
		t.Fatalf("没登录应 401，得到 %d", status)
	}
	if status, _ := postJSON(t, srv.Client(), url, token, AICompleteRequest{System: "a"}); status != http.StatusBadRequest {
		t.Fatalf("空内容应 400，得到 %d", status)
	}
	if status, _ := postJSON(t, srv.Client(), url, token, AICompleteRequest{System: "a", User: strings.Repeat("x", maxAICompleteBytes)}); status != http.StatusBadRequest {
		t.Fatalf("超长应 400，得到 %d", status)
	}
	chat.err = http.ErrHandlerTimeout
	if status, _ := postJSON(t, srv.Client(), url, token, AICompleteRequest{System: "a", User: "b"}); status != http.StatusBadGateway {
		t.Fatalf("模型出错应 502，得到 %d", status)
	}
}

func TestAIOCRReturnsTextsInOrder(t *testing.T) {
	ocr := &fakeOCR{results: map[string]OCRResult{"one": {Text: "第一张"}, "two": {Text: "第二张"}}}
	chat := &fakeChat{}
	st, srv, _ := newAIServer(t, newAIService(AIConfig{APIKey: "k"}, ocr, chat))
	mustAddUser(t, st, "u", "U", "home", "pw")
	token := loginViaHTTP(t, srv.Client(), srv.URL, "u", "pw", "d", "d").Token
	status, raw := postAIImages(t, srv.Client(), srv.URL+"/v1/ai/ocr", token, "", []testUploadFile{{data: []byte("one")}, {data: []byte("two")}})
	var out AIOCRResponse
	if err := json.Unmarshal(raw, &out); err != nil || status != http.StatusOK || strings.Join(out.Texts, ",") != "第一张,第二张" {
		t.Fatalf("status=%d body=%s", status, raw)
	}
	if chat.calls != 0 {
		t.Fatal("认字不应经过模型")
	}
}
