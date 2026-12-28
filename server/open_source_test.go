package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestBlobAccessIsScopedToLedger(t *testing.T) {
	st, srv, _ := newTestHTTPServer(t)
	client := srv.Client()
	mustAddUser(t, st, "alice", "Alice", "home", "pw-alice")
	mustAddUser(t, st, "bob", "Bob", "home", "pw-bob")
	mustAddUser(t, st, "carol", "Carol", "other", "pw-carol")
	sessA := loginViaHTTP(t, client, srv.URL, "alice", "pw-alice", "phone-a", "A")
	sessB := loginViaHTTP(t, client, srv.URL, "bob", "pw-bob", "phone-b", "B")
	sessC := loginViaHTTP(t, client, srv.URL, "carol", "pw-carol", "phone-c", "C")

	content := []byte("private ledger image bytes")
	sum := sha256.Sum256(content)
	sha := hex.EncodeToString(sum[:])
	status, _, body := doRequest(t, client, http.MethodPut, srv.URL+"/v1/blobs/"+sha, sessA.Token, content)
	if status != http.StatusOK {
		t.Fatalf("A put blob: status=%d body=%s", status, body)
	}
	// Same ledger can access the blob.
	if status, _, body := doRequest(t, client, http.MethodGet, srv.URL+"/v1/blobs/"+sha, sessB.Token, nil); status != http.StatusOK || !bytes.Equal(body, content) {
		t.Fatalf("B same ledger get blob: status=%d body=%q", status, body)
	}
	// Another ledger cannot read/head the blob, even with the exact sha.
	for _, method := range []string{http.MethodGet, http.MethodHead} {
		status, _, body := doRequest(t, client, method, srv.URL+"/v1/blobs/"+sha, sessC.Token, nil)
		if status != http.StatusNotFound {
			t.Fatalf("C %s cross-ledger blob: status=%d body=%s", method, status, body)
		}
	}
	// C can upload the same content to its own ledger and then access it.
	status, _, body = doRequest(t, client, http.MethodPut, srv.URL+"/v1/blobs/"+sha, sessC.Token, content)
	if status != http.StatusOK {
		t.Fatalf("C put blob: status=%d body=%s", status, body)
	}
	if status, _, body := doRequest(t, client, http.MethodGet, srv.URL+"/v1/blobs/"+sha, sessC.Token, nil); status != http.StatusOK || !bytes.Equal(body, content) {
		t.Fatalf("C get own blob: status=%d body=%q", status, body)
	}
	// Still readable for A after C also associated the same content.
	if status, _, _ := doRequest(t, client, http.MethodGet, srv.URL+"/v1/blobs/"+sha, sessA.Token, nil); status != http.StatusOK {
		t.Fatalf("A get blob after C upload: status=%d", status)
	}
}

func TestServerSchemaMigrationsAndReopen(t *testing.T) {
	dir := t.TempDir()
	st, err := openStore(dir)
	if err != nil {
		t.Fatal(err)
	}
	rows, err := st.db.Query(`SELECT version FROM schema_migrations ORDER BY version`)
	if err != nil {
		t.Fatal(err)
	}
	var versions []int
	for rows.Next() {
		var v int
		if err := rows.Scan(&v); err != nil {
			t.Fatal(err)
		}
		versions = append(versions, v)
	}
	rows.Close()
	if fmt.Sprint(versions) != "[1 2 3 4 5 6 7 8 9 10]" {
		t.Fatalf("schema versions = %v, want [1 2 3 4 5 6 7 8 9 10]", versions)
	}
	if _, err := st.db.Exec(`SELECT COUNT(*) FROM ledger_blobs`); err != nil {
		t.Fatalf("ledger_blobs missing: %v", err)
	}
	// Reopening an already migrated DB must be idempotent.
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}
	st2, err := openStore(dir)
	if err != nil {
		t.Fatalf("reopen store: %v", err)
	}
	defer st2.Close()
	var count int
	if err := st2.db.QueryRow(`SELECT COUNT(*) FROM schema_migrations`).Scan(&count); err != nil || count != 10 {
		t.Fatalf("migrations after reopen: count=%d err=%v", count, err)
	}
}

func TestAIConfigEnvAndDefaultsArePortable(t *testing.T) {
	t.Setenv("LEDGERD_AI_ENV", "")
	if got := defaultAIEnvPath(); got != "ai.env" {
		t.Fatalf("defaultAIEnvPath = %q, want ai.env", got)
	}
	if strings.Contains(resolveOCRBin(), "/Volumes/") {
		t.Fatalf("resolveOCRBin should default next to ledgerd, got %q", resolveOCRBin())
	}
	if defaultDataDir != "./data" {
		t.Fatalf("defaultDataDir = %q", defaultDataDir)
	}
}

