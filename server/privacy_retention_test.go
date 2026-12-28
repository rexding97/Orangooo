package main

import (
	"bytes"
	"crypto/sha256"
	"database/sql"
	"fmt"
	"io"
	"log"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// 仅使用 newTestHTTPServer 的临时库。模拟注销时图片所在目录短暂只读。
func TestPrivacyRetentionAfterDeleteError(t *testing.T) {
	st, srv, logs := newTestHTTPServer(t)
	c := accountClient{t, srv}
	_, solo := mustAddUser(t, st, "demo", "Demo", "solo", "pass1234")
	data := []byte("synthetic-photo")
	sha := fmt.Sprintf("%x", sha256.Sum256(data))
	if err := st.PutBlobForLedger(solo.ID, sha, data, false); err != nil {
		t.Fatal(err)
	}
	token := c.login("demo", "pass1234", "phone")
	path := st.blobPath(sha, false)
	dir := filepath.Dir(path)
	info, err := os.Stat(dir)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(dir, 0500); err != nil {
		t.Fatal(err)
	}
	defer os.Chmod(dir, info.Mode().Perm())
	c.want(200, "", "/v1/account/delete", token, DeleteAccountRequest{"pass1234"})
	if err := os.Chmod(dir, info.Mode().Perm()); err != nil {
		t.Fatal(err)
	}
	t.Log(logs.String())
	if _, err := os.Stat(path); os.IsNotExist(err) {
		t.Skip("未能注入只读故障，检查运行用户权限")
	} else if err != nil {
		t.Fatal(err)
	}
	out := t.TempDir()
	if _, err := st.BackupTo(out); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(out, "blobs", sha[:2], sha)); err == nil {
		t.Error("已注销独享账本的图片仍被写进下一次备份")
	} else if !os.IsNotExist(err) {
		t.Fatal(err)
	}
}

// 将文件临时换成非空目录，管理员权限运行测试时也能稳定模拟删除失败。
func blockBlobRemoval(t *testing.T, path string) func() {
	t.Helper()
	hold := filepath.Join(t.TempDir(), "hold")
	restoreOK(t, os.Rename(path, hold))
	restoreOK(t, os.Mkdir(path, 0700))
	blocker := filepath.Join(path, "block")
	restoreOK(t, os.WriteFile(blocker, []byte("occupied"), 0600))
	return func() {
		restoreOK(t, os.Remove(blocker))
		restoreOK(t, os.Remove(path))
		restoreOK(t, os.Rename(hold, path))
	}
}

func pendingCount(t *testing.T, st *Store) int {
	t.Helper()
	var count int
	restoreOK(t, st.db.QueryRow("SELECT count(*) FROM pending_blob_deletions").Scan(&count))
	return count
}

func TestBlobDeletionRetriesAfterRestart(t *testing.T) {
	st := newTestStore(t)
	u, l := mustAddUser(t, st, "demo", "Demo", "solo", "pass1234")
	sha := strings.Repeat("a", 64)
	for _, thumb := range []bool{false, true} {
		restoreOK(t, st.PutBlobForLedger(l.ID, sha, []byte("synthetic"), thumb))
	}
	path := st.blobPath(sha, true)
	release := blockBlobRemoval(t, path)
	result, err := st.DeleteAccount(u.ID)
	restoreOK(t, err)
	if result.ImageErrors != 1 || pendingCount(t, st) != 1 {
		t.Fatalf("unexpected result %+v", result)
	}
	if _, err := os.Stat(st.blobPath(sha, false)); !os.IsNotExist(err) {
		t.Fatal("original not deleted")
	}
	restoreOK(t, st.Close())
	restarted, err := openStore(st.dataDir)
	restoreOK(t, err)
	defer restarted.Close()
	var logs bytes.Buffer
	stop := restarted.startBlobCleanup(log.New(&logs, "", 0), 10*time.Millisecond)
	release()
	deadline := time.Now().Add(3 * time.Second)
	for pendingCount(t, restarted) != 0 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	stop()
	if pendingCount(t, restarted) != 0 || !strings.Contains(logs.String(), "image_errors=1") || !strings.Contains(logs.String(), "images=1") {
		t.Fatal(logs.String())
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatal("thumbnail survived retry")
	}
}

