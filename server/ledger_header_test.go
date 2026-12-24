package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"testing"
)

// doLedgerRequest 与 doRequest 相同，但带上 X-Ledger-Uuid（可以是空串或多个值）。
func doLedgerRequest(t *testing.T, client *http.Client, method, url, token string, body []byte, ledgerUUID ...string) (int, http.Header, []byte) {
	t.Helper()
	req, err := http.NewRequest(method, url, bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Authorization", "Bearer "+token)
	for _, v := range ledgerUUID {
		req.Header.Add("X-Ledger-Uuid", v)
	}
	resp, err := client.Do(req)
	if err != nil {
		t.Fatalf("%s %s: %v", method, url, err)
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	return resp.StatusCode, resp.Header.Clone(), data
}

func billPush(t *testing.T, uuid string) []byte {
	t.Helper()
	body, err := json.Marshal(PushRequest{Records: []Record{{
		Table: "bills", UUID: uuid, Rev: 1, UpdatedAt: "2026-12-19T10:00:00Z", DeviceID: "phone",
		Data: json.RawMessage(`{"type":"expense","amount":1}`),
	}}})
	if err != nil {
		t.Fatal(err)
	}
	return body
}

func hasRecord(t *testing.T, body []byte, uuid string) bool {
	t.Helper()
	var page PullResponse
	if err := json.Unmarshal(body, &page); err != nil {
		t.Fatalf("decode pull: %v body=%s", err, body)
	}
	for _, r := range page.Records {
		if r.UUID == uuid {
			return true
		}
	}
	return false
}

func createLedgerViaHTTP(t *testing.T, client *http.Client, base, token, name string) LedgerSessionResponse {
	t.Helper()
	status, body := postJSON(t, client, base+"/v1/ledgers", token, CreateLedgerRequest{Name: name})
	if status != http.StatusOK {
		t.Fatalf("create ledger: %d %s", status, body)
	}
	var out LedgerSessionResponse
	if err := json.Unmarshal(body, &out); err != nil {
		t.Fatal(err)
	}
	return out
}

// 同一账号两台手机：甲切到账本 B 后，还停在 A 的乙继续推送，不能写进 B。
func TestLedgerHeaderKeepsOtherPhoneInItsLedger(t *testing.T) {
	_, srv, _ := newTestHTTPServer(t)
	client, base := srv.Client(), srv.URL
	phone1 := registerViaHTTP(t, client, base, "alice", "Alice", "pw-alice", "A")
	phone2 := loginViaHTTP(t, client, base, "alice", "pw-alice", "phone-2", "手机乙")
	ledgerA := phone1.Ledger.UUID
	ledgerB := createLedgerViaHTTP(t, client, base, phone1.Token, "B").Ledger.UUID // 甲切到 B

	status, header, body := doLedgerRequest(t, client, http.MethodPost, base+"/v1/sync/push", phone2.Token, billPush(t, "bill-a"), ledgerA)
	if status != http.StatusOK || header.Get("X-Ledger-Uuid") != ledgerA {
		t.Fatalf("push: %d echo=%q body=%s", status, header.Get("X-Ledger-Uuid"), body)
	}
	for ledger, want := range map[string]bool{ledgerA: true, ledgerB: false} {
		status, header, body = doLedgerRequest(t, client, http.MethodGet, base+"/v1/sync/pull?since=0", phone2.Token, nil, ledger)
		if status != http.StatusOK || header.Get("X-Ledger-Uuid") != ledger {
			t.Fatalf("pull: %d echo=%q body=%s", status, header.Get("X-Ledger-Uuid"), body)
		}
		if got := hasRecord(t, body, "bill-a"); got != want {
			t.Fatalf("ledger %s has bill-a=%v want %v", ledger, got, want)
		}
	}
	// 带头的请求不能改动账号的“当前账本”。
	status, header, body = doRequest(t, client, http.MethodGet, base+"/v1/sync/pull?since=0", phone1.Token, nil)
	if status != http.StatusOK || hasRecord(t, body, "bill-a") {
		t.Fatalf("active ledger changed: %d %s", status, body)
	}
	if _, ok := header["X-Ledger-Uuid"]; ok {
		t.Fatal("旧请求的响应不应多出回显头")
	}
}

// 旧 App 不带头：仍按账号当前账本处理。
func TestWithoutLedgerHeaderFollowsActiveLedger(t *testing.T) {
	_, srv, _ := newTestHTTPServer(t)
	client, base := srv.Client(), srv.URL
	alice := registerViaHTTP(t, client, base, "alice", "Alice", "pw-alice", "A")
	created := createLedgerViaHTTP(t, client, base, alice.Token, "B")
	if status, _, body := doRequest(t, client, http.MethodPost, base+"/v1/sync/push", alice.Token, billPush(t, "bill-b")); status != http.StatusOK {
		t.Fatalf("push: %d %s", status, body)
	}
	_, _, body := doLedgerRequest(t, client, http.MethodGet, base+"/v1/sync/pull", alice.Token, nil, created.Ledger.UUID)
	if !hasRecord(t, body, "bill-b") {
		t.Fatal("不带头的推送应进入当前账本 B")
	}
}

func TestLedgerHeaderIsolatesBlobsAndShare(t *testing.T) {
	_, srv, _ := newTestHTTPServer(t)
	client, base := srv.Client(), srv.URL
	alice := registerViaHTTP(t, client, base, "alice", "Alice", "pw-alice", "A")
	ledgerA := alice.Ledger.UUID
	ledgerB := createLedgerViaHTTP(t, client, base, alice.Token, "B").Ledger.UUID

	content := []byte("image")
	sum := sha256.Sum256(content)
	blobURL := base + "/v1/blobs/" + hex.EncodeToString(sum[:])
	for _, suffix := range []string{"", "/thumb"} {
		if status, h, body := doLedgerRequest(t, client, http.MethodPut, blobURL+suffix, alice.Token, content, ledgerA); status != http.StatusOK || h.Get("X-Ledger-Uuid") != ledgerA {
			t.Fatalf("put%s: %d %s", suffix, status, body)
		}
		for _, method := range []string{http.MethodGet, http.MethodHead} {
			if status, _, _ := doLedgerRequest(t, client, method, blobURL+suffix, alice.Token, nil, ledgerA); status != http.StatusOK {
				t.Fatalf("%s%s in A: %d", method, suffix, status)
			}
			if status, _, _ := doLedgerRequest(t, client, method, blobURL+suffix, alice.Token, nil, ledgerB); status != http.StatusNotFound {
				t.Fatalf("%s%s in B: %d", method, suffix, status)
			}
		}
	}

	// 共享的也必须是请求头指定的账本。
	status, _, body := doLedgerRequest(t, client, http.MethodPost, base+"/v1/ledgers/share", alice.Token, []byte(`{}`), ledgerA)
	var share ShareLedgerResponse
	if err := json.Unmarshal(body, &share); err != nil || status != http.StatusOK || share.LedgerUUID != ledgerA {
		t.Fatalf("share: %d %s err=%v", status, body, err)
	}
	bob := registerViaHTTP(t, client, base, "bob", "Bob", "pw-bob", "Bob")
	status, body = postJSON(t, client, base+"/v1/ledgers/join", bob.Token, JoinLedgerRequest{Code: share.Code})
	var joined LedgerSessionResponse
	if err := json.Unmarshal(body, &joined); err != nil || status != http.StatusOK || joined.Ledger.UUID != ledgerA {
		t.Fatalf("邀请码指向了别的账本: %d %s", status, body)
	}
}

// 所有按账本隔离的接口都要拒绝：非成员、不存在、空值、多个值、已删除。
func TestLedgerHeaderRejectedOnEveryScopedRoute(t *testing.T) {
	st, srv, _ := newTestHTTPServer(t)
	client, base := srv.Client(), srv.URL
	alice := registerViaHTTP(t, client, base, "alice", "Alice", "pw-alice", "A")
	bob := registerViaHTTP(t, client, base, "bob", "Bob", "pw-bob", "Bob")
	removed := createLedgerViaHTTP(t, client, base, alice.Token, "删掉的").Ledger.UUID
	if status, body := postJSON(t, client, base+"/v1/ledgers/switch", alice.Token, SwitchLedgerRequest{LedgerUUID: alice.Ledger.UUID}); status != http.StatusOK {
		t.Fatalf("switch: %d %s", status, body)
	}
	if status, body := postJSON(t, client, base+"/v1/ledgers/delete", alice.Token, SwitchLedgerRequest{LedgerUUID: removed}); status != http.StatusOK {
		t.Fatalf("delete: %d %s", status, body)
	}
	// 只剩删除标记、成员关系还在的账本也不能用。
	marked := createLedgerViaHTTP(t, client, base, alice.Token, "只有标记").Ledger.UUID
	if _, err := st.db.Exec(`UPDATE ledgers SET deleted_at = ? WHERE uuid = ?`, nowISO(), marked); err != nil {
		t.Fatal(err)
	}

	sum := sha256.Sum256([]byte("x"))
	blob := "/v1/blobs/" + hex.EncodeToString(sum[:])
	routes := [][2]string{
		{"POST", "/v1/sync/push"}, {"GET", "/v1/sync/pull"}, {"POST", "/v1/ledgers/share"},
		{"POST", "/v1/ai/complete"}, {"POST", "/v1/ai/ocr"}, {"POST", "/v1/ai/recognize"},
		{"POST", "/v1/ai/recognize_text"}, {"POST", "/v1/ai/chat"}, {"POST", "/v1/ai/rule-propose"},
		{"POST", "/v1/ai/agent"}, {"POST", "/v1/ai/reflect"},
		{"PUT", blob}, {"PUT", blob + "/thumb"}, {"HEAD", blob}, {"HEAD", blob + "/thumb"},
		{"GET", blob}, {"GET", blob + "/thumb"},
	}
	cases := map[string][]string{
		"非成员":  {bob.Ledger.UUID},
		"不存在":  {"no-such-ledger"},
		"空值":   {""},
		"两个值":  {alice.Ledger.UUID, bob.Ledger.UUID},
		"已删除":  {removed},
		"仅有标记": {marked},
	}
	for name, values := range cases {
		for _, route := range routes {
			status, header, body := doLedgerRequest(t, client, route[0], base+route[1], alice.Token, []byte("x"), values...)
			var got ErrorResponse
			if route[0] != http.MethodHead {
				_ = json.Unmarshal(body, &got)
			} else {
				got.Error = "ledger_not_found"
			}
			if status != http.StatusNotFound || got.Error != "ledger_not_found" || header.Get("X-Ledger-Uuid") != "" {
				t.Errorf("%s %s %s: status=%d body=%s", name, route[0], route[1], status, body)
			}
		}
	}
}

// 账号级接口不看这个头：App 停在一本已失效的账本上时，仍要能列出和切换账本。
func TestAccountRoutesIgnoreLedgerHeader(t *testing.T) {
	_, srv, _ := newTestHTTPServer(t)
	client, base := srv.Client(), srv.URL
	alice := registerViaHTTP(t, client, base, "alice", "Alice", "pw-alice", "A")
	if status, _, body := doLedgerRequest(t, client, http.MethodGet, base+"/v1/ledgers", alice.Token, nil, "gone"); status != http.StatusOK {
		t.Fatalf("list: %d %s", status, body)
	}
	payload := []byte(`{"ledger_uuid":"` + alice.Ledger.UUID + `"}`)
	if status, _, body := doLedgerRequest(t, client, http.MethodPost, base+"/v1/ledgers/switch", alice.Token, payload, "gone"); status != http.StatusOK {
		t.Fatalf("switch: %d %s", status, body)
	}
}

func TestAuthForLedgerUsesThatLedgersMember(t *testing.T) {
	st, srv, _ := newTestHTTPServer(t)
	client, base := srv.Client(), srv.URL
	alice := registerViaHTTP(t, client, base, "alice", "Alice", "pw-alice", "A")
	created := createLedgerViaHTTP(t, client, base, alice.Token, "B")
	if created.User.MemberUUID == alice.User.MemberUUID {
		t.Fatal("前提不成立：两本账的成员编号应不同")
	}
	active, err := st.LookupToken(alice.Token)
	if err != nil {
		t.Fatal(err)
	}
	got, err := st.AuthForLedger(active, alice.Ledger.UUID)
	if err != nil {
		t.Fatal(err)
	}
	if got.User.MemberUUID != alice.User.MemberUUID || got.Ledger.UUID != alice.Ledger.UUID || got.User.LedgerID != got.Ledger.ID || got.DeviceID != active.DeviceID {
		t.Fatalf("got=%+v", got)
	}
	if _, err := st.AuthForLedger(active, "nope"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("err=%v want ErrNotFound", err)
	}
}
