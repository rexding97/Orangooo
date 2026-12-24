package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"testing"
)

func registerViaHTTP(t *testing.T, client *http.Client, baseURL, username, display, password, ledgerName string) LoginResponse {
	t.Helper()
	status, body := postJSON(t, client, baseURL+"/v1/auth/register", "", RegisterRequest{
		Username: username, Display: display, Password: password, LedgerName: ledgerName,
		DeviceID: "dev-" + username, DeviceName: "手机",
	})
	if status != http.StatusOK {
		t.Fatalf("register %s: status=%d body=%s", username, status, body)
	}
	var out LoginResponse
	if err := json.Unmarshal(body, &out); err != nil {
		t.Fatalf("decode register: %v body=%s", err, body)
	}
	return out
}

func TestRegisterLedgerShareJoinSwitch(t *testing.T) {
	_, srv, _ := newTestHTTPServer(t)
	client := srv.Client()
	base := srv.URL

	alice := registerViaHTTP(t, client, base, "alice", "Alice", "pw-alice", "我们的账本")
	if alice.Token == "" || alice.User.MemberUUID == "" || alice.Ledger.UUID == "" {
		t.Fatalf("alice register incomplete: %+v", alice)
	}
	// 重名用户名拒绝
	status, body := postJSON(t, client, base+"/v1/auth/register", "", RegisterRequest{
		Username: "alice", Display: "A2", Password: "pw", LedgerName: "x", DeviceID: "d2",
	})
	if status != http.StatusConflict || !strings.Contains(string(body), "username_taken") {
		t.Fatalf("duplicate register status=%d body=%s", status, body)
	}
	// 重名账本自动改名，不会偷偷加入别人的账本
	bob := registerViaHTTP(t, client, base, "bob", "Bob", "pw-bob", "我们的账本")
	if bob.Ledger.UUID == alice.Ledger.UUID || bob.Ledger.Name == "我们的账本" {
		t.Fatalf("bob should get own ledger, got %+v", bob.Ledger)
	}
	if !strings.Contains(bob.Ledger.Name, "(2)") {
		t.Fatalf("duplicate ledger name suffix missing: %q", bob.Ledger.Name)
	}

	// Alice 新建账本并切换为当前
	status, body = postJSON(t, client, base+"/v1/ledgers", alice.Token, CreateLedgerRequest{Name: "旅行账本"})
	if status != http.StatusOK {
		t.Fatalf("create ledger: %d %s", status, body)
	}
	var created LedgerSessionResponse
	_ = json.Unmarshal(body, &created)
	if created.Ledger.Name != "旅行账本" || created.Ledger.UUID == alice.Ledger.UUID {
		t.Fatalf("created=%+v", created)
	}
	// 共享当前账本
	status, body = postJSON(t, client, base+"/v1/ledgers/share", alice.Token, map[string]any{})
	if status != http.StatusOK {
		t.Fatalf("share: %d %s", status, body)
	}
	var share ShareLedgerResponse
	_ = json.Unmarshal(body, &share)
	if len(share.Code) != 8 || share.LedgerUUID != created.Ledger.UUID {
		t.Fatalf("share=%+v", share)
	}
	// 再次分享返回同一个码
	status, body = postJSON(t, client, base+"/v1/ledgers/share", alice.Token, map[string]any{})
	if status != http.StatusOK {
		t.Fatalf("share2: %d", status)
	}
	var share2 ShareLedgerResponse
	_ = json.Unmarshal(body, &share2)
	if share2.Code != share.Code {
		t.Fatalf("share code changed: %s -> %s", share.Code, share2.Code)
	}

	// Bob 用邀请码加入共享账本
	status, body = postJSON(t, client, base+"/v1/ledgers/join", bob.Token, JoinLedgerRequest{Code: strings.ToLower(share.Code)})
	if status != http.StatusOK {
		t.Fatalf("join: %d %s", status, body)
	}
	var joined LedgerSessionResponse
	_ = json.Unmarshal(body, &joined)
	if joined.Ledger.UUID != created.Ledger.UUID {
		t.Fatalf("joined wrong ledger: %+v", joined)
	}
	if joined.User.MemberUUID == alice.User.MemberUUID || joined.User.MemberUUID == bob.User.MemberUUID {
		t.Fatalf("bob should get a fresh member uuid in shared ledger: %+v", joined.User)
	}

	// Bob 的账本列表包含自己的账本 + 加入的共享账本，当前是共享账本
	status, _, body = doRequest(t, client, http.MethodGet, base+"/v1/ledgers", bob.Token, nil)
	if status != http.StatusOK {
		t.Fatalf("list ledgers: %d %s", status, body)
	}
	var list LedgerListResponse
	_ = json.Unmarshal(body, &list)
	if len(list.Ledgers) != 2 {
		t.Fatalf("bob ledgers=%+v", list.Ledgers)
	}
	var activeUUID, ownerUUID string
	for _, l := range list.Ledgers {
		if l.Active {
			activeUUID = l.UUID
		} else {
			ownerUUID = l.UUID
		}
	}
	if activeUUID != created.Ledger.UUID || ownerUUID != bob.Ledger.UUID {
		t.Fatalf("active=%s own=%s", activeUUID, ownerUUID)
	}
	for _, l := range list.Ledgers {
		if l.UUID == created.Ledger.UUID && l.MemberCount != 2 {
			t.Fatalf("shared ledger member_count=%d want 2", l.MemberCount)
		}
	}

	// Alice 往共享账本推一条成员/账单，Bob 在共享账本能拉到；切回自己账本后拉不到。
	billData := []byte(`{"ledger_uuid":"` + created.Ledger.UUID + `","type":"expense","amount":1234}`)
	record := Record{Table: "bills", UUID: "bill-shared-1", Rev: 1, UpdatedAt: "2026-12-19T10:00:00Z", DeviceID: "dev-alice", Data: billData}
	status, pushResp, pushBody := pushViaHTTP(t, client, base, alice.Token, PushRequest{DeviceID: "dev-alice", Records: []Record{record}})
	if status != http.StatusOK || len(pushResp.Accepted) != 1 {
		t.Fatalf("alice push: %d %s", status, pushBody)
	}
	pulled := pullViaHTTP(t, client, base, bob.Token, 0, 100)
	found := false
	for _, r := range pulled.Records {
		if r.Table == "bills" && r.UUID == "bill-shared-1" {
			found = true
		}
	}
	if !found {
		t.Fatalf("bob pull shared ledger missing bill: %+v", pulled.Records)
	}

	// Bob 切回自己的账本
	status, body = postJSON(t, client, base+"/v1/ledgers/switch", bob.Token, SwitchLedgerRequest{LedgerUUID: bob.Ledger.UUID})
	if status != http.StatusOK {
		t.Fatalf("switch: %d %s", status, body)
	}
	var switched LedgerSessionResponse
	_ = json.Unmarshal(body, &switched)
	if switched.Ledger.UUID != bob.Ledger.UUID || switched.User.MemberUUID != bob.User.MemberUUID {
		t.Fatalf("switched=%+v", switched)
	}
	pulledOwn := pullViaHTTP(t, client, base, bob.Token, 0, 100)
	for _, r := range pulledOwn.Records {
		if r.UUID == "bill-shared-1" {
			t.Fatalf("own ledger should not contain shared bill: %+v", r)
		}
	}

	// 无效邀请码
	status, body = postJSON(t, client, base+"/v1/ledgers/join", bob.Token, JoinLedgerRequest{Code: "BADCODE1"})
	if status != http.StatusNotFound || !strings.Contains(string(body), "invalid_invite") {
		t.Fatalf("invalid invite: %d %s", status, body)
	}
}

