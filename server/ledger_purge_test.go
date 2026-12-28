package main

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"testing"
	"time"
)

// 删掉的账本保留 14 天，到期连同独享图片彻底清除，不影响别的账本。
func TestPurgeDeletedLedgers(t *testing.T) {
	st := newTestStore(t)
	user, home := mustAddUser(t, st, "orange", "橙子", "home", "example-password")
	put := func(ledger int64, text string) string {
		t.Helper()
		sha := fmt.Sprintf("%x", sha256.Sum256([]byte(text)))
		restoreOK(t, st.PutBlobForLedger(ledger, sha, []byte(text), false))
		return sha
	}
	remove := func(name string) (LedgerSession, string) {
		t.Helper()
		session, err := st.CreateLedger(user, name)
		restoreOK(t, err)
		sha := put(session.Ledger.ID, name)
		put(session.Ledger.ID, "共用的图")
		_, err = st.Push(session.Ledger.ID, []Record{mustRecord("bills", newUUID(), 1, nowISO(), "d", nil, map[string]any{"note": name})})
		restoreOK(t, err)
		back, err := st.SwitchLedger(user, home.UUID)
		restoreOK(t, err)
		user = back.User
		restoreOK(t, st.DeleteLedger(user, session.Ledger.UUID))
		return session, sha
	}
	shared := put(home.ID, "共用的图")
	old, oldImage := remove("旅行")
	recent, recentImage := remove("装修")
	now := time.Now()
	at := func(d time.Duration) string { return now.Add(d).UTC().Format(isoMillisLayout) }
	exec := func(q string, args ...any) {
		t.Helper()
		_, err := st.db.Exec(q, args...)
		restoreOK(t, err)
	}
	exec("UPDATE ledgers SET deleted_at=? WHERE id=?", at(-deletedLedgerRetention), old.Ledger.ID)
	exec("UPDATE ledgers SET deleted_at=? WHERE id=?", at(-deletedLedgerRetention+time.Hour), recent.Ledger.ID)

	purge := func(want int) {
		t.Helper()
		n, err := st.purgeDeletedLedgers(now)
		restoreOK(t, err)
		if n != want {
			t.Fatalf("清除 %d 本，应为 %d", n, want)
		}
	}
	// 刚升级时，以前删的账本也从头算 14 天。
	purge(0)
	exec("UPDATE schema_migrations SET applied_at=? WHERE version=10", at(-30*24*time.Hour))
	// 只有服务进程会清理，清除账本和删图片在同一轮完成。
	st.startBlobCleanup(log.New(io.Discard, "", 0), time.Hour)()

	count := func(q string, id int64) (n int) {
		t.Helper()
		restoreOK(t, st.db.QueryRow(q, id).Scan(&n))
		return n
	}
	for _, table := range []string{"records", "ledger_blobs", "ledger_past_members"} {
		if n := count("SELECT count(*) FROM "+table+" WHERE ledger_id=?", old.Ledger.ID); n != 0 {
			t.Errorf("%s 还剩 %d 行", table, n)
		}
	}
	if count("SELECT count(*) FROM ledgers WHERE id=?", old.Ledger.ID) != 0 ||
		count("SELECT count(*) FROM records WHERE ledger_id=?", recent.Ledger.ID) == 0 {
		t.Error("应只清除到期的账本")
	}
	if _, err := os.Stat(st.blobPath(oldImage, false)); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("到期账本的图片还在: %v", err)
	}
	for _, sha := range []string{recentImage, shared} {
		if _, err := os.Stat(st.blobPath(sha, false)); err != nil {
			t.Errorf("误删图片: %v", err)
		}
	}
	purge(0)
}
