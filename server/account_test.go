package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"testing"
)

type accountClient struct {
	t   *testing.T
	srv *httptest.Server
}

// post 返回状态码和错误码。
func (c accountClient) post(path, token string, body any) (int, string) {
	c.t.Helper()
	status, raw := postJSON(c.t, c.srv.Client(), c.srv.URL+path, token, body)
	var e ErrorResponse
	_ = json.Unmarshal(raw, &e)
	return status, e.Error
}

func (c accountClient) want(status int, code, path, token string, body any) {
	c.t.Helper()
	if s, e := c.post(path, token, body); s != status || e != code {
		c.t.Fatalf("%s: 得到 %d %q，应为 %d %q", path, s, e, status, code)
	}
}

func (c accountClient) login(user, password, device string) string {
	c.t.Helper()
	return loginViaHTTP(c.t, c.srv.Client(), c.srv.URL, user, password, device, "型号-"+device).Token
}

func (c accountClient) devices(token string) (int, []AccountDevice) {
	c.t.Helper()
	status, _, raw := doRequest(c.t, c.srv.Client(), http.MethodGet, c.srv.URL+"/v1/account/devices", token, nil)
	var res AccountDevicesResponse
	_ = json.Unmarshal(raw, &res)
	return status, res.Devices
}

func TestChangePasswordAndDevices(t *testing.T) {
	st, srv, _ := newTestHTTPServer(t)
	c := accountClient{t, srv}
	mustAddUser(t, st, "alice", "A", "home", "old-pass")
	mustAddUser(t, st, "bob", "B", "bobs", "bob-pass")
	phone, tablet, bob := c.login("alice", "old-pass", "phone"), c.login("alice", "old-pass", "tablet"), c.login("bob", "bob-pass", "b")

	_, list := c.devices(phone)
	if len(list) != 2 {
		t.Fatalf("应有两台设备: %+v", list)
	}
	byName := map[string]AccountDevice{}
	for _, d := range list {
		byName[d.Name] = d
	}
	if !byName["型号-phone"].Current || byName["型号-tablet"].Current {
		t.Fatalf("当前设备标错了: %+v", list)
	}

	// 别人的设备动不了，也看不出它在不在。
	_, bobs := c.devices(bob)
	c.want(404, "device_not_found", "/v1/account/devices/revoke", phone, RevokeDeviceRequest{ID: bobs[0].ID})
	if s, _ := c.devices(bob); s != 200 {
		t.Fatal("bob 被别人退出了")
	}
	c.want(200, "", "/v1/account/devices/revoke", phone, RevokeDeviceRequest{ID: byName["型号-tablet"].ID})
	if s, _ := c.devices(tablet); s != 401 {
		t.Fatalf("被移除的设备应当要重新登录: %d", s)
	}

	// 改密码：旧密码要对，密码不对不能用 401；改完别的设备都要重新登录，自己不用。
	tablet = c.login("alice", "old-pass", "tablet")
	c.want(403, "wrong_password", "/v1/account/password", phone, ChangePasswordRequest{"nope", "new-pass"})
	c.want(400, "bad_request", "/v1/account/password", phone, ChangePasswordRequest{"old-pass", ""})
	c.want(200, "", "/v1/account/password", phone, ChangePasswordRequest{"old-pass", "new-pass"})
	if s, _ := c.devices(phone); s != 200 {
		t.Fatal("改密码的这台不该被退出")
	}
	if s, _ := c.devices(tablet); s != 401 {
		t.Fatal("改密码后其他设备应当要重新登录")
	}
	if s, _ := c.post("/v1/auth/login", "", LoginRequest{Username: "alice", Password: "old-pass", DeviceID: "x"}); s != 401 {
		t.Fatal("旧密码不该还能用")
	}
	c.login("alice", "new-pass", "tablet")

	c.want(200, "", "/v1/auth/logout", phone, struct{}{})
	if s, _ := c.devices(phone); s != 401 {
		t.Fatal("退出后登录信息应当失效")
	}
	c.want(401, "unauthorized", "/v1/account/delete", "", DeleteAccountRequest{"new-pass"})
}