func TestBlobDeletionIsAtomicWithAccount(t *testing.T) {
	st := newTestStore(t)
	u, l := mustAddUser(t, st, "demo", "Demo", "solo", "pass1234")
	sha := strings.Repeat("a", 64)
	restoreOK(t, st.PutBlobForLedger(l.ID, sha, []byte("sample"), false))
	_, err := st.db.Exec("CREATE TRIGGER fail_job BEFORE INSERT ON pending_blob_deletions BEGIN SELECT RAISE(ABORT,'stop'); END")
	restoreOK(t, err)
	if _, err = st.DeleteAccount(u.ID); err == nil {
		t.Fatal("account deleted without durable job")
	}
	if !st.HasLedgerBlob(l.ID, sha) || pendingCount(t, st) != 0 {
		t.Fatal("database was not rolled back")
	}
	if _, err := os.Stat(st.blobPath(sha, false)); err != nil {
		t.Fatal(err)
	}
}

func TestBlobDeletionBackupAndRestore(t *testing.T) {
	for _, old := range []bool{true, false} {
		t.Run(fmt.Sprintf("legacy=%v", old), func(t *testing.T) {
			st := newTestStore(t)
			u, l := mustAddUser(t, st, "demo", "Demo", "solo", "pass1234")
			sha := strings.Repeat("b", 64)
			for _, thumb := range []bool{false, true} {
				restoreOK(t, st.PutBlobForLedger(l.ID, sha, []byte("synthetic"), thumb))
			}
			path := st.blobPath(sha, false)
			release := blockBlobRemoval(t, path)
			_, err := st.DeleteAccount(u.ID)
			restoreOK(t, err)
			release()
			restoreOK(t, st.PutBlob(sha, []byte("thumb"), true))
			if st.CanAccessBlob(123, sha) {
				t.Fatal("pending image treated as legacy icon")
			}
			backup := t.TempDir()
			restoreOK(t, cmdBackup([]string{backup}, st.dataDir))
			if pendingCount(t, st) != 1 {
				t.Fatal("backup consumed live task")
			}
			for _, ext := range []string{"", ".thumb"} {
				if _, err := os.Stat(path + ext); err != nil {
					t.Fatal("backup deleted live image", err)
				}
				if _, err := os.Stat(filepath.Join(backup, "blobs", "bb", sha+ext)); !os.IsNotExist(err) {
					t.Fatal("backup copied pending image")
				}
			}
			restoreOK(t, st.Close())
			if old {
				// 模拟旧备份遇到新版活库的残图。
				downgradeTestDB(t, backup)
			} else {
				// 模拟目标没有任务，待清理信息仅在快照中。
				downgradeTestDB(t, st.dataDir)
			}
			// 快照里即便混入残图也不能发布。
			restoreOK(t, os.MkdirAll(filepath.Join(backup, "blobs", "bb"), 0700))
			restoreOK(t, os.WriteFile(filepath.Join(backup, "blobs", "bb", sha), []byte("leftover"), 0600))
			restoreOK(t, cmdRestore([]string{backup, "--force"}, st.dataDir))
			for _, ext := range []string{"", ".thumb"} {
				if _, err := os.Stat(path + ext); !os.IsNotExist(err) {
					t.Fatal("restore reintroduced pending image", ext)
				}
			}
			restored, err := openStore(st.dataDir)
			restoreOK(t, err)
			defer restored.Close()
			stop := restored.startBlobCleanup(log.New(io.Discard, "", 0), time.Hour)
			stop()
			if pendingCount(t, restored) != 0 {
				t.Fatal("startup did not finish missing-file task")
			}
		})
	}
}

func downgradeTestDB(t *testing.T, dir string) {
	t.Helper()
	db, err := sql.Open("sqlite", filepath.Join(dir, "ledger.db"))
	restoreOK(t, err)
	_, err = db.Exec("DROP TABLE pending_blob_deletions; DELETE FROM schema_migrations WHERE version=10")
	restoreOK(t, err)
	restoreOK(t, db.Close())
}