func TestDeleteAndLeaveLedger(t *testing.T) {
	st, srv, _ := newTestHTTPServer(t)
	client, base := srv.Client(), srv.URL
	post := func(path, token string, body any) (int, string) {
		t.Helper()
		status, raw := postJSON(t, client, base+path, token, body)
		return status, string(raw)
	}
	ledgers := func(token string) map[string]LedgerSummary {
		t.Helper()
		_, _, raw := doRequest(t, client, http.MethodGet, base+"/v1/ledgers", token, nil)
		var list LedgerListResponse
		if err := json.Unmarshal(raw, &list); err != nil {
			t.Fatal(err)
		}
		out := map[string]LedgerSummary{}
		for _, l := range list.Ledgers {
			out[l.UUID] = l
		}
		return out
	}
	expect := func(name string, status int, body string, wantStatus int, wantBody string) {
		t.Helper()
		if status != wantStatus || !strings.Contains(body, wantBody) {
			t.Fatalf("%s: got %d %s, want %d %s", name, status, body, wantStatus, wantBody)
		}
	}
	alice := registerViaHTTP(t, client, base, "alice", "Alice", "pw-alice", "家")
	bob := registerViaHTTP(t, client, base, "bob", "Bob", "pw-bob", "Bob 的")
	_, raw := post("/v1/ledgers", alice.Token, CreateLedgerRequest{Name: "旅行"})
	var trip LedgerSessionResponse
	if err := json.Unmarshal([]byte(raw), &trip); err != nil {
		t.Fatal(err)
	}
	tripReq := SwitchLedgerRequest{LedgerUUID: trip.Ledger.UUID}
	homeReq := SwitchLedgerRequest{LedgerUUID: alice.Ledger.UUID}
	bill := Record{Table: "bills", UUID: "b1", Rev: 1, UpdatedAt: "2026-12-19T10:00:00Z", DeviceID: "d", Data: []byte(`{"amount":1}`)}
	pushViaHTTP(t, client, base, alice.Token, PushRequest{DeviceID: "d", Records: []Record{bill}})

	status, body := post("/v1/ledgers/delete", alice.Token, tripReq)
	expect("正在用的不能删", status, body, http.StatusConflict, "ledger_active")
	_, raw = post("/v1/ledgers/share", alice.Token, map[string]any{})
	var share ShareLedgerResponse
	_ = json.Unmarshal([]byte(raw), &share)
	post("/v1/ledgers/switch", alice.Token, homeReq)
	status, body = post("/v1/ledgers/delete", bob.Token, tripReq)
	expect("外人不能删", status, body, http.StatusNotFound, "ledger_not_found")
	status, body = post("/v1/ledgers/leave", alice.Token, tripReq)
	expect("只剩自己不能退出", status, body, http.StatusConflict, "last_member")

	// Bob 加入后 Alice 不能删，但可以退出；Bob 接手成为创建者，账还在。
	_, raw = post("/v1/ledgers/join", bob.Token, JoinLedgerRequest{Code: share.Code})
	var bobTrip LedgerSessionResponse
	_ = json.Unmarshal([]byte(raw), &bobTrip)
	status, body = post("/v1/ledgers/delete", alice.Token, tripReq)
	expect("有其他成员不能删", status, body, http.StatusConflict, "ledger_has_members")
	status, body = post("/v1/ledgers/leave", alice.Token, tripReq)
	expect("创建者可以退出", status, body, http.StatusOK, "true")
	if _, ok := ledgers(alice.Token)[trip.Ledger.UUID]; ok {
		t.Fatal("退出后不应再列出")
	}
	if l := ledgers(bob.Token)[trip.Ledger.UUID]; l.Role != "owner" || l.MemberCount != 1 || l.BillCount != 1 {
		t.Fatalf("bob 接手后 = %+v", l)
	}
	status, body = post("/v1/ledgers/switch", alice.Token, tripReq)
	expect("退出后不能切回", status, body, http.StatusNotFound, "ledger_not_found")

	// 再加入沿用原来的成员身份。
	_, raw = post("/v1/ledgers/join", alice.Token, JoinLedgerRequest{Code: share.Code})
	var again LedgerSessionResponse
	_ = json.Unmarshal([]byte(raw), &again)
	if again.User.MemberUUID != trip.User.MemberUUID {
		t.Fatalf("重新加入应沿用成员身份：%s != %s", again.User.MemberUUID, trip.User.MemberUUID)
	}
	post("/v1/ledgers/switch", alice.Token, homeReq)
	post("/v1/ledgers/leave", alice.Token, tripReq)

	// Bob 删除：列表里没了、邀请码失效、名字可以再用，数据还在库里。
	post("/v1/ledgers/switch", bob.Token, SwitchLedgerRequest{LedgerUUID: bob.Ledger.UUID})
	status, body = post("/v1/ledgers/delete", bob.Token, tripReq)
	expect("删除", status, body, http.StatusOK, "true")
	if len(ledgers(bob.Token)) != 1 {
		t.Fatal("删除后不应再列出")
	}
	status, body = post("/v1/ledgers/join", alice.Token, JoinLedgerRequest{Code: share.Code})
	expect("邀请码失效", status, body, http.StatusNotFound, "invalid_invite")
	_, body = post("/v1/ledgers", bob.Token, CreateLedgerRequest{Name: "旅行"})
	if !strings.Contains(body, `"name":"旅行"`) {
		t.Fatalf("应能再建同名账本：%s", body)
	}
	var n int
	if err := st.db.QueryRow(`SELECT COUNT(*) FROM records r JOIN ledgers l ON l.id = r.ledger_id
		WHERE l.uuid = ? AND l.deleted_at IS NOT NULL AND r.uuid = 'b1'`, trip.Ledger.UUID).Scan(&n); err != nil || n != 1 {
		t.Fatalf("删除后数据应留底：n=%d err=%v", n, err)
	}
}