func TestHostedPasswordLengthAndGuessing(t *testing.T) {
	st, srv := newPlanServer(t, testPlan(), &fakeChat{})
	c := accountClient{t, srv}
	c.want(400, "password_too_short", "/v1/auth/register", "", RegisterRequest{Username: "a", Password: "1234567", DeviceID: "d"})
	mustAddUser(t, st, "alice", "A", "home", "old-pass")
	token := c.login("alice", "old-pass", "phone")
	c.want(400, "password_too_short", "/v1/account/password", token, ChangePasswordRequest{"old-pass", "七个字的密码啊"})
	for range 10 {
		c.want(403, "wrong_password", "/v1/account/delete", token, DeleteAccountRequest{"guess"})
	}
	// 猜太多次之后，对的密码也先不让过。
	c.want(429, "too_many_attempts", "/v1/account/delete", token, DeleteAccountRequest{"old-pass"})
}

func TestDeleteAccount(t *testing.T) {
	st, srv, _ := newTestHTTPServer(t)
	c := accountClient{t, srv}
	alice, solo := mustAddUser(t, st, "alice", "A", "solo", "alice-pass")
	bob, bobHome := mustAddUser(t, st, "bob", "B", "bobs", "bob-pass")

	// 共用账本是 alice 建的，bob 后加入；另有一本她以前删掉的。
	family, err := st.CreateLedger(alice, "一家人")
	if err != nil {
		t.Fatal(err)
	}
	alice = family.User
	code, err := st.ShareLedger(alice)
	if err != nil {
		t.Fatal(err)
	}
	joined, err := st.JoinLedger(bob, code)
	if err != nil {
		t.Fatal(err)
	}
	trashed, err := st.CreateLedger(alice, "旧账")
	if err != nil {
		t.Fatal(err)
	}
	back, err := st.SwitchLedger(trashed.User, family.Ledger.UUID)
	if err != nil {
		t.Fatal(err)
	}
	alice = back.User

	put := func(ledger int64, text string) string {
		t.Helper()
		sum := sha256.Sum256([]byte(text))
		sha := hex.EncodeToString(sum[:])
		for _, thumb := range []bool{false, true} {
			if err := st.PutBlobForLedger(ledger, sha, []byte(text), thumb); err != nil {
				t.Fatal(err)
			}
		}
		return sha
	}
	onlyMine := put(solo.ID, "只有我用")
	inTrash := put(trashed.Ledger.ID, "旧账里的")
	sameAsBob := put(solo.ID, "两个人都有")
	put(bobHome.ID, "两个人都有")
	inFamily := put(family.Ledger.ID, "一家人的")
	// 老数据：图标没登记归属，只有 bob 的记录里提到。
	legacy := put(solo.ID, "老图标")
	if _, err := st.Push(bobHome.ID, []Record{mustRecord("categories", newUUID(), 1, nowISO(), "d", nil,
		map[string]any{"name": "买菜", "icon_ref": "media/icons/" + legacy + ".png"})}); err != nil {
		t.Fatal(err)
	}
	if err := st.DeleteLedger(alice, trashed.Ledger.UUID); err != nil {
		t.Fatal(err)
	}
	if err := st.AddAIUsage("2026-12-25", aiScope("x", Tier{}, alice.ID), 5); err != nil {
		t.Fatal(err)
	}
	count := func(q string, args ...any) (n int) {
		t.Helper()
		if err := st.db.QueryRow(q, args...).Scan(&n); err != nil {
			t.Fatal(err)
		}
		return n
	}
	familyRecords := count(`SELECT COUNT(*) FROM records WHERE ledger_id = ?`, family.Ledger.ID)

	phone, tablet, bobPhone := c.login("alice", "alice-pass", "p"), c.login("alice", "alice-pass", "t"), c.login("bob", "bob-pass", "b")
	c.want(403, "wrong_password", "/v1/account/delete", phone, DeleteAccountRequest{"x"})
	if count(`SELECT COUNT(*) FROM users`) != 2 {
		t.Fatal("密码不对不能删")
	}
	c.want(200, "", "/v1/account/delete", phone, DeleteAccountRequest{"alice-pass"})

	for _, token := range []string{phone, tablet} {
		if s, _ := c.devices(token); s != 401 {
			t.Fatalf("注销后所有设备都要失效: %d", s)
		}
	}
	for _, id := range []int64{solo.ID, trashed.Ledger.ID} {
		for _, q := range []string{
			`SELECT COUNT(*) FROM ledgers WHERE id = ?`, `SELECT COUNT(*) FROM records WHERE ledger_id = ?`,
			`SELECT COUNT(*) FROM ledger_blobs WHERE ledger_id = ?`, `SELECT COUNT(*) FROM ledger_past_members WHERE ledger_id = ?`,
		} {
			if n := count(q, id); n != 0 {
				t.Fatalf("账本 %d 没删干净 %s = %d", id, q, n)
			}
		}
	}
	if count(`SELECT COUNT(*) FROM users`) != 1 || count(`SELECT COUNT(*) FROM ai_usage`) != 0 ||
		count(`SELECT COUNT(*) FROM ledger_invites`) != 0 {
		t.Fatal("账号的东西没删干净")
	}
	exists := func(sha string, thumb bool) bool {
		_, err := os.Stat(st.blobPath(sha, thumb))
		return err == nil
	}
	for name, tc := range map[string]struct {
		sha  string
		kept bool
	}{
		"只有我用": {onlyMine, false}, "以前删掉的账本": {inTrash, false}, "别人也有": {sameAsBob, true},
		"共用账本": {inFamily, true}, "别人的老图标": {legacy, true},
	} {
		if exists(tc.sha, false) != tc.kept || exists(tc.sha, true) != tc.kept {
			t.Fatalf("图片「%s」应留下=%v", name, tc.kept)
		}
	}

	// bob 那边一点没少，账本交给他。
	if n := count(`SELECT COUNT(*) FROM records WHERE ledger_id = ?`, family.Ledger.ID); n != familyRecords {
		t.Fatalf("共用账本的记录变了: %d → %d", familyRecords, n)
	}
	if st.LedgerOwner(family.Ledger.ID, 0) != joined.User.ID {
		t.Fatal("共用账本没有交给 bob")
	}
	if s, _ := c.devices(bobPhone); s != 200 {
		t.Fatal("bob 不该受影响")
	}
	list, err := st.ListLedgers(joined.User.ID)
	if err != nil || len(list) != 2 {
		t.Fatalf("bob 的账本: %+v %v", list, err)
	}

	// 用户名让出来了，新注册的人看不到以前的任何东西。
	fresh := registerViaHTTP(t, srv.Client(), srv.URL, "alice", "新人", "another-pass", "solo")
	if fresh.User.UUID == alice.UUID || fresh.Ledger.Name != "solo" {
		t.Fatalf("新账号不该接上旧的: %+v", fresh)
	}
	bad, err := st.db.Query(`PRAGMA foreign_key_check`)
	if err != nil {
		t.Fatal(err)
	}
	defer bad.Close()
	if bad.Next() {
		t.Fatal("外键坏了")
	}
}

func TestDeleteUserCLI(t *testing.T) {
	dir := t.TempDir()
	st, err := openStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	mustAddUser(t, st, "alice", "A", "home", "pw")
	st.Close()
	if err := run([]string{"--data", dir, "user", "delete", "--username", "alice"}); err == nil {
		t.Fatal("没有再写一遍用户名，不能删")
	}
	if err := run([]string{"--data", dir, "user", "delete", "--username", "alice", "--confirm", "alice"}); err != nil {
		t.Fatal(err)
	}
	st, err = openStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	if users, err := st.ListUsers(); err != nil || len(users) != 0 {
		t.Fatalf("没删掉: %+v %v", users, err)
	}
}
