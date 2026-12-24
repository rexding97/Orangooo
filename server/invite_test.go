package main

import (
	"encoding/json"
	"net/http"
	"testing"
)

func TestRegisterNeedsInvite(t *testing.T) {
	plan := testPlan()
	plan.RequireInvite = true
	st, srv := newPlanServer(t, plan, &fakeChat{})
	register := func(name, code string) (int, string) {
		status, raw := postJSON(t, srv.Client(), srv.URL+"/v1/auth/register", "", RegisterRequest{
			Username: name, Password: "pw-123456", DeviceID: "d-" + name, DeviceName: "d", InviteCode: code,
		})
		var e ErrorResponse
		_ = json.Unmarshal(raw, &e)
		return status, e.Error
	}

	status, _, raw := doRequest(t, srv.Client(), http.MethodGet, srv.URL+"/v1/server/info", "", nil)
	var info ServerInfoResponse
	if err := json.Unmarshal(raw, &info); err != nil || status != http.StatusOK || !info.InviteRequired {
		t.Fatalf("应当告诉 App 要邀请码: %d %s", status, raw)
	}
	if status, code := register("a", ""); status != http.StatusForbidden || code != "invite_required" {
		t.Fatalf("没填邀请码: %d %s", status, code)
	}
	if status, code := register("a", "NOSUCHCODE"); status != http.StatusForbidden || code != "invalid_invite" {
		t.Fatalf("乱填的邀请码: %d %s", status, code)
	}

	// 能用两次、带等级的邀请码；抄的时候小写、带空格和横线都认。
	inv, err := st.AddRegisterInvite(2, 0, "supporter", "给朋友")
	if err != nil {
		t.Fatal(err)
	}
	sloppy := " " + inv.Code[:5] + "-" + inv.Code[5:] + " "
	if status, code := register("a", sloppy); status != http.StatusOK {
		t.Fatalf("有效的邀请码应能注册: %d %s", status, code)
	}
	if got := st.UserTier(mustUserID(t, st, "a")); got != "supporter" {
		t.Fatalf("邀请码带的等级没生效: %q", got)
	}
	// 用户名被占不消耗次数。
	if status, code := register("a", inv.Code); status != http.StatusConflict || code != "username_taken" {
		t.Fatalf("重名: %d %s", status, code)
	}
	if status, _ := register("b", inv.Code); status != http.StatusOK {
		t.Fatalf("第二次应能用: %d", status)
	}
	if status, code := register("c", inv.Code); status != http.StatusForbidden || code != "invalid_invite" {
		t.Fatalf("用完了应拒绝: %d %s", status, code)
	}
	list, err := st.ListRegisterInvites()
	if err != nil || len(list) != 1 || list[0].Used != 2 || list[0].Note != "给朋友" {
		t.Fatalf("邀请码列表: %+v %v", list, err)
	}

	// 作废的和过期的都不能用。
	gone, _ := st.AddRegisterInvite(1, 0, "", "")
	if err := st.RevokeRegisterInvite(gone.Code); err != nil {
		t.Fatal(err)
	}
	if status, code := register("d", gone.Code); status != http.StatusForbidden || code != "invalid_invite" {
		t.Fatalf("作废的邀请码: %d %s", status, code)
	}
	old, _ := st.AddRegisterInvite(1, 1, "", "")
	if _, err := st.db.Exec(`UPDATE register_invites SET expires_at = '2000-01-01T00:00:00.000Z' WHERE code = ?`, old.Code); err != nil {
		t.Fatal(err)
	}
	if status, code := register("d", old.Code); status != http.StatusForbidden || code != "invalid_invite" {
		t.Fatalf("过期的邀请码: %d %s", status, code)
	}
	if _, err := st.AddRegisterInvite(0, 0, "", ""); err == nil {
		t.Fatal("次数至少是 1")
	}
}

func TestRegisterWithoutInviteRequirement(t *testing.T) {
	// 没要求邀请码的服务：不填照常注册，填了也不看。
	_, srv := newPlanServer(t, testPlan(), &fakeChat{})
	status, raw := postJSON(t, srv.Client(), srv.URL+"/v1/auth/register", "", RegisterRequest{
		Username: "a", Password: "pw-123456", DeviceID: "d", DeviceName: "d", InviteCode: "whatever",
	})
	if status != http.StatusOK {
		t.Fatalf("不要求邀请码时应能注册: %d %s", status, raw)
	}
}

func mustUserID(t *testing.T, st *Store, username string) int64 {
	t.Helper()
	var id int64
	if err := st.db.QueryRow(`SELECT id FROM users WHERE username = ?`, username).Scan(&id); err != nil {
		t.Fatal(err)
	}
	return id
}
