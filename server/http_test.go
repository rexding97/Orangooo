package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
)

type safeBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *safeBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *safeBuffer) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}

func newTestHTTPServer(t *testing.T) (*Store, *httptest.Server, *safeBuffer) {
	t.Helper()
	st, err := openStore(t.TempDir())
	if err != nil {
		t.Fatalf("openStore: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })
	buf := &safeBuffer{}
	srv := httptest.NewServer(newAPIHandler(st, log.New(buf, "", 0)))
	t.Cleanup(srv.Close)
	return st, srv, buf
}

func doRequest(t *testing.T, client *http.Client, method, url, token string, body []byte) (int, http.Header, []byte) {
	t.Helper()
	var reader io.Reader
	if body != nil {
		reader = bytes.NewReader(body)
	}
	req, err := http.NewRequest(method, url, reader)
	if err != nil {
		t.Fatalf("new request: %v", err)
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := client.Do(req)
	if err != nil {
		t.Fatalf("%s %s: %v", method, url, err)
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatalf("read response: %v", err)
	}
	return resp.StatusCode, resp.Header.Clone(), data
}

func postJSON(t *testing.T, client *http.Client, url, token string, payload any) (int, []byte) {
	t.Helper()
	body, err := json.Marshal(payload)
	if err != nil {
		t.Fatalf("marshal payload: %v", err)
	}
	status, _, data := doRequest(t, client, http.MethodPost, url, token, body)
	return status, data
}

func loginViaHTTP(t *testing.T, client *http.Client, baseURL, username, password, deviceID, deviceName string) LoginResponse {
	t.Helper()
	status, body := postJSON(t, client, baseURL+"/v1/auth/login", "", LoginRequest{
		Username: username, Password: password, DeviceID: deviceID, DeviceName: deviceName,
	})
	if status != http.StatusOK {
		t.Fatalf("login %s: status=%d body=%s", username, status, body)
	}
	var out LoginResponse
	if err := json.Unmarshal(body, &out); err != nil {
		t.Fatalf("decode login response: %v body=%s", err, body)
	}
	return out
}

func pullViaHTTP(t *testing.T, client *http.Client, baseURL, token string, since int64, limit int) PullResponse {
	t.Helper()
	url := fmt.Sprintf("%s/v1/sync/pull?since=%d&limit=%d", baseURL, since, limit)
	status, _, body := doRequest(t, client, http.MethodGet, url, token, nil)
	if status != http.StatusOK {
		t.Fatalf("pull: status=%d body=%s", status, body)
	}
	var out PullResponse
	if err := json.Unmarshal(body, &out); err != nil {
		t.Fatalf("decode pull response: %v body=%s", err, body)
	}
	return out
}

func pushViaHTTP(t *testing.T, client *http.Client, baseURL, token string, req PushRequest) (int, PushResponse, []byte) {
	t.Helper()
	status, body := postJSON(t, client, baseURL+"/v1/sync/push", token, req)
	var out PushResponse
	if status == http.StatusOK {
		if err := json.Unmarshal(body, &out); err != nil {
			t.Fatalf("decode push response: %v body=%s", err, body)
		}
	}
	return status, out, body
}

func TestAuthLoginHealthAndLoggingHTTP(t *testing.T) {
	st, srv, logs := newTestHTTPServer(t)
	client := srv.Client()
	if _, _, err := st.AddUser("mia", "Demo", "home", "s3cret-pw"); err != nil {
		t.Fatalf("AddUser: %v", err)
	}

	// /healthz is public and reports all three checks.
	status, _, body := doRequest(t, client, http.MethodGet, srv.URL+"/healthz", "", nil)
	if status != http.StatusOK {
		t.Fatalf("healthz status=%d body=%s", status, body)
	}
	var health HealthResponse
	if err := json.Unmarshal(body, &health); err != nil {
		t.Fatalf("decode healthz: %v", err)
	}
	if !health.Ok || !health.DBOK || !health.BlobsDirOK || health.Version != Version {
		t.Fatalf("unexpected healthz: %+v", health)
	}

	// Wrong password and unknown user both return 401 unauthorized.
	for _, tc := range []struct{ username, password string }{
		{"mia", "wrong-password"},
		{"ghost", "whatever"},
	} {
		status, body := postJSON(t, client, srv.URL+"/v1/auth/login", "", LoginRequest{
			Username: tc.username, Password: tc.password, DeviceID: "phone-a", DeviceName: "手机",
		})
		if status != http.StatusUnauthorized || !strings.Contains(string(body), `"unauthorized"`) {
			t.Fatalf("bad login (%s): status=%d body=%s", tc.username, status, body)
		}
	}
	// Missing device_id is a bad request.
	status, _ = postJSON(t, client, srv.URL+"/v1/auth/login", "", LoginRequest{
		Username: "mia", Password: "s3cret-pw",
	})
	if status != http.StatusBadRequest {
		t.Fatalf("missing device_id status=%d", status)
	}

	// Protected endpoints without or with a bogus token return 401.
	for _, tc := range []struct {
		method, path string
		body         []byte
	}{
		{http.MethodPost, "/v1/sync/push", []byte(`{"device_id":"d","records":[]}`)},
		{http.MethodGet, "/v1/sync/pull?since=0", nil},
		{http.MethodPut, "/v1/blobs/" + strings.Repeat("a", 64), []byte("x")},
		{http.MethodGet, "/v1/blobs/" + strings.Repeat("a", 64), nil},
	} {
		for _, token := range []string{"", "bogus-token"} {
			status, _, body := doRequest(t, client, tc.method, srv.URL+tc.path, token, tc.body)
			if status != http.StatusUnauthorized || !strings.Contains(string(body), `"unauthorized"`) {
				t.Fatalf("%s %s token=%q: status=%d body=%s", tc.method, tc.path, token, status, body)
			}
		}
	}

	// Successful login.
	login := loginViaHTTP(t, client, srv.URL, "mia", "s3cret-pw", "phone-a", "Demo 的手机")
	if len(login.Token) != 43 {
		t.Fatalf("unexpected token length %d", len(login.Token))
	}
	if login.User.Username != "mia" || login.User.Display != "Demo" || login.User.UUID == "" || login.User.MemberUUID == "" {
		t.Fatalf("unexpected login user: %+v", login.User)
	}
	if login.Ledger.UUID == "" || login.Ledger.Name != "home" {
		t.Fatalf("unexpected login ledger: %+v", login.Ledger)
	}

	// The token must be stored hashed, and logs must never include password/token.
	var tokenHash string
	if err := st.db.QueryRow(`SELECT token_hash FROM devices WHERE device_id = 'phone-a'`).Scan(&tokenHash); err != nil {
		t.Fatalf("query token hash: %v", err)
	}
	if tokenHash != sha256Hex(login.Token) || tokenHash == login.Token {
		t.Fatalf("token not stored as sha256: %q", tokenHash)
	}
	logText := logs.String()
	if strings.Contains(logText, "s3cret-pw") || strings.Contains(logText, login.Token) {
		t.Fatalf("log leaked secret: %s", logText)
	}
	if !strings.Contains(logText, "path=/v1/auth/login") || !strings.Contains(logText, "user=mia") ||
		!strings.Contains(logText, "status=401") || !strings.Contains(logText, "duration=") {
		t.Fatalf("log line missing required fields: %s", logText)
	}

	// Logging in again from the same device rotates the token.
	second := loginViaHTTP(t, client, srv.URL, "mia", "s3cret-pw", "phone-a", "Demo 的手机")
	if second.Token == login.Token {
		t.Fatalf("expected a fresh token on re-login")
	}
	if status, _, _ := doRequest(t, client, http.MethodGet, srv.URL+"/v1/sync/pull?since=0", login.Token, nil); status != http.StatusUnauthorized {
		t.Fatalf("old token should be 401, got %d", status)
	}
	if status, _, _ := doRequest(t, client, http.MethodGet, srv.URL+"/v1/sync/pull?since=0", second.Token, nil); status != http.StatusOK {
		t.Fatalf("new token should work, got %d", status)
	}

	// Revoking via the store invalidates the token.
	tokens, err := st.ListTokens("mia")
	if err != nil || len(tokens) != 1 {
		t.Fatalf("ListTokens: %+v err=%v", tokens, err)
	}
	if found, err := st.RevokeToken(tokens[0].ID); err != nil || !found {
		t.Fatalf("RevokeToken: found=%v err=%v", found, err)
	}
	if status, _, _ := doRequest(t, client, http.MethodGet, srv.URL+"/v1/sync/pull?since=0", second.Token, nil); status != http.StatusUnauthorized {
		t.Fatalf("revoked token should be 401, got %d", status)
	}

	// Unwritable blobs dir makes healthz fail with 503 and blobs_dir_ok=false.
	if err := os.Chmod(st.blobsDir, 0o555); err != nil {
		t.Fatalf("chmod blobs dir: %v", err)
	}
	defer func() { _ = os.Chmod(st.blobsDir, 0o755) }()
	status, _, body = doRequest(t, client, http.MethodGet, srv.URL+"/healthz", "", nil)
	if status != http.StatusServiceUnavailable {
		t.Fatalf("healthz with unwritable blobs dir status=%d body=%s", status, body)
	}
	health = HealthResponse{}
	if err := json.Unmarshal(body, &health); err != nil {
		t.Fatalf("decode healthz: %v", err)
	}
	if health.Ok || health.BlobsDirOK || !health.DBOK {
		t.Fatalf("unexpected healthz with unwritable blobs: %+v", health)
	}
}

func TestTwoUsersSyncIntegrationHTTP(t *testing.T) {
	st, srv, _ := newTestHTTPServer(t)
	client := srv.Client()

	u1, ledger1, err := st.AddUser("demo", "Demo", "home", "pw-demo")
	if err != nil {
		t.Fatalf("AddUser demo: %v", err)
	}
	u2, ledger2, err := st.AddUser("xiaotuan", "小团", "home", "pw-xiaotuan")
	if err != nil {
		t.Fatalf("AddUser xiaotuan: %v", err)
	}
	if ledger1.ID != ledger2.ID || u1.MemberUUID == u2.MemberUUID {
		t.Fatalf("users should share one ledger with distinct members: %+v %+v", ledger1, ledger2)
	}

	sessA := loginViaHTTP(t, client, srv.URL, "demo", "pw-demo", "phone-demo", "Demo 的手机")
	sessB := loginViaHTTP(t, client, srv.URL, "xiaotuan", "pw-xiaotuan", "phone-tuan", "小团的手机")
	if sessA.Ledger.UUID != sessB.Ledger.UUID || sessA.Ledger.UUID != ledger1.UUID {
		t.Fatalf("ledger uuid mismatch: A=%s B=%s want=%s", sessA.Ledger.UUID, sessB.Ledger.UUID, ledger1.UUID)
	}
	if sessA.User.MemberUUID == sessB.User.MemberUUID || sessA.User.MemberUUID != u1.MemberUUID || sessB.User.MemberUUID != u2.MemberUUID {
		t.Fatalf("member uuid mismatch: A=%+v B=%+v", sessA.User, sessB.User)
	}

	// Both users see both seeded member records at seq 1..2.
	for _, sess := range []LoginResponse{sessA, sessB} {
		page := pullViaHTTP(t, client, srv.URL, sess.Token, 0, 500)
		if len(page.Records) != 2 || page.HasMore || page.NextSince != 2 {
			t.Fatalf("initial pull: %+v", page)
		}
		names := map[string]bool{}
		for _, rec := range page.Records {
			if rec.Table != "members" {
				t.Fatalf("expected member record, got %+v", rec)
			}
			var data map[string]any
			if err := json.Unmarshal(rec.Data, &data); err != nil {
				t.Fatalf("member data: %v", err)
			}
			if data["ledger_uuid"] != ledger1.UUID {
				t.Fatalf("member ledger_uuid=%v want %s", data["ledger_uuid"], ledger1.UUID)
			}
			names[fmt.Sprint(data["name"])] = true
		}
		if !names["Demo"] || !names["小团"] {
			t.Fatalf("member names not visible to both users: %v", names)
		}
	}

	// A pushes three records.
	pushA := PushRequest{
		DeviceID: "phone-demo",
		Records: []Record{
			mustRecord("categories", "cat-1", 1, "2026-12-18T10:00:00.000Z", "phone-demo", nil, map[string]any{"name": "奶茶"}),
			mustRecord("bills", "bill-1", 1, "2026-12-18T10:01:00.000Z", "phone-demo", nil, map[string]any{"amount": 1800, "note": "下午茶"}),
			mustRecord("attachments", "att-1", 1, "2026-12-18T10:02:00.000Z", "phone-demo", nil, map[string]any{"sha256": strings.Repeat("a", 64)}),
		},
	}
	status, pushRes, body := pushViaHTTP(t, client, srv.URL, sessA.Token, pushA)
	if status != http.StatusOK || len(pushRes.Accepted) != 3 || len(pushRes.Rejected) != 0 || pushRes.ServerSeq != 5 {
		t.Fatalf("push A: status=%d res=%+v body=%s", status, pushRes, body)
	}

	// B pulls in pages of 2: 3 records → 2 + 1.
	page1 := pullViaHTTP(t, client, srv.URL, sessB.Token, 2, 2)
	if len(page1.Records) != 2 || !page1.HasMore || page1.NextSince != 4 {
		t.Fatalf("B page 1: %+v", page1)
	}
	page2 := pullViaHTTP(t, client, srv.URL, sessB.Token, page1.NextSince, 2)
	if len(page2.Records) != 1 || page2.HasMore || page2.NextSince != 5 {
		t.Fatalf("B page 2: %+v", page2)
	}
	got := append(page1.Records, page2.Records...)
	if got[0].UUID != "cat-1" || got[1].UUID != "bill-1" || got[2].UUID != "att-1" {
		t.Fatalf("B pulled unexpected records: %+v", got)
	}
	if got[0].Seq != 3 || got[1].Seq != 4 || got[2].Seq != 5 {
		t.Fatalf("unexpected seqs: %d %d %d", got[0].Seq, got[1].Seq, got[2].Seq)
	}

	// B updates bill-1 with a newer timestamp.
	update := PushRequest{
		DeviceID: "phone-tuan",
		Records: []Record{
			mustRecord("bills", "bill-1", 2, "2026-12-18T10:05:00.000Z", "phone-tuan", nil, map[string]any{"amount": 2000, "note": "改价"}),
		},
	}
	status, pushRes, body = pushViaHTTP(t, client, srv.URL, sessB.Token, update)
	if status != http.StatusOK || len(pushRes.Accepted) != 1 || len(pushRes.Rejected) != 0 || pushRes.ServerSeq != 6 {
		t.Fatalf("B update: status=%d res=%+v body=%s", status, pushRes, body)
	}

	// A pushes a stale version: rejected with the server's newer record.
	stale := PushRequest{
		DeviceID: "phone-demo",
		Records: []Record{
			mustRecord("bills", "bill-1", 2, "2026-12-18T10:03:00.000Z", "phone-demo", nil, map[string]any{"amount": 1500}),
		},
	}
	status, pushRes, body = pushViaHTTP(t, client, srv.URL, sessA.Token, stale)
	if status != http.StatusOK || len(pushRes.Accepted) != 0 || len(pushRes.Rejected) != 1 || pushRes.ServerSeq != 6 {
		t.Fatalf("A stale push: status=%d res=%+v body=%s", status, pushRes, body)
	}
	rej := pushRes.Rejected[0]
	if rej.UUID != "bill-1" || rej.Rev != 2 || rej.DeviceID != "phone-tuan" || rej.UpdatedAt != "2026-12-18T10:05:00.000Z" {
		t.Fatalf("rejected record: %+v", rej)
	}
	if !strings.Contains(string(rej.Data), `"amount":2000`) {
		t.Fatalf("rejected data should be server version: %s", rej.Data)
	}

	// A pulls since 5 and sees B's update at seq 6.
	aPage := pullViaHTTP(t, client, srv.URL, sessA.Token, 5, 10)
	if len(aPage.Records) != 1 || aPage.Records[0].UUID != "bill-1" || aPage.Records[0].Rev != 2 || aPage.NextSince != 6 {
		t.Fatalf("A pull after conflict: %+v", aPage)
	}

	// Tombstone propagates from A to B.
	deletedAt := "2026-12-18T10:06:00.000Z"
	tombstone := PushRequest{
		DeviceID: "phone-demo",
		Records: []Record{
			mustRecord("attachments", "att-1", 2, deletedAt, "phone-demo", &deletedAt, map[string]any{}),
		},
	}
	status, pushRes, body = pushViaHTTP(t, client, srv.URL, sessA.Token, tombstone)
	if status != http.StatusOK || len(pushRes.Accepted) != 1 || pushRes.ServerSeq != 7 {
		t.Fatalf("A tombstone: status=%d res=%+v body=%s", status, pushRes, body)
	}
	bPage := pullViaHTTP(t, client, srv.URL, sessB.Token, 6, 10)
	if len(bPage.Records) != 1 || bPage.Records[0].UUID != "att-1" || bPage.Records[0].DeletedAt == nil ||
		*bPage.Records[0].DeletedAt != deletedAt {
		t.Fatalf("B pull tombstone: %+v", bPage)
	}

	// ---- Blob upload/download between the two users ----
	content := []byte("fake original image bytes")
	sum := sha256.Sum256(content)
	sha := hex.EncodeToString(sum[:])

	status, _, body = doRequest(t, client, http.MethodPut, srv.URL+"/v1/blobs/"+sha, sessA.Token, content)
	if status != http.StatusOK {
		t.Fatalf("A PUT blob: status=%d body=%s", status, body)
	}
	// Corrupted content with the same claimed sha is rejected.
	status, _, body = doRequest(t, client, http.MethodPut, srv.URL+"/v1/blobs/"+sha, sessA.Token, []byte("tampered"))
	if status != http.StatusBadRequest || !strings.Contains(string(body), `"sha256_mismatch"`) {
		t.Fatalf("bad sha PUT: status=%d body=%s", status, body)
	}
	// Invalid sha in path.
	status, _, _ = doRequest(t, client, http.MethodPut, srv.URL+"/v1/blobs/not-a-sha", sessA.Token, content)
	if status != http.StatusBadRequest {
		t.Fatalf("invalid sha status=%d", status)
	}
	// B can HEAD and GET the same blob.
	status, headers, body := doRequest(t, client, http.MethodHead, srv.URL+"/v1/blobs/"+sha, sessB.Token, nil)
	if status != http.StatusOK || headers.Get("Content-Length") != fmt.Sprint(len(content)) || len(body) != 0 {
		t.Fatalf("B HEAD blob: status=%d headers=%v bodyLen=%d", status, headers, len(body))
	}
	status, _, body = doRequest(t, client, http.MethodGet, srv.URL+"/v1/blobs/"+sha, sessB.Token, nil)
	if status != http.StatusOK || !bytes.Equal(body, content) {
		t.Fatalf("B GET blob: status=%d body=%q", status, body)
	}
	// Thumb is uploaded separately and not hash-verified.
	status, _, _ = doRequest(t, client, http.MethodGet, srv.URL+"/v1/blobs/"+sha+"/thumb", sessB.Token, nil)
	if status != http.StatusNotFound {
		t.Fatalf("missing thumb status=%d", status)
	}
	thumb := []byte("thumb-bytes")
	status, _, body = doRequest(t, client, http.MethodPut, srv.URL+"/v1/blobs/"+sha+"/thumb", sessB.Token, thumb)
	if status != http.StatusOK {
		t.Fatalf("B PUT thumb: status=%d body=%s", status, body)
	}
	status, headers, _ = doRequest(t, client, http.MethodHead, srv.URL+"/v1/blobs/"+sha+"/thumb", sessA.Token, nil)
	if status != http.StatusOK || headers.Get("Content-Length") != fmt.Sprint(len(thumb)) {
		t.Fatalf("A HEAD thumb: status=%d headers=%v", status, headers)
	}
	status, _, body = doRequest(t, client, http.MethodGet, srv.URL+"/v1/blobs/"+sha+"/thumb", sessA.Token, nil)
	if status != http.StatusOK || !bytes.Equal(body, thumb) {
		t.Fatalf("A GET thumb: status=%d body=%q", status, body)
	}
	unknownSHA := strings.Repeat("b", 64)
	status, _, _ = doRequest(t, client, http.MethodHead, srv.URL+"/v1/blobs/"+unknownSHA, sessA.Token, nil)
	if status != http.StatusNotFound {
		t.Fatalf("unknown blob HEAD status=%d", status)
	}

	// Another ledger cannot see home records, even with the same uuids.
	_, otherLedger, err := st.AddUser("other", "Other", "other-ledger", "pw-other")
	if err != nil {
		t.Fatalf("AddUser other: %v", err)
	}
	sessC := loginViaHTTP(t, client, srv.URL, "other", "pw-other", "phone-other", "Other 手机")
	if sessC.Ledger.UUID == ledger1.UUID {
		t.Fatalf("other ledger uuid must differ")
	}
	otherPull := pullViaHTTP(t, client, srv.URL, sessC.Token, 0, 500)
	if len(otherPull.Records) != 1 || otherPull.Records[0].Table != "members" {
		t.Fatalf("other ledger saw home data: %+v", otherPull.Records)
	}
	otherPush := PushRequest{
		DeviceID: "phone-other",
		Records: []Record{
			mustRecord("bills", "bill-1", 1, "2026-12-18T11:00:00.000Z", "phone-other", nil, map[string]any{"amount": 777}),
		},
	}
	status, pushRes, body = pushViaHTTP(t, client, srv.URL, sessC.Token, otherPush)
	if status != http.StatusOK || len(pushRes.Accepted) != 1 || pushRes.ServerSeq != 2 {
		t.Fatalf("other ledger push: status=%d res=%+v body=%s", status, pushRes, body)
	}
	homeAll := pullViaHTTP(t, client, srv.URL, sessA.Token, 0, 500)
	foundBill := false
	for _, rec := range homeAll.Records {
		if rec.UUID == "bill-1" && rec.Table == "bills" {
			foundBill = true
			if !strings.Contains(string(rec.Data), `"amount":2000`) || rec.Seq != 6 {
				t.Fatalf("home bill changed by other ledger: %+v", rec)
			}
		}
	}
	if !foundBill || otherLedger.ID == ledger1.ID {
		t.Fatalf("home ledger missing bill or ledger collision")
	}
}

func TestRecurringRulesWhitelistHTTP(t *testing.T) {
	st, srv, _ := newTestHTTPServer(t)
	client := srv.Client()
	if _, _, err := st.AddUser("mia", "Demo", "home", "pw"); err != nil {
		t.Fatalf("AddUser: %v", err)
	}
	sess := loginViaHTTP(t, client, srv.URL, "mia", "pw", "phone-a", "手机")
	rule := mustRecord("recurring_rules", "rule-1", 1, "2026-12-18T10:00:00.000Z", "phone-a", nil, map[string]any{
		"ledger_uuid": "ledger-uuid", "frequency": "monthly", "every_n": 1,
		"start_date": "2026-12-31", "tag_uuids": []string{"tag-1"},
	})
	status, res, body := pushViaHTTP(t, client, srv.URL, sess.Token, PushRequest{DeviceID: "phone-a", Records: []Record{rule}})
	if status != http.StatusOK || len(res.Accepted) != 1 || len(res.Rejected) != 0 || res.ServerSeq != 2 {
		t.Fatalf("push recurring_rules: status=%d res=%+v body=%s", status, res, body)
	}
	pulled := pullViaHTTP(t, client, srv.URL, sess.Token, 1, 10)
	if len(pulled.Records) != 1 || pulled.Records[0].Table != "recurring_rules" || pulled.Records[0].UUID != "rule-1" {
		t.Fatalf("pull recurring_rules: %+v", pulled)
	}
	if !strings.Contains(string(pulled.Records[0].Data), `"frequency":"monthly"`) {
		t.Fatalf("recurring rule data lost: %s", pulled.Records[0].Data)
	}
}

func TestPushValidationHTTP(t *testing.T) {
	st, srv, _ := newTestHTTPServer(t)
	client := srv.Client()
	if _, _, err := st.AddUser("mia", "Demo", "home", "pw"); err != nil {
		t.Fatalf("AddUser: %v", err)
	}
	sess := loginViaHTTP(t, client, srv.URL, "mia", "pw", "phone-a", "手机")
	valid := mustRecord("bills", "bill-1", 1, "2026-12-18T10:00:00.000Z", "phone-a", nil, map[string]any{"amount": 100})

	// More than 500 records in a batch.
	many := make([]Record, 501)
	for i := range many {
		many[i] = valid
		many[i].UUID = fmt.Sprintf("bill-%d", i)
	}
	status, _, body := pushViaHTTP(t, client, srv.URL, sess.Token, PushRequest{DeviceID: "phone-a", Records: many})
	if status != http.StatusBadRequest || !strings.Contains(string(body), `"too_many_records"`) {
		t.Fatalf("too many records: status=%d body=%s", status, body)
	}

	// Table not in whitelist.
	badTable := valid
	badTable.Table = "users"
	status, _, body = pushViaHTTP(t, client, srv.URL, sess.Token, PushRequest{DeviceID: "phone-a", Records: []Record{badTable}})
	if status != http.StatusBadRequest || !strings.Contains(string(body), `"invalid_record"`) {
		t.Fatalf("bad table: status=%d body=%s", status, body)
	}

	// Missing/invalid updated_at.
	badTime := valid
	badTime.UpdatedAt = ""
	status, _, body = pushViaHTTP(t, client, srv.URL, sess.Token, PushRequest{DeviceID: "phone-a", Records: []Record{badTime}})
	if status != http.StatusBadRequest || !strings.Contains(string(body), `"invalid_record"`) {
		t.Fatalf("bad updated_at: status=%d body=%s", status, body)
	}

	// data must be a JSON object.
	badData := valid
	badData.Data = json.RawMessage(`[1,2,3]`)
	status, _, body = pushViaHTTP(t, client, srv.URL, sess.Token, PushRequest{DeviceID: "phone-a", Records: []Record{badData}})
	if status != http.StatusBadRequest || !strings.Contains(string(body), `"invalid_record"`) {
		t.Fatalf("bad data: status=%d body=%s", status, body)
	}

	// Empty data normalizes to {} and empty record device_id falls back to request device_id.
	okRec := valid
	okRec.Data = nil
	okRec.DeviceID = ""
	status, res, body := pushViaHTTP(t, client, srv.URL, sess.Token, PushRequest{DeviceID: "phone-a", Records: []Record{okRec}})
	if status != http.StatusOK || len(res.Accepted) != 1 || res.ServerSeq != 2 {
		t.Fatalf("normalized push: status=%d res=%+v body=%s", status, res, body)
	}
	pulled := pullViaHTTP(t, client, srv.URL, sess.Token, 1, 10)
	if len(pulled.Records) != 1 || pulled.Records[0].DeviceID != "phone-a" || string(pulled.Records[0].Data) != "{}" {
		t.Fatalf("normalized record: %+v", pulled.Records)
	}

	// Malformed JSON body.
	status, _, _ = doRequest(t, client, http.MethodPost, srv.URL+"/v1/sync/push", sess.Token, []byte("{"))
	if status != http.StatusBadRequest {
		t.Fatalf("malformed push body status=%d", status)
	}

	// Invalid pull parameters.
	for _, query := range []string{"since=-1", "limit=0", "limit=abc", "since=abc"} {
		status, _, _ := doRequest(t, client, http.MethodGet, srv.URL+"/v1/sync/pull?"+query, sess.Token, nil)
		if status != http.StatusBadRequest {
			t.Fatalf("pull?%s status=%d", query, status)
		}
	}
}

func TestAccountsWhitelistHTTP(t *testing.T) {
	st, srv, _ := newTestHTTPServer(t)
	client := srv.Client()
	if _, _, err := st.AddUser("mia", "Demo", "home", "pw"); err != nil {
		t.Fatalf("AddUser: %v", err)
	}
	sess := loginViaHTTP(t, client, srv.URL, "mia", "pw", "phone-a", "手机")
	acc := mustRecord("accounts", "acc-1", 1, "2026-12-19T10:00:00.000Z", "phone-a", nil, map[string]any{
		"ledger_uuid": "ledger-uuid", "name": "招行信用卡", "kind": "credit", "initial_balance": -1200,
	})
	status, res, body := pushViaHTTP(t, client, srv.URL, sess.Token, PushRequest{DeviceID: "phone-a", Records: []Record{acc}})
	if status != http.StatusOK || len(res.Accepted) != 1 || len(res.Rejected) != 0 {
		t.Fatalf("push accounts: status=%d res=%+v body=%s", status, res, body)
	}
	pulled := pullViaHTTP(t, client, srv.URL, sess.Token, 1, 10)
	if len(pulled.Records) != 1 || pulled.Records[0].Table != "accounts" || !strings.Contains(string(pulled.Records[0].Data), `"kind":"credit"`) {
		t.Fatalf("pull accounts: %+v", pulled)
	}
}
