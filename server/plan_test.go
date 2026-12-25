package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func testPlan() *Plan {
	return &Plan{
		Notice:      "开发者自费提供",
		DonateURL:   "https://example.com/donate",
		DefaultTier: "normal",
		Tiers: map[string]Tier{
			"normal":    {Name: "普通", AITokensPerDay: 200, AIShared: true, StorageMB: 1},
			"supporter": {Name: "赞助", AITokensPerDay: 200, StorageMB: 2},
			"admin":     {Name: "管理员"},
		},
	}
}

func newPlanServer(t *testing.T, plan *Plan, chat ChatClient) (*Store, *httptest.Server) {
	t.Helper()
	st := newTestStore(t)
	ai := newAIService(AIConfig{APIKey: "k", Model: "m"}, &fakeOCR{}, chat)
	srv := httptest.NewServer(newAPIHandlerWithPlan(st, log.New(&safeBuffer{}, "", 0), ai, plan))
	t.Cleanup(srv.Close)
	return st, srv
}

func planLogin(t *testing.T, st *Store, srv *httptest.Server, name string) string {
	t.Helper()
	mustAddUser(t, st, name, name, name+"-home", "pw")
	return loginViaHTTP(t, srv.Client(), srv.URL, name, "pw", "d-"+name, "d").Token
}

func accountPlan(t *testing.T, srv *httptest.Server, token string) AccountPlanResponse {
	t.Helper()
	status, _, raw := doRequest(t, srv.Client(), http.MethodGet, srv.URL+"/v1/account/plan", token, nil)
	var out AccountPlanResponse
	if err := json.Unmarshal(raw, &out); err != nil || status != http.StatusOK {
		t.Fatalf("account plan: status=%d body=%s", status, raw)
	}
	return out
}

func TestLoadPlan(t *testing.T) {
	if p, err := loadPlan("  "); p != nil || err != nil {
		t.Fatalf("不给文件应当没有等级: %v %v", p, err)
	}
	write := func(v any) string {
		path := filepath.Join(t.TempDir(), "plan.json")
		data, _ := json.Marshal(v)
		if err := os.WriteFile(path, data, 0o600); err != nil {
			t.Fatal(err)
		}
		return path
	}
	if p, err := loadPlan(write(testPlan())); err != nil || p.Tiers["normal"].AITokensPerDay != 200 {
		t.Fatalf("正常文件应能读: %v", err)
	}
	bad := []*Plan{
		{DefaultTier: "normal"},
		{DefaultTier: "x", Tiers: map[string]Tier{"normal": {Name: "普通"}}},
		{DefaultTier: "normal", Tiers: map[string]Tier{"normal": {}}},
		{DefaultTier: "normal", Tiers: map[string]Tier{"normal": {Name: "普通", StorageMB: -1}}},
		{DefaultTier: "normal", Tiers: map[string]Tier{"normal": {Name: "普通", AITokensPerDayTotal: -1}}},
		{DefaultTier: "normal", Tiers: map[string]Tier{"normal": {Name: "普通", AITokensPerDay: 1, AIShared: true, AITokensPerDayTotal: 2}}},
		{DefaultTier: "normal", DonateURL: "http://x", Tiers: map[string]Tier{"normal": {Name: "普通"}}},
	}
	for i, p := range bad {
		if _, err := loadPlan(write(p)); err == nil {
			t.Fatalf("第 %d 个错误的文件不该通过", i)
		}
	}
	if _, err := loadPlan(filepath.Join(t.TempDir(), "missing.json")); err == nil {
		t.Fatal("文件不存在应报错")
	}
}

