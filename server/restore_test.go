package main

import (
	"crypto/sha256"
	"database/sql"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func restoreOK(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func TestBackupRejectsReuse(t *testing.T) {
	st := newTestStore(t)
	dest := t.TempDir()
	_, err := st.BackupTo(dest)
	restoreOK(t, err)
	mustAddUser(t, st, "orange", "橙子", "home", "example-password")
	if _, err := st.BackupTo(dest); err == nil {
		t.Error("overwrote previous snapshot")
	}
	db, err := sql.Open("sqlite", filepath.Join(dest, "ledger.db"))
	restoreOK(t, err)
	defer db.Close()
	var users int
	restoreOK(t, db.QueryRow("SELECT COUNT(*) FROM users").Scan(&users))
	if users != 0 {
		t.Fatalf("previous backup changed: %d users", users)
	}
}

func TestBackupCommandRelativePaths(t *testing.T) {
	t.Chdir(t.TempDir())
	st, err := openStore("live")
	restoreOK(t, err)
	restoreOK(t, st.Close())
	restoreOK(t, cmdBackup([]string{"snapshot"}, "live"))
	restoreOK(t, validateSnapshot(filepath.Join("snapshot", "ledger.db")))
	restoreOK(t, os.Symlink("live", "alias"))
	for _, dest := range []string{"live", "live/inside", "alias/inside", "."} {
		if err := cmdBackup([]string{dest}, "live"); err == nil || !strings.Contains(err.Error(), "must be separate") {
			t.Errorf("overlap check for %s: %v", dest, err)
		}
	}
}

func TestBackupCommandRequiresExistingStore(t *testing.T) {
	for _, name := range []string{"missing", "empty", "unrelated"} {
		t.Run(name, func(t *testing.T) {
			src, dest := t.TempDir(), t.TempDir()
			path := filepath.Join(src, "ledger.db")
			switch name {
			case "empty":
				restoreOK(t, os.WriteFile(path, nil, 0600))
			case "unrelated":
				db, err := sql.Open("sqlite", path)
				restoreOK(t, err)
				_, err = db.Exec("CREATE TABLE unrelated(id INTEGER)")
				restoreOK(t, err)
				restoreOK(t, db.Close())
			}
			if err := cmdBackup([]string{dest}, src); err == nil {
				t.Error("invalid data directory accepted")
			}
			for _, file := range []string{filepath.Join(src, "blobs"), filepath.Join(dest, "ledger.db")} {
				if _, err := os.Stat(file); !errors.Is(err, os.ErrNotExist) {
					t.Errorf("unexpected entry %s: %v", file, err)
				}
			}
		})
	}
}

func TestBackupDoesNotPublishIncompleteSnapshot(t *testing.T) {
	st := newTestStore(t)
	_, ledger := mustAddUser(t, st, "orange", "橙子", "home", "example-password")
	sha := strings.Repeat("a", 64)
	restoreOK(t, st.PutBlobForLedger(ledger.ID, sha, []byte("photo"), false))
	restoreOK(t, os.Remove(st.blobPath(sha, false)))
	dest := t.TempDir()
	if _, err := st.BackupTo(dest); err == nil {
		t.Error("reported success for missing photo")
	}
	if _, err := os.Stat(filepath.Join(dest, "ledger.db")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("incomplete snapshot published: %v", err)
	}
}

// 每日备份和注销可能同时发生。不能因为图片刚被清理就丢掉当天的备份。
func TestBackupDuringAccountDeletion(t *testing.T) {
	st := newTestStore(t)
	var leaving []int64
	for u := range 4 {
		name := fmt.Sprintf("demo%d", u)
		user, ledger := mustAddUser(t, st, name, name, name, "example-password")
		for i := range 80 {
			data := []byte(fmt.Sprintf("photo-%d-%d", u, i))
			restoreOK(t, st.PutBlobForLedger(ledger.ID, fmt.Sprintf("%x", sha256.Sum256(data)), data, false))
		}
		if u > 0 {
			leaving = append(leaving, user.ID)
		}
	}
	done := make(chan error, 1)
	go func() {
		var err error
		for _, id := range leaving {
			_, e := st.DeleteAccount(id)
			err = errors.Join(err, e)
		}
		done <- err
	}()
	dest := filepath.Join(t.TempDir(), "snap")
	err := cmdBackup([]string{dest}, st.dataDir)
	restoreOK(t, <-done)
	restoreOK(t, err)
	restoreOK(t, restoreSnapshot(dest, t.TempDir(), false))
}

func TestRestoreRejectsUnexpectedBlobRoot(t *testing.T) {
	st := newTestStore(t)
	src, target := t.TempDir(), t.TempDir()
	_, err := st.BackupTo(src)
	restoreOK(t, err)
	path := filepath.Join(target, "blobs")
	restoreOK(t, os.WriteFile(path, []byte("keep"), 0600))
	if err := restoreSnapshot(src, target, true); err == nil {
		t.Error("unexpected target entry replaced")
	}
	got, err := os.ReadFile(path)
	restoreOK(t, err)
	if string(got) != "keep" {
		t.Fatal("lost unexpected file")
	}
}

func TestRestoreKeepsAllSnapshots(t *testing.T) {
	st := newTestStore(t)
	_, ledger := mustAddUser(t, st, "orange", "橙子", "home", "example-password")
	sha := strings.Repeat("b", 64)
	restoreOK(t, st.PutBlobForLedger(ledger.ID, sha, []byte("original"), false))
	old, recent := t.TempDir(), t.TempDir()
	for _, entry := range []struct{ dir, thumb string }{{old, "old-thumb"}, {recent, "new-thumb"}} {
		restoreOK(t, st.PutBlobForLedger(ledger.ID, sha, []byte(entry.thumb), true))
		_, err := st.BackupTo(entry.dir)
		restoreOK(t, err)
	}
	restoreOK(t, st.Close())
	restoreOK(t, cmdRestore([]string{old, "--force"}, st.dataDir))
	for _, dir := range []string{st.dataDir, old, recent} {
		for _, ext := range []string{"", ".thumb"} {
			want := "original"
			if ext != "" {
				want = "old-thumb"
				if dir == recent {
					want = "new-thumb"
				}
			}
			got, err := os.ReadFile(filepath.Join(dir, "blobs", "bb", sha+ext))
			restoreOK(t, err)
			if string(got) != want {
				t.Errorf("%s: got %q, want %q", dir, got, want)
			}
		}
	}
}

func TestRestoreRejectsBrokenSnapshotBeforeSwitch(t *testing.T) {
	st := newTestStore(t)
	_, ledger := mustAddUser(t, st, "orange", "橙子", "home", "example-password")
	sha := strings.Repeat("a", 64)
	restoreOK(t, st.PutBlobForLedger(ledger.ID, sha, []byte("photo"), false))
	backup := t.TempDir()
	_, err := st.BackupTo(backup)
	restoreOK(t, err)
	mustAddUser(t, st, "second", "团子", "home", "example-password")
	restoreOK(t, st.PutBlobForLedger(ledger.ID, sha, []byte("new"), false))
	epoch := st.Epoch()
	restoreOK(t, st.Close())
	for _, tc := range []struct{ name, stmt string }{
		{"empty", ""}, {"unrelated", "CREATE TABLE unrelated(id INTEGER)"}, {"missing-image", ""}, {"missing-dir", ""},
		{"future", "INSERT INTO schema_migrations VALUES (99,'future')"},
		{"bad-schema", "DROP TABLE records"},
		{"epoch", "CREATE TRIGGER fail_epoch BEFORE UPDATE ON server_meta BEGIN SELECT RAISE(ABORT,'stop'); END"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			src := t.TempDir()
			restoreOK(t, os.CopyFS(src, os.DirFS(backup)))
			file := filepath.Join(src, "ledger.db")
			switch tc.name {
			case "empty", "unrelated":
				restoreOK(t, os.Truncate(file, 0))
			case "missing-image":
				restoreOK(t, os.Remove(filepath.Join(src, "blobs", "aa", sha)))
			case "missing-dir":
				restoreOK(t, os.Rename(filepath.Join(src, "blobs"), filepath.Join(src, "away")))
			}
			if tc.stmt != "" {
				db, err := sql.Open("sqlite", file)
				restoreOK(t, err)
				_, err = db.Exec(tc.stmt)
				restoreOK(t, err)
				restoreOK(t, db.Close())
			}
			if err := cmdRestore([]string{src, "--force"}, st.dataDir); err == nil {
				t.Fatal("unexpected success")
			}
			live, err := openStore(st.dataDir)
			restoreOK(t, err)
			defer live.Close()
			var n int
			restoreOK(t, live.db.QueryRow("SELECT COUNT(*) FROM users").Scan(&n))
			data, err := os.ReadFile(live.blobPath(sha, false))
			restoreOK(t, err)
			if n != 2 || live.Epoch() != epoch || string(data) != "new" {
				t.Fatalf("live changed: users=%d image=%q epoch=%s", n, data, live.Epoch())
			}
		})
	}
}

func TestRestoreRollsBackSwitchError(t *testing.T) {
	live := t.TempDir()
	stage, err := os.MkdirTemp(live, ".stage-")
	restoreOK(t, err)
	for _, name := range []string{"ledger.db", "ledger.db-wal", "ledger.db-shm", "ledger.db-journal", "blobs"} {
		restoreOK(t, os.WriteFile(filepath.Join(live, name), []byte(name), 0600))
	}
	restoreOK(t, os.WriteFile(filepath.Join(stage, "blobs"), []byte("replacement"), 0600))
	// 缺少暂存数据库，最后一次重命名失败，前面移走的文件均应放回。
	if err := activateRestore(live, stage); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("activation err=%v", err)
	}
	for _, name := range []string{"ledger.db", "ledger.db-wal", "ledger.db-shm", "ledger.db-journal", "blobs"} {
		data, err := os.ReadFile(filepath.Join(live, name))
		restoreOK(t, err)
		if string(data) != name {
			t.Fatalf("lost %s", name)
		}
	}
}

