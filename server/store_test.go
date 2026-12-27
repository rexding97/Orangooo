package main

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"sync"
	"testing"
)

func newTestStore(t *testing.T) *Store {
	t.Helper()
	st, err := openStore(t.TempDir())
	if err != nil {
		t.Fatalf("openStore: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })
	return st
}

func mustAddUser(t *testing.T, st *Store, username, display, ledger, password string) (User, Ledger) {
	t.Helper()
	u, l, err := st.AddUser(username, display, ledger, password)
	if err != nil {
		t.Fatalf("AddUser(%s): %v", username, err)
	}
	return u, l
}

func mustRecord(table, uuid string, rev int64, updatedAt, deviceID string, deletedAt *string, data any) Record {
	raw, err := json.Marshal(data)
	if err != nil {
		panic(err)
	}
	return Record{
		Table:     table,
		UUID:      uuid,
		Rev:       rev,
		UpdatedAt: updatedAt,
		DeviceID:  deviceID,
		DeletedAt: deletedAt,
		Data:      json.RawMessage(raw),
	}
}

func mustNormalize(t *testing.T, rec Record, fallback string) Record {
	t.Helper()
	if err := normalizeRecord(&rec, fallback); err != nil {
		t.Fatalf("normalizeRecord: %v", err)
	}
	return rec
}

func TestLWWConflictResolution(t *testing.T) {
	st := newTestStore(t)
	_, ledger := mustAddUser(t, st, "mia", "Demo", "home", "pw")
	base := ledger.MaxSeq

	r1 := mustNormalize(t, mustRecord("bills", "bill-1", 1, "2026-12-18T12:00:00.000Z", "dev-a", nil, map[string]any{"amount": 1800}), "dev-a")
	res, err := st.Push(ledger.ID, []Record{r1})
	if err != nil {
		t.Fatalf("push initial: %v", err)
	}
	if len(res.Accepted) != 1 || len(res.Rejected) != 0 || res.ServerSeq != base+1 {
		t.Fatalf("unexpected initial push result: %+v", res)
	}

	// Older timestamp loses; server returns its current version in rejected.
	older := mustNormalize(t, mustRecord("bills", "bill-1", 2, "2026-12-18T11:59:59.999Z", "dev-z", nil, map[string]any{"amount": 9999}), "dev-z")
	res, err = st.Push(ledger.ID, []Record{older})
	if err != nil {
		t.Fatalf("push older: %v", err)
	}
	if len(res.Accepted) != 0 || len(res.Rejected) != 1 {
		t.Fatalf("older record should be rejected: %+v", res)
	}
	if res.Rejected[0].Rev != 1 || res.Rejected[0].UpdatedAt != r1.UpdatedAt {
		t.Fatalf("rejected record should be the server version: %+v", res.Rejected[0])
	}
	if res.ServerSeq != base+1 {
		t.Fatalf("server_seq changed after rejected push: %d", res.ServerSeq)
	}

	// Same updated_at, device_id and rev is an idempotent duplicate (a retried push).
	duplicate := mustNormalize(t, mustRecord("bills", "bill-1", 1, "2026-12-18T12:00:00.000Z", "dev-a", nil, map[string]any{"amount": 1}), "dev-a")
	res, err = st.Push(ledger.ID, []Record{duplicate})
	if err != nil {
		t.Fatalf("push duplicate: %v", err)
	}
	if len(res.Accepted) != 1 || len(res.Rejected) != 0 || res.ServerSeq != base+1 {
		t.Fatalf("duplicate should be accepted idempotently without advancing seq: %+v", res)
	}
	recs, _, _, err := st.Pull(ledger.ID, base, 10)
	if err != nil || len(recs) != 1 || recs[0].Rev != 1 || string(recs[0].Data) != `{"amount":1800}` {
		t.Fatalf("duplicate must not overwrite server record: %+v err=%v", recs, err)
	}

	// Same updated_at, larger device_id wins lexicographically.
	tieWin := mustNormalize(t, mustRecord("bills", "bill-1", 2, "2026-12-18T12:00:00.000Z", "dev-b", nil, map[string]any{"amount": 2000}), "dev-b")
	res, err = st.Push(ledger.ID, []Record{tieWin})
	if err != nil {
		t.Fatalf("push tie winner: %v", err)
	}
	if len(res.Accepted) != 1 || res.ServerSeq != base+2 {
		t.Fatalf("larger device_id should win tie: %+v", res)
	}
	// Same timestamp, smaller device_id loses.
	tieLose := mustNormalize(t, mustRecord("bills", "bill-1", 3, "2026-12-18T12:00:00.000Z", "dev-a", nil, map[string]any{"amount": 3000}), "dev-a")
	res, err = st.Push(ledger.ID, []Record{tieLose})
	if err != nil {
		t.Fatalf("push tie loser: %v", err)
	}
	if len(res.Rejected) != 1 || res.Rejected[0].DeviceID != "dev-b" || res.Rejected[0].Rev != 2 {
		t.Fatalf("smaller device_id should lose tie: %+v", res)
	}

	// Newer timestamp wins, including tombstones.
	deleted := "2026-12-18T12:30:00.000Z"
	tombstone := mustNormalize(t, mustRecord("bills", "bill-1", 3, "2026-12-18T12:30:00.000Z", "dev-a", &deleted, map[string]any{}), "dev-a")
	res, err = st.Push(ledger.ID, []Record{tombstone})
	if err != nil {
		t.Fatalf("push tombstone: %v", err)
	}
	if len(res.Accepted) != 1 || res.ServerSeq != base+3 {
		t.Fatalf("newer tombstone should win: %+v", res)
	}
	recs, _, _, err = st.Pull(ledger.ID, base+2, 10)
	if err != nil || len(recs) != 1 {
		t.Fatalf("pull tombstone: %+v err=%v", recs, err)
	}
	if recs[0].DeletedAt == nil || *recs[0].DeletedAt != deleted {
		t.Fatalf("tombstone deleted_at missing: %+v", recs[0])
	}
}

func TestCrossLedgerIsolation(t *testing.T) {
	st := newTestStore(t)
	_, ledgerA := mustAddUser(t, st, "alice", "Alice", "home", "pw-a")
	_, ledgerB := mustAddUser(t, st, "bob", "Bob", "other", "pw-b")

	recA := mustNormalize(t, mustRecord("bills", "same-uuid", 1, "2026-12-18T10:00:00.000Z", "dev-a", nil, map[string]any{"note": "from-home"}), "dev-a")
	if _, err := st.Push(ledgerA.ID, []Record{recA}); err != nil {
		t.Fatalf("push A: %v", err)
	}
	// Same uuid can exist independently in another ledger.
	recB := mustNormalize(t, mustRecord("bills", "same-uuid", 1, "2026-12-18T10:00:00.000Z", "dev-b", nil, map[string]any{"note": "from-other"}), "dev-b")
	if _, err := st.Push(ledgerB.ID, []Record{recB}); err != nil {
		t.Fatalf("push B: %v", err)
	}

	pullA, _, _, err := st.Pull(ledgerA.ID, 0, 100)
	if err != nil {
		t.Fatalf("pull A: %v", err)
	}
	pullB, _, _, err := st.Pull(ledgerB.ID, 0, 100)
	if err != nil {
		t.Fatalf("pull B: %v", err)
	}
	if len(pullA) != 2 || len(pullB) != 2 {
		t.Fatalf("expected 1 member + 1 bill in each ledger, got A=%d B=%d", len(pullA), len(pullB))
	}
	for _, r := range pullA {
		if r.UUID == "same-uuid" && string(r.Data) != `{"note":"from-home"}` {
			t.Fatalf("ledger A saw other ledger data: %s", r.Data)
		}
	}
	for _, r := range pullB {
		if r.UUID == "same-uuid" && string(r.Data) != `{"note":"from-other"}` {
			t.Fatalf("ledger B saw other ledger data: %s", r.Data)
		}
	}
	// A newer push to A must not update B's record.
	newer := mustNormalize(t, mustRecord("bills", "same-uuid", 2, "2026-12-18T11:00:00.000Z", "dev-a", nil, map[string]any{"note": "home-v2"}), "dev-a")
	if _, err := st.Push(ledgerA.ID, []Record{newer}); err != nil {
		t.Fatalf("push A v2: %v", err)
	}
	pullB, _, _, err = st.Pull(ledgerB.ID, 0, 100)
	if err != nil {
		t.Fatalf("pull B again: %v", err)
	}
	for _, r := range pullB {
		if r.UUID == "same-uuid" && string(r.Data) != `{"note":"from-other"}` {
			t.Fatalf("ledger B was modified by ledger A: %s", r.Data)
		}
	}
}

func TestPullPagination(t *testing.T) {
	st := newTestStore(t)
	_, ledger := mustAddUser(t, st, "mia", "Demo", "home", "pw")
	base := ledger.MaxSeq
	for i := 0; i < 7; i++ {
		rec := mustNormalize(t, mustRecord("bills", fmt.Sprintf("bill-%d", i), 1,
			fmt.Sprintf("2026-12-18T10:00:%02d.000Z", i), "dev-a", nil, map[string]any{"i": i}), "dev-a")
		if _, err := st.Push(ledger.ID, []Record{rec}); err != nil {
			t.Fatalf("push %d: %v", i, err)
		}
	}

	var all []PulledRecord
	since := int64(0)
	const pageSize = 3
	pages := 0
	for {
		recs, next, hasMore, err := st.Pull(ledger.ID, since, pageSize)
		if err != nil {
			t.Fatalf("pull page %d: %v", pages, err)
		}
		pages++
		if len(recs) > pageSize {
			t.Fatalf("page exceeds limit: %d", len(recs))
		}
		all = append(all, recs...)
		if hasMore {
			if len(recs) != pageSize {
				t.Fatalf("has_more=true but page size=%d", len(recs))
			}
			if next != recs[len(recs)-1].Seq {
				t.Fatalf("next_since=%d, want last seq %d", next, recs[len(recs)-1].Seq)
			}
		}
		if next < since {
			t.Fatalf("next_since went backwards: %d < %d", next, since)
		}
		since = next
		if !hasMore {
			break
		}
		if pages > 10 {
			t.Fatalf("too many pages")
		}
	}
	// 1 seeded member record + 7 pushed records.
	if len(all) != 8 {
		t.Fatalf("expected 8 records total, got %d", len(all))
	}
	seen := map[int64]bool{}
	for i, r := range all {
		if seen[r.Seq] {
			t.Fatalf("duplicate seq %d", r.Seq)
		}
		seen[r.Seq] = true
		if i > 0 && r.Seq <= all[i-1].Seq {
			t.Fatalf("seq not ascending: %d after %d", r.Seq, all[i-1].Seq)
		}
	}
	// Only the seven new records after base.
	rest, next, hasMore, err := st.Pull(ledger.ID, base, 100)
	if err != nil || len(rest) != 7 || hasMore || next != base+7 {
		t.Fatalf("pull since base: len=%d next=%d hasMore=%v err=%v", len(rest), next, hasMore, err)
	}
	// Empty page returns since unchanged and no more data.
	empty, next, hasMore, err := st.Pull(ledger.ID, next, 100)
	if err != nil || len(empty) != 0 || hasMore || next != base+7 {
		t.Fatalf("empty pull: %+v next=%d hasMore=%v err=%v", empty, next, hasMore, err)
	}
}

func TestConcurrentPushDoesNotLoseSeq(t *testing.T) {
	st := newTestStore(t)
	_, ledger := mustAddUser(t, st, "mia", "Demo", "home", "pw")
	base := ledger.MaxSeq

	const workers = 10
	const perWorker = 5
	var wg sync.WaitGroup
	errCh := make(chan error, workers)
	acceptedCh := make(chan int, workers)
	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func(w int) {
			defer wg.Done()
			totalAccepted := 0
			for i := 0; i < perWorker; i++ {
				uuid := fmt.Sprintf("w%d-bill-%d", w, i)
				rec := mustRecord("bills", uuid, 1, "2026-12-18T10:00:00.000Z",
					fmt.Sprintf("dev-%d", w), nil, map[string]any{"w": w, "i": i})
				if err := normalizeRecord(&rec, "dev"); err != nil {
					errCh <- err
					return
				}
				res, err := st.Push(ledger.ID, []Record{rec})
				if err != nil {
					errCh <- err
					return
				}
				totalAccepted += len(res.Accepted)
			}
			acceptedCh <- totalAccepted
		}(w)
	}
	wg.Wait()
	close(errCh)
	close(acceptedCh)
	for err := range errCh {
		t.Fatalf("concurrent push error: %v", err)
	}
	accepted := 0
	for n := range acceptedCh {
		accepted += n
	}
	if accepted != workers*perWorker {
		t.Fatalf("accepted=%d, want %d", accepted, workers*perWorker)
	}
	recs, next, hasMore, err := st.Pull(ledger.ID, base, 500)
	if err != nil {
		t.Fatalf("pull: %v", err)
	}
	if len(recs) != workers*perWorker || hasMore || next != base+int64(workers*perWorker) {
		t.Fatalf("pull after concurrent pushes: len=%d next=%d hasMore=%v", len(recs), next, hasMore)
	}
	seen := map[int64]bool{}
	for i, r := range recs {
		if seen[r.Seq] {
			t.Fatalf("duplicate seq %d", r.Seq)
		}
		seen[r.Seq] = true
		if i > 0 && r.Seq <= recs[i-1].Seq {
			t.Fatalf("seq not strictly increasing: %d after %d", r.Seq, recs[i-1].Seq)
		}
	}
	l, err := getLedgerByID(st.db, ledger.ID)
	if err != nil {
		t.Fatalf("ledger: %v", err)
	}
	if l.MaxSeq != base+int64(workers*perWorker) {
		t.Fatalf("max_seq=%d, want %d", l.MaxSeq, base+int64(workers*perWorker))
	}
}

func TestTokenIssueLookupRotateRevoke(t *testing.T) {
	st := newTestStore(t)
	user, ledger := mustAddUser(t, st, "mia", "Demo", "home", "pw-123")

	if _, _, _, err := st.Login("mia", "wrong", "phone-a", "Demo 的手机"); !errors.Is(err, ErrInvalidCredentials) {
		t.Fatalf("wrong password should be ErrInvalidCredentials, got %v", err)
	}
	if _, _, _, err := st.Login("nobody", "pw-123", "phone-a", "x"); !errors.Is(err, ErrInvalidCredentials) {
		t.Fatalf("unknown user should be ErrInvalidCredentials, got %v", err)
	}
	token1, u, l, err := st.Login("mia", "pw-123", "phone-a", "Demo 的手机")
	if err != nil {
		t.Fatalf("login: %v", err)
	}
	if u.UUID != user.UUID || l.UUID != ledger.UUID || token1 == "" {
		t.Fatalf("login returned wrong user/ledger: %+v %+v", u, l)
	}
	var tokenHash, storedDeviceID string
	if err := st.db.QueryRow(`SELECT token_hash, device_id FROM devices WHERE device_id = 'phone-a'`).
		Scan(&tokenHash, &storedDeviceID); err != nil {
		t.Fatalf("query device: %v", err)
	}
	if tokenHash == token1 || tokenHash != sha256Hex(token1) {
		t.Fatalf("token stored incorrectly: hash=%s token=%s", tokenHash, token1)
	}

	auth, err := st.LookupToken(token1)
	if err != nil || auth.User.Username != "mia" || auth.Ledger.UUID != ledger.UUID || auth.DeviceID != "phone-a" {
		t.Fatalf("LookupToken: %+v err=%v", auth, err)
	}

	// Logging in again from the same device replaces the old token.
	token2, _, _, err := st.Login("mia", "pw-123", "phone-a", "Demo 的手机")
	if err != nil {
		t.Fatalf("second login: %v", err)
	}
	if _, err := st.LookupToken(token1); !errors.Is(err, ErrUnauthorized) {
		t.Fatalf("old token should be unauthorized after rotation, got %v", err)
	}
	if _, err := st.LookupToken(token2); err != nil {
		t.Fatalf("new token should work: %v", err)
	}

	tokens, err := st.ListTokens("mia")
	if err != nil || len(tokens) != 1 || tokens[0].DeviceID != "phone-a" || tokens[0].DeviceName != "Demo 的手机" {
		t.Fatalf("ListTokens: %+v err=%v", tokens, err)
	}
	if all, err := st.ListTokens(""); err != nil || len(all) != 1 {
		t.Fatalf("ListTokens all: %+v err=%v", all, err)
	}
	found, err := st.RevokeToken(tokens[0].ID)
	if err != nil || !found {
		t.Fatalf("RevokeToken: found=%v err=%v", found, err)
	}
	if _, err := st.LookupToken(token2); !errors.Is(err, ErrUnauthorized) {
		t.Fatalf("revoked token should be unauthorized, got %v", err)
	}
	if found, err := st.RevokeToken(tokens[0].ID); err != nil || found {
		t.Fatalf("revoking again: found=%v err=%v", found, err)
	}
}

func TestRenameUserUpdatesMemberRecordAndSeq(t *testing.T) {
	st := newTestStore(t)
	user, ledger := mustAddUser(t, st, "demo", "Demo", "home", "pw")
	recs, _, _, err := st.Pull(ledger.ID, 0, 10)
	if err != nil || len(recs) != 1 {
		t.Fatalf("initial pull: %+v err=%v", recs, err)
	}
	if recs[0].Table != "members" || recs[0].UUID != user.MemberUUID || recs[0].Seq != 1 {
		t.Fatalf("member record: %+v", recs[0])
	}
	var data map[string]any
	if err := json.Unmarshal(recs[0].Data, &data); err != nil || data["name"] != "Demo" || data["ledger_uuid"] != ledger.UUID {
		t.Fatalf("member data: %s err=%v", recs[0].Data, err)
	}

	updated, l, err := st.RenameUser("demo", "老公")
	if err != nil {
		t.Fatalf("RenameUser: %v", err)
	}
	if updated.Display != "老公" || l.MaxSeq != 2 {
		t.Fatalf("rename result: %+v ledger=%+v", updated, l)
	}
	recs, next, hasMore, err := st.Pull(ledger.ID, 1, 10)
	if err != nil || len(recs) != 1 || hasMore || next != 2 {
		t.Fatalf("pull after rename: %+v next=%d hasMore=%v err=%v", recs, next, hasMore, err)
	}
	r := recs[0]
	if r.Table != "members" || r.UUID != user.MemberUUID || r.Rev != 2 || r.DeviceID != "server" || r.UpdatedAt == "" {
		t.Fatalf("renamed member record: %+v", r)
	}
	data = nil
	if err := json.Unmarshal(r.Data, &data); err != nil || data["name"] != "老公" || data["ledger_uuid"] != ledger.UUID {
		t.Fatalf("renamed member data: %s err=%v", r.Data, err)
	}
	users, err := st.ListUsers()
	if err != nil || len(users) != 1 || users[0].Display != "老公" {
		t.Fatalf("ListUsers after rename: %+v err=%v", users, err)
	}
	if _, _, err := st.RenameUser("nobody", "X"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("rename unknown user should be ErrNotFound, got %v", err)
	}
}

func TestBackupIncludesDBAndBlobs(t *testing.T) {
	st := newTestStore(t)
	ledgerUUID := "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	if err := st.PutBlob(ledgerUUID, []byte("original-bytes"), false); err != nil {
		t.Fatalf("put blob: %v", err)
	}
	if err := st.PutBlob(ledgerUUID, []byte("thumb-bytes"), true); err != nil {
		t.Fatalf("put thumb: %v", err)
	}
	mustAddUser(t, st, "mia", "Demo", "home", "pw")

	dest := t.TempDir() + "/backup"
	stats, err := st.BackupTo(dest)
	if err != nil {
		t.Fatalf("BackupTo: %v", err)
	}
	if stats.BlobFiles != 2 {
		t.Fatalf("backup blob files=%d, want 2", stats.BlobFiles)
	}
	for _, rel := range []string{"blobs/" + ledgerUUID[:2] + "/" + ledgerUUID, "blobs/" + ledgerUUID[:2] + "/" + ledgerUUID + ".thumb"} {
		if _, err := os.Stat(dest + "/" + rel); err != nil {
			t.Fatalf("missing backup blob %s: %v", rel, err)
		}
	}
	backupDB, err := sql.Open("sqlite", stats.DBPath)
	if err != nil {
		t.Fatalf("open backup db: %v", err)
	}
	defer backupDB.Close()
	var users int
	if err := backupDB.QueryRow(`SELECT COUNT(*) FROM users`).Scan(&users); err != nil || users != 1 {
		t.Fatalf("backup db users=%d err=%v", users, err)
	}
}