func TestNoPlanMeansNoLimits(t *testing.T) {
	chat := &fakeChat{fn: func(ctx context.Context, _, _ string) (string, error) {
		addTokens(ctx, 1_000_000)
		return `{}`, nil
	}}
	st, srv := newPlanServer(t, nil, chat)
	token := planLogin(t, st, srv, "u")
	for i := 0; i < 3; i++ {
		if status, raw := postJSON(t, srv.Client(), srv.URL+"/v1/ai/complete", token, AICompleteRequest{System: "a", User: "b"}); status != http.StatusOK {
			t.Fatalf("没有等级文件不该限额: %d %s", status, raw)
		}
	}
	status, _, raw := doRequest(t, srv.Client(), http.MethodGet, srv.URL+"/v1/server/info", "", nil)
	if status != http.StatusOK || string(bytes.TrimSpace(raw)) != `{"hosted":false}` {
		t.Fatalf("server info: %d %s", status, raw)
	}
	if got := accountPlan(t, srv, token); got.Hosted || got.AILimit != 0 {
		t.Fatalf("不该有额度: %+v", got)
	}
}

func TestAIQuotaSharedAndPerUser(t *testing.T) {
	allowTestPrompt(t)
	chat := &fakeChat{fn: func(ctx context.Context, _, _ string) (string, error) {
		addTokens(ctx, 150)
		return `{}`, nil
	}}
	st, srv := newPlanServer(t, testPlan(), chat)
	a, b, c, d := planLogin(t, st, srv, "a"), planLogin(t, st, srv, "b"), planLogin(t, st, srv, "c"), planLogin(t, st, srv, "d")
	if err := st.SetUserTier("c", "supporter"); err != nil {
		t.Fatal(err)
	}
	if err := st.SetUserTier("d", "admin"); err != nil {
		t.Fatal(err)
	}
	if err := st.SetUserTier("nobody", "admin"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("没有这个用户应报错: %v", err)
	}
	ask := func(token string) (int, string) {
		status, raw := postJSON(t, srv.Client(), srv.URL+"/v1/ai/complete", token, AICompleteRequest{System: testTrialPrompt, User: "b"})
		var e ErrorResponse
		_ = json.Unmarshal(raw, &e)
		return status, e.Error
	}
	// 普通用户合用 200：a 用 150，b 再用 150 后就满了，两个人都不能再用。
	for _, token := range []string{a, b} {
		if status, _ := ask(token); status != http.StatusOK {
			t.Fatalf("额度内应当能用: %d", status)
		}
	}
	for _, token := range []string{a, b} {
		if status, code := ask(token); status != http.StatusTooManyRequests || code != "ai_quota_exceeded" {
			t.Fatalf("合用的额度满了应拒绝: %d %s", status, code)
		}
	}
	if chat.calls != 2 {
		t.Fatalf("超额的请求不该到模型: %d", chat.calls)
	}
	if got := accountPlan(t, srv, a); !got.Hosted || got.TierName != "普通" || got.AIUsed != 300 || got.AILimit != 200 ||
		!got.AIShared || got.Notice == "" || got.DonateURL == "" {
		t.Fatalf("账号额度: %+v", got)
	}
	// 赞助用户每人一份，不受普通用户影响；用满自己的也会停。
	for i, want := range []int{http.StatusOK, http.StatusOK, http.StatusTooManyRequests} {
		if status, _ := ask(c); status != want {
			t.Fatalf("赞助用户第 %d 次: %d", i+1, status)
		}
	}
	if got := accountPlan(t, srv, c); got.Tier != "supporter" || got.AIUsed != 300 || got.AIShared {
		t.Fatalf("赞助用户额度: %+v", got)
	}
	// 管理员不限，也不记账。
	for i := 0; i < 3; i++ {
		if status, _ := ask(d); status != http.StatusOK {
			t.Fatalf("管理员不该受限: %d", status)
		}
	}
	// 第二天清零。
	tomorrow := planDay(time.Now().Add(24 * time.Hour))
	if st.AIUsage(tomorrow, "tier:normal") != 0 {
		t.Fatal("明天的用量应当是 0")
	}
	// 等级被从文件里删掉的用户，按默认等级算。
	if err := st.SetUserTier("c", "gone"); err != nil {
		t.Fatal(err)
	}
	if status, _ := ask(c); status != http.StatusTooManyRequests {
		t.Fatalf("回到默认等级后应受合用额度限制: %d", status)
	}
}