func TestBackupAndRestoreCommand(t *testing.T) {
	srcDir := t.TempDir()
	st, err := openStore(srcDir)
	if err != nil {
		t.Fatal(err)
	}
	mustAddUser(t, st, "alice", "Alice", "home", "pw-alice")
	if err := st.PutBlobForLedger(1, strings.Repeat("a", 64), []byte("blob-data"), false); err != nil {
		t.Fatal(err)
	}
	backupDir := t.TempDir() + "/backup"
	if err := cmdBackup([]string{backupDir}, srcDir); err != nil {
		t.Fatalf("backup: %v", err)
	}
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}
	restoreDir := t.TempDir() + "/data"
	if err := cmdRestore([]string{backupDir}, restoreDir); err != nil {
		t.Fatalf("restore: %v", err)
	}
	restored, err := openStore(restoreDir)
	if err != nil {
		t.Fatalf("open restored store: %v", err)
	}
	defer restored.Close()
	var users int
	if err := restored.db.QueryRow(`SELECT COUNT(*) FROM users`).Scan(&users); err != nil || users != 1 {
		t.Fatalf("restored users=%d err=%v", users, err)
	}
	if _, err := os.Stat(filepath.Join(restoreDir, "blobs", "aa", strings.Repeat("a", 64))); err != nil {
		t.Fatalf("restored blob missing: %v", err)
	}
	// Restoring over existing data requires --force.
	if err := cmdRestore([]string{backupDir}, restoreDir); err == nil {
		t.Fatal("expected restore without --force over existing data to fail")
	}
	if err := cmdRestore([]string{backupDir, "--force"}, restoreDir); err != nil {
		t.Fatalf("restore --force: %v", err)
	}
}

func TestInviteCodesExpire(t *testing.T) {
	st := newTestStore(t)
	mustAddUser(t, st, "alice", "Alice", "home", "pw-alice")
	mustAddUser(t, st, "bob", "Bob", "bob", "pw-bob")
	alice, err := getUserByUsername(st.db, "alice")
	if err != nil {
		t.Fatal(err)
	}
	bob, err := getUserByUsername(st.db, "bob")
	if err != nil {
		t.Fatal(err)
	}
	code, err := st.ShareLedger(alice)
	if err != nil {
		t.Fatal(err)
	}
	// Simulate an expired invite.
	if _, err := st.db.Exec(`UPDATE ledger_invites SET expires_at = ? WHERE code = ?`, "2000-01-01T00:00:00.000Z", code); err != nil {
		t.Fatal(err)
	}
	if _, err := st.JoinLedger(bob, code); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expired invite join err=%v, want ErrNotFound", err)
	}
	// Sharing again must not return the expired code.
	code2, err := st.ShareLedger(alice)
	if err != nil {
		t.Fatal(err)
	}
	if code2 == code {
		t.Fatalf("ShareLedger returned expired code %q", code)
	}
	if _, err := st.JoinLedger(bob, code2); err != nil {
		t.Fatalf("join fresh invite: %v", err)
	}
}

func TestAuthRateLimiting(t *testing.T) {
	st, srv, _ := newTestHTTPServer(t)
	client := srv.Client()
	mustAddUser(t, st, "alice", "Alice", "home", "correct-pw")
	body, _ := json.Marshal(LoginRequest{Username: "alice", Password: "wrong", DeviceID: "phone", DeviceName: "P"})
	limited := false
	for i := 0; i < 40; i++ {
		req, _ := http.NewRequest(http.MethodPost, srv.URL+"/v1/auth/login", bytes.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		resp, err := client.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		var buf bytes.Buffer
		_, _ = buf.ReadFrom(resp.Body)
		resp.Body.Close()
		if resp.StatusCode == http.StatusTooManyRequests && strings.Contains(buf.String(), "too_many_attempts") {
			limited = true
			break
		}
		if resp.StatusCode != http.StatusUnauthorized {
			t.Fatalf("attempt %d status=%d body=%s", i, resp.StatusCode, buf.String())
		}
	}
	if !limited {
		t.Fatal("expected login rate limit 429")
	}
	// Another username is not blocked by alice's failed attempts.
	req, _ := http.NewRequest(http.MethodPost, srv.URL+"/v1/auth/login", bytes.NewReader(func() []byte {
		b, _ := json.Marshal(LoginRequest{Username: "nobody", Password: "x", DeviceID: "phone", DeviceName: "P"})
		return b
	}()))
	req.Header.Set("Content-Type", "application/json")
	resp, err := client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("other username status=%d, want 401", resp.StatusCode)
	}
}