func TestRequireMountedVolume(t *testing.T) {
	// 非 /Volumes 路径不检查。
	if err := requireMountedVolume(t.TempDir()); err != nil {
		t.Fatalf("temp dir should pass: %v", err)
	}
	// 不存在的卷必须拒绝。
	if err := requireMountedVolume("/Volumes/__no_such_volume__/ledger"); err == nil {
		t.Fatal("missing volume should be rejected")
	}
}

func TestPushMixedBatchRollbackAndRetry(t *testing.T) {
	st := newTestStore(t)
	_, l := mustAddUser(t, st, "demo", "Demo", "home", "pw")
	a := mustRecord("bills", "a", 1, "2026-12-18T12:00:00.000Z", "phone", nil, map[string]any{"amount": 1200})
	newer := a
	newer.UpdatedAt = "2026-12-18T12:01:00.000Z"
	b := a
	b.UUID = "b"
	batch := []Record{a, a, newer, a, b}
	if _, err := st.db.Exec("CREATE TRIGGER fail_cursor BEFORE UPDATE OF max_seq ON ledgers BEGIN SELECT RAISE(ABORT, 'cursor failure'); END"); err != nil {
		t.Fatal(err)
	}
	if _, err := st.Push(l.ID, batch); err == nil {
		t.Fatal("expected cursor failure")
	}
	rows, next, _, err := st.Pull(l.ID, l.MaxSeq, 10)
	if err != nil || len(rows) != 0 || next != l.MaxSeq {
		t.Fatalf("partial push after rollback: %v %d %v", rows, next, err)
	}
	if _, err := st.db.Exec("DROP TRIGGER fail_cursor"); err != nil {
		t.Fatal(err)
	}
	res, err := st.Push(l.ID, batch)
	if err != nil || len(res.Accepted) != 4 || len(res.Rejected) != 1 || res.Rejected[0].UpdatedAt != newer.UpdatedAt || res.ServerSeq != l.MaxSeq+3 {
		t.Fatalf("retry: %+v %v", res, err)
	}
	rows, next, _, err = st.Pull(l.ID, l.MaxSeq, 10)
	if err != nil || len(rows) != 2 || rows[0].UUID != "a" || rows[0].Seq != l.MaxSeq+2 || rows[1].UUID != "b" || next != res.ServerSeq {
		t.Fatalf("unexpected rows: %v %d %v", rows, next, err)
	}
}