func TestRestoreMigratesPriorVersionWithoutChangingSource(t *testing.T) {
	st := newTestStore(t)
	src := t.TempDir()
	_, err := st.BackupTo(src)
	restoreOK(t, err)
	db, err := sql.Open("sqlite", filepath.Join(src, "ledger.db"))
	restoreOK(t, err)
	_, err = db.Exec("DROP TABLE pending_blob_deletions; DROP TABLE server_meta; DELETE FROM schema_migrations WHERE version>=9")
	restoreOK(t, err)
	restoreOK(t, db.Close())
	live := t.TempDir()
	restoreOK(t, cmdRestore([]string{src}, live))
	got, err := openStore(live)
	restoreOK(t, err)
	defer got.Close()
	if got.Epoch() == "" {
		t.Fatal("no epoch after migration")
	}
	db, err = sql.Open("sqlite", filepath.Join(src, "ledger.db"))
	restoreOK(t, err)
	defer db.Close()
	var version int
	restoreOK(t, db.QueryRow("SELECT max(version) FROM schema_migrations").Scan(&version))
	if version != 8 {
		t.Fatalf("source migrated to %d", version)
	}
}

func TestIncompleteRestoreCannotInitializeEmptyStore(t *testing.T) {
	dir := t.TempDir()
	restoreOK(t, os.Mkdir(filepath.Join(dir, restorePrevious), 0700))
	if st, err := openStore(dir); err == nil {
		st.Close()
		t.Fatal("opened partially activated store")
	}
	if _, err := os.Stat(filepath.Join(dir, "ledger.db")); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("unexpected ledger.db: %v", err)
	}
}