func TestBlobDeletionProtectsNewReferences(t *testing.T) {
	st := newTestStore(t)
	u, l := mustAddUser(t, st, "demo", "Demo", "solo", "pass1234")
	_, other := mustAddUser(t, st, "other", "Other", "shared", "pass1234")
	icon, photo := strings.Repeat("d", 64), strings.Repeat("e", 64)
	for _, sha := range []string{icon, photo} {
		restoreOK(t, st.PutBlobForLedger(l.ID, sha, []byte("synthetic"), false))
	}
	release1 := blockBlobRemoval(t, st.blobPath(icon, false))
	release2 := blockBlobRemoval(t, st.blobPath(photo, false))
	_, err := st.DeleteAccount(u.ID)
	restoreOK(t, err)
	release1()
	release2()
	_, err = st.Push(other.ID, []Record{mustRecord("categories", newUUID(), 1, nowISO(), "device", nil, map[string]any{"name": "水果", "icon_ref": "media/icons/" + icon + ".png"})})
	restoreOK(t, err)
	separate, err := openStore(st.dataDir)
	restoreOK(t, err)
	defer separate.Close()
	restoreOK(t, separate.PutBlobForLedger(other.ID, photo, []byte("synthetic"), false))
	stats, err := st.BackupTo(t.TempDir())
	restoreOK(t, err)
	if stats.BlobFiles != 2 {
		t.Fatalf("protected backup images=%d", stats.BlobFiles)
	}
	removed, failed, err := st.cleanupBlobs(nil)
	restoreOK(t, err)
	if removed+failed != 0 || pendingCount(t, st) != 0 {
		t.Fatal("lost new references")
	}
	for _, sha := range []string{icon, photo} {
		if _, err := os.Stat(st.blobPath(sha, false)); err != nil {
			t.Fatal(err)
		}
	}
	if err := separate.PutBlobForLedger(l.ID, strings.Repeat("f", 64), []byte("late"), false); err == nil {
		t.Fatal("late upload for deleted ledger accepted")
	}
	if _, err := os.Stat(st.blobPath(strings.Repeat("f", 64), false)); !os.IsNotExist(err) {
		t.Fatal("late upload left orphan file")
	}
}

func TestBlobDeletionConcurrentUpload(t *testing.T) {
	st := newTestStore(t)
	_, other := mustAddUser(t, st, "other", "Other", "home", "pass1234")
	separate, err := openStore(st.dataDir)
	restoreOK(t, err)
	defer separate.Close()
	for i := 0; i < 12; i++ {
		sha := fmt.Sprintf("%064x", i)
		restoreOK(t, st.PutBlob(sha, []byte("original"), false))
		_, err := st.db.Exec("INSERT INTO pending_blob_deletions VALUES (?)", sha)
		restoreOK(t, err)
		done := make(chan error, 1)
		go func() { done <- separate.PutBlobForLedger(other.ID, sha, []byte("original"), false) }()
		_, _, err = st.cleanupBlobs(nil)
		restoreOK(t, err)
		restoreOK(t, <-done)
		if !st.HasLedgerBlob(other.ID, sha) || pendingCount(t, st) != 0 {
			t.Fatal("upload association lost")
		}
		if _, err := st.BlobStat(sha, false); err != nil {
			t.Fatal(err)
		}
	}
}

func TestBlobDeletionUpgradeFromV9(t *testing.T) {
	st := newTestStore(t)
	_, ledger := mustAddUser(t, st, "legacy", "Legacy", "home", "pass1234")
	sha := strings.Repeat("c", 64)
	restoreOK(t, st.PutBlobForLedger(ledger.ID, sha, []byte("sample"), false))
	restoreOK(t, st.Close())
	downgradeTestDB(t, st.dataDir)
	backup := t.TempDir()
	restoreOK(t, cmdBackup([]string{backup}, st.dataDir))
	db, err := sql.Open("sqlite", st.dbPath)
	restoreOK(t, err)
	var version int
	restoreOK(t, db.QueryRow("SELECT max(version) FROM schema_migrations").Scan(&version))
	restoreOK(t, db.Close())
	if version != 9 {
		t.Fatalf("backup migrated live database to %d", version)
	}
	for _, dir := range []string{st.dataDir, backup} {
		upgraded, err := openStore(dir)
		restoreOK(t, err)
		if pendingCount(t, upgraded) != 0 || !upgraded.HasLedgerBlob(ledger.ID, sha) {
			t.Fatal("migration changed blob ownership")
		}
		if _, err := upgraded.BlobStat(sha, false); err != nil {
			t.Fatal(err)
		}
		restoreOK(t, upgraded.Close())
	}
}