func TestDeepSeekReportsTokens(t *testing.T) {
	reply := `{"choices":[{"message":{"content":"{}"}}],"usage":{"total_tokens":42}}`
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(reply))
	}))
	defer upstream.Close()
	chat := newDeepSeekChat(AIConfig{APIKey: "k", BaseURL: upstream.URL, Model: "m"})
	meter := &tokenMeter{}
	if _, err := chat.Complete(withTokenMeter(context.Background(), meter), "s", "u"); err != nil {
		t.Fatal(err)
	}
	if meter.used.Load() != 42 {
		t.Fatalf("应按模型报的用量记: %d", meter.used.Load())
	}
	// 模型没报用量时粗算一个，不能是 0。
	reply = `{"choices":[{"message":{"content":"{}"}}]}`
	meter = &tokenMeter{}
	if _, err := chat.Complete(withTokenMeter(context.Background(), meter), "s", "u"); err != nil {
		t.Fatal(err)
	}
	if meter.used.Load() <= 0 {
		t.Fatal("没报用量时也要记")
	}
	// 没有计量的请求照常能用。
	if _, err := chat.Complete(context.Background(), "s", "u"); err != nil {
		t.Fatal(err)
	}
}

func TestStorageQuota(t *testing.T) {
	st, srv := newPlanServer(t, testPlan(), &fakeChat{})
	owner := planLogin(t, st, srv, "owner")
	put := func(token string, data []byte, ledger string) (int, string) {
		sum := sha256.Sum256(data)
		req, _ := http.NewRequest(http.MethodPut, srv.URL+"/v1/blobs/"+hex.EncodeToString(sum[:]), bytes.NewReader(data))
		req.Header.Set("Authorization", "Bearer "+token)
		if ledger != "" {
			req.Header.Set(ledgerHeader, ledger)
		}
		resp, err := srv.Client().Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		var e ErrorResponse
		_ = json.NewDecoder(resp.Body).Decode(&e)
		return resp.StatusCode, e.Error
	}
	blob := func(fill byte) []byte { return bytes.Repeat([]byte{fill}, 600<<10) }
	if status, _ := put(owner, blob(1), ""); status != http.StatusOK {
		t.Fatalf("空间内应能传: %d", status)
	}
	if status, code := put(owner, blob(2), ""); status != http.StatusForbidden || code != "storage_quota_exceeded" {
		t.Fatalf("超出 1 MB 应拒绝: %d %s", status, code)
	}
	if status, _ := put(owner, blob(1), ""); status != http.StatusOK {
		t.Fatalf("同一张图重传不该被拒: %d", status)
	}
	if got := accountPlan(t, srv, owner); got.StorageUsed != 600<<10 || got.StorageLimit != 1<<20 {
		t.Fatalf("空间用量: %+v", got)
	}

	// 家人往主人的账本里传图，算主人的空间，不算家人自己的。
	guest := planLogin(t, st, srv, "guest")
	status, raw := postJSON(t, srv.Client(), srv.URL+"/v1/ledgers/share", owner, map[string]any{})
	var share struct {
		Code string `json:"code"`
	}
	if err := json.Unmarshal(raw, &share); err != nil || status != http.StatusOK || share.Code == "" {
		t.Fatalf("share: %d %s", status, raw)
	}
	status, raw = postJSON(t, srv.Client(), srv.URL+"/v1/ledgers/join", guest, map[string]any{"code": share.Code})
	var joined struct {
		Ledger LedgerInfo `json:"ledger"`
	}
	if err := json.Unmarshal(raw, &joined); err != nil || status != http.StatusOK || joined.Ledger.UUID == "" {
		t.Fatalf("join: %d %s", status, raw)
	}
	if status, code := put(guest, blob(3), joined.Ledger.UUID); status != http.StatusForbidden || code != "storage_quota_exceeded" {
		t.Fatalf("主人的空间满了，家人也不能往里传: %d %s", status, code)
	}
	if got := accountPlan(t, srv, guest); got.StorageUsed != 0 {
		t.Fatalf("家人自己的空间不该被占: %+v", got)
	}

	// 升级后空间变大。
	if err := st.SetUserTier("owner", "supporter"); err != nil {
		t.Fatal(err)
	}
	if status, _ := put(owner, blob(2), ""); status != http.StatusOK {
		t.Fatalf("升级后应能传: %d", status)
	}
}
