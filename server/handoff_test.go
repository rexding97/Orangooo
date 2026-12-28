package main

import (
	"encoding/json"
	"errors"
	"net/http"
	"testing"
)

func TestHandoffScopeAndReplay(t *testing.T) {
	st, srv, _ := newTestHTTPServer(t)
	client := srv.Client()
	user, ledger := mustAddUser(t, st, "demo", "Demo", "home", "pw")
	session := loginViaHTTP(t, client, srv.URL, "demo", "pw", "new-device", "phone")
	get := func(since string, want int) handoffScope {
		status, _, body := doLedgerRequest(t, client, http.MethodGet, srv.URL+"/v1/sync/handoff/pull?since="+since, session.Token, nil, ledger.UUID)
		if status != want {
			t.Fatalf("pull status=%d want %d", status, want)
		}
		var scope handoffScope
		if err := json.Unmarshal(body, &scope); err != nil {
			t.Fatal(err)
		}
		return scope
	}
	push := func(scope handoffScope, records []Record, want int) {
		data, err := json.Marshal(map[string]any{"scope": scope, "device_id": "new-device", "records": records})
		if err != nil {
			t.Fatal(err)
		}
		status, _, body := doLedgerRequest(t, client, http.MethodPost, srv.URL+"/v1/sync/handoff/push", session.Token, data, ledger.UUID)
		if status != want {
			t.Fatalf("push status=%d want %d body=%s", status, want, body)
		}
	}
	scope := get("1", 200)
	if scope != (handoffScope{user.UUID, user.MemberUUID, ledger.UUID, st.Epoch(), 1}) {
		t.Fatalf("wrong scope %+v", scope)
	}
	get("2", 409)
	record := mustRecord("bills", "b1", 1, "2026-12-18T12:00:00.000Z", "old-device", nil, map[string]any{"amount": 234})
	for _, change := range []func(*handoffScope){
		func(s *handoffScope) { s.UserUUID = "other" },
		func(s *handoffScope) { s.MemberUUID = "other" },
		func(s *handoffScope) { s.LedgerUUID = "other" },
		func(s *handoffScope) { s.MaxSeq = 0 },
		func(s *handoffScope) { s.MaxSeq = 2 },
	} {
		wrong := scope
		change(&wrong)
		push(wrong, []Record{record}, 409)
	}
	if err := st.NewEpoch(); err != nil {
		t.Fatal(err)
	}
	push(scope, []Record{record}, 409)
	scope = get("1", 200)
	if scope.MaxSeq != 1 {
		t.Fatal("failed preflight wrote data")
	}
	push(scope, []Record{record}, 200)
	push(scope, []Record{record}, 409)
	scope = get("2", 200)
	push(scope, []Record{record}, 200)
	other := record
	other.UUID = "b2"
	conflict := record
	conflict.Data = json.RawMessage(`{"amount":345}`)
	push(scope, []Record{other, conflict}, 409)
	conflict = record
	conflict.Rev = 0
	push(scope, []Record{other, conflict}, 409)
	rows, next, _, err := st.Pull(ledger.ID, 1, 10)
	if err != nil || len(rows) != 1 || next != 2 || rows[0].UUID != "b1" || rows[0].DeviceID != "old-device" {
		t.Fatalf("replay changed data %v %v", rows, err)
	}
	// 模拟中间件完成鉴权到写事务开始前成员关系发生变化。
	auth := Auth{User: user, Ledger: ledger}
	if _, err := st.db.Exec("DELETE FROM ledger_members WHERE user_id=?", user.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := st.push(ledger.ID, []Record{other}, &handoffGuard{auth, scope}); !errors.Is(err, errHandoffChanged) {
		t.Fatal(err)
	}
}