func TestLedgerListFollowsRename(t *testing.T) {
	_, srv, _ := newTestHTTPServer(t)
	client, base := srv.Client(), srv.URL
	alice := registerViaHTTP(t, client, base, "alice", "Alice", "pw-alice", "旧名字")

	rename := func(rev int64, data string) {
		t.Helper()
		status, resp, body := pushViaHTTP(t, client, base, alice.Token, PushRequest{DeviceID: "dev-alice", Records: []Record{{
			Table: "ledgers", UUID: alice.Ledger.UUID, Rev: rev, UpdatedAt: fmt.Sprintf("2099-01-%02dT00:00:00Z", rev), DeviceID: "dev-alice", Data: []byte(data),
		}}})
		if status != http.StatusOK || len(resp.Accepted) != 1 {
			t.Fatalf("push rename: %d %s", status, body)
		}
	}
	names := func() (string, string) {
		t.Helper()
		_, _, body := doRequest(t, client, http.MethodGet, base+"/v1/ledgers", alice.Token, nil)
		var list LedgerListResponse
		_ = json.Unmarshal(body, &list)
		_, body = postJSON(t, client, base+"/v1/ledgers/switch", alice.Token, SwitchLedgerRequest{LedgerUUID: alice.Ledger.UUID})
		var session LedgerSessionResponse
		_ = json.Unmarshal(body, &session)
		return list.Ledgers[0].Name, session.Ledger.Name
	}

	rename(10, `{"name":"新名字","currency":"CNY"}`)
	if listed, session := names(); listed != "新名字" || session != "新名字" {
		t.Fatalf("list=%q session=%q", listed, session)
	}
	// 名字为空时退回创建时的名字。
	rename(11, `{"name":" ","currency":"CNY"}`)
	if listed, _ := names(); listed != "旧名字" {
		t.Fatalf("list=%q", listed)
	}
}
