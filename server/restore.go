package main

import (
	"database/sql"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"strings"
)

// 只切换数据目录中的数据库、SQLite 辅助文件和 blobs，兼容挂载点部署。
const restorePrevious = ".restore-previous"

func separateSnapshotDirs(a, b string) bool {
	for _, pair := range [][2]string{{a, b}, {b, a}} {
		rel, err := filepath.Rel(pair[0], pair[1])
		if err != nil || filepath.IsLocal(rel) {
			return false
		}
	}
	return true
}

func checkRestoreState(dir string) error {
	path := filepath.Join(dir, restorePrevious)
	if _, err := os.Lstat(path); !errors.Is(err, os.ErrNotExist) {
		if err != nil {
			return err
		}
		return fmt.Errorf("unfinished restore: inspect %s before starting ledgerd", path)
	}
	return nil
}

func restoreSnapshot(src, live string, force bool) error {
	src, err := filepath.Abs(src)
	if err != nil {
		return err
	}
	live, err = filepath.Abs(live)
	if err != nil {
		return err
	}
	if err := requireMountedVolume(live); err != nil {
		return err
	}
	src, err = filepath.EvalSymlinks(src)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(live, 0755); err != nil {
		return err
	}
	live, err = filepath.EvalSymlinks(live)
	if err != nil {
		return err
	}
	if !separateSnapshotDirs(src, live) {
		return errors.New("backup and data directories must be separate")
	}
	if err := checkRestoreState(live); err != nil {
		return err
	}
	dbPath := filepath.Join(live, "ledger.db")
	for _, suffix := range []string{"", "-wal", "-shm", "-journal"} {
		info, err := os.Lstat(dbPath + suffix)
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil {
			return err
		}
		if !info.Mode().IsRegular() {
			return fmt.Errorf("unexpected target entry: %s", dbPath+suffix)
		}
		if !force {
			return errors.New("target data directory already has SQLite files; stop ledgerd first and pass --force to overwrite")
		}
	}
	stage, err := os.MkdirTemp(live, ".restore-stage-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(stage)
	dbFile := filepath.Join(src, "ledger.db")
	for _, suffix := range []string{"-wal", "-journal"} {
		info, err := os.Lstat(dbFile + suffix)
		if err == nil && info.Size() != 0 {
			return fmt.Errorf("backup has pending SQLite sidecar %s", suffix)
		}
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
	}
	if err := copySnapshotFile(dbFile, filepath.Join(stage, "ledger.db"), 0600); err != nil {
		return fmt.Errorf("copy backup database: %w", err)
	}
	if err := prepareRestore(stage, src, live); err != nil {
		return err
	}
	// 只激活主文件，必须先确认迁移和代号写入已随最后一个连接关闭而完成检查点。
	if info, err := os.Stat(filepath.Join(stage, "ledger.db-wal")); err == nil && info.Size() != 0 {
		return errors.New("staged database still has pending WAL data")
	} else if err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	if err := activateRestore(live, stage); err != nil {
		return fmt.Errorf("activate restored database: %w", err)
	}
	fmt.Printf("restore complete: %s\n", dbPath)
	return nil
}

func readOnlyDatabase(path string) (*sql.DB, error) {
	abs, err := filepath.Abs(path)
	if err != nil {
		return nil, err
	}
	uri := url.URL{Scheme: "file", Path: filepath.ToSlash(abs), RawQuery: "mode=ro"}
	return sql.Open("sqlite", uri.String())
}

func validateSnapshot(path string) error {
	db, err := readOnlyDatabase(path)
	if err != nil {
		return err
	}
	defer db.Close()
	var integrity string
	if err := db.QueryRow("PRAGMA integrity_check").Scan(&integrity); err != nil {
		return err
	}
	if integrity != "ok" {
		return fmt.Errorf("backup database integrity check failed: %s", integrity)
	}
	// 在 openStore 自动建表前识别 ledgerd 的基础结构。允许没有用户的有效库。
	for _, query := range []string{
		"SELECT id,uuid,name,max_seq,created_at FROM ledgers LIMIT 0",
		"SELECT id,uuid,username,display,password_hash,member_uuid,ledger_id,created_at FROM users LIMIT 0",
		"SELECT id,token_hash,user_id,device_id,name,created_at,last_seen FROM devices LIMIT 0",
		"SELECT ledger_id,table_name,uuid,rev,updated_at,device_id,deleted_at,data_json,seq FROM records LIMIT 0",
		"SELECT ledger_id,user_id,member_uuid,role,joined_at FROM ledger_members LIMIT 0",
		"SELECT code,ledger_id,created_by,created_at FROM ledger_invites LIMIT 0",
	} {
		rows, err := db.Query(query)
		if err != nil {
			return fmt.Errorf("invalid ledgerd backup: %w", err)
		}
		if err := rows.Close(); err != nil {
			return err
		}
	}
	var n, min, max int
	if err := db.QueryRow("SELECT count(*),min(version),max(version) FROM schema_migrations").Scan(&n, &min, &max); err != nil {
		return fmt.Errorf("backup migration history: %w", err)
	}
	if min != 1 || n != max || max > 10 {
		return fmt.Errorf("unsupported backup migration history (%d..%d, %d entries)", min, max, n)
	}
	return nil
}

func prepareRestore(stage, src, live string) (err error) {
	if err := validateSnapshot(filepath.Join(stage, "ledger.db")); err != nil {
		return err
	}
	st, err := openStore(stage)
	if err != nil {
		return fmt.Errorf("migrate staged backup: %w", err)
	}
	defer func() { err = errors.Join(err, st.Close()) }()
	// 迁移表声称已升级的库也可能缺表或缺列，不能等用户登录时才发现。
	for _, query := range []string{
		"SELECT deleted_at,deleted_by FROM ledgers LIMIT 0",
		"SELECT tier FROM users LIMIT 0",
		"SELECT expires_at FROM ledger_invites LIMIT 0",
		"SELECT ledger_id,user_id FROM ledger_past_members LIMIT 0",
		"SELECT ledger_id,sha256,created_at,size FROM ledger_blobs LIMIT 0",
		"SELECT sha256 FROM pending_blob_deletions LIMIT 0",
		"SELECT day,scope,tokens FROM ai_usage LIMIT 0",
		"SELECT code,max_uses,used,tier,note,created_at,expires_at FROM register_invites LIMIT 0",
		"SELECT device,used,first_day FROM trial_devices LIMIT 0",
	} {
		rows, err := st.db.Query(query)
		if err != nil {
			return fmt.Errorf("incomplete ledgerd schema: %w", err)
		}
		if err := rows.Close(); err != nil {
			return err
		}
	}
	var broken int
	if err := st.db.QueryRow("SELECT count(*) FROM pragma_foreign_key_check").Scan(&broken); err != nil {
		return err
	}
	if broken != 0 {
		return fmt.Errorf("backup has %d invalid references", broken)
	}
	before := st.Epoch()
	if before == "" {
		return errors.New("backup missing epoch")
	}
	if err := st.NewEpoch(); err != nil {
		return fmt.Errorf("mark database as restored: %w", err)
	}
	if after := st.Epoch(); after == "" || after == before {
		return errors.New("restore epoch unchanged")
	}
	// 两边都可能有注销后未删掉的文件。旧版快照没有任务表，不能从合并的旧目录带回残图。
	excluded, err := livePendingBlobs(filepath.Join(live, "ledger.db"))
	if err != nil {
		return fmt.Errorf("read target pending blob deletions: %w", err)
	}
	pending, err := pendingBlobs(st.db)
	if err != nil {
		return err
	}
	for sha := range pending {
		excluded[sha] = true
	}
	// 备份自带的正常引用优先，不误伤已经复用同一张图的账本。
	if err := excluded.protectReferences(st.db); err != nil {
		return err
	}
	if err := copyRestoreBlobs(src, stage, false, excluded); err != nil {
		return fmt.Errorf("copy backup blobs: %w", err)
	}
	// 仅在备份独立通过校验之后合并，避免旧文件掩盖缺图。
	if err := st.verifySnapshotBlobs(); err != nil {
		return err
	}
	return copyRestoreBlobs(live, stage, true, excluded)
}

func (st *Store) verifySnapshotBlobs() error {
	rows, err := st.db.Query("SELECT sha256, MIN(size) FROM ledger_blobs GROUP BY sha256")
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var sha string
		var expected int64
		if err := rows.Scan(&sha, &expected); err != nil {
			return err
		}
		sha, err = normalizeSHA(sha)
		if err != nil {
			return err
		}
		var total int64
		for _, thumb := range []bool{false, true} {
			info, err := st.BlobStat(sha, thumb)
			if errors.Is(err, os.ErrNotExist) {
				continue
			}
			if err != nil {
				return err
			}
			if !info.Mode().IsRegular() || info.Size() == 0 {
				return fmt.Errorf("invalid backup blob %s", sha)
			}
			total += info.Size()
		}
		if total == 0 {
			return fmt.Errorf("missing backup blob %s: %w", sha, os.ErrNotExist)
		}
		if total < expected {
			return fmt.Errorf("truncated backup blob %s", sha)
		}
	}
	return rows.Err()
}

func copySnapshotFile(src, dst string, mode os.FileMode) error {
	info, err := os.Lstat(src)
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() || info.Size() == 0 {
		return fmt.Errorf("expected nonempty regular file: %s", src)
	}
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.OpenFile(dst, os.O_CREATE|os.O_EXCL|os.O_WRONLY, mode)
	if err != nil {
		return err
	}
	n, err := io.Copy(out, in)
	if err == nil && n != info.Size() {
		err = io.ErrUnexpectedEOF
	}
	if err == nil {
		err = out.Sync()
	}
	return errors.Join(err, out.Close())
}

func copyRestoreBlobs(from, stage string, extras bool, excluded blobSet) error {
	src := filepath.Join(from, "blobs")
	info, err := os.Lstat(src)
	if extras && errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	if !info.IsDir() {
		return fmt.Errorf("expected blob directory: %s", src)
	}
	return filepath.WalkDir(src, func(path string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(src, path)
		if err != nil {
			return err
		}
		dst := filepath.Join(stage, "blobs", rel)
		if excluded.excludes(d.Name()) || strings.HasPrefix(d.Name(), ".upload-") {
			if d.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if d.IsDir() {
			return os.MkdirAll(dst, 0755)
		}
		if !d.Type().IsRegular() {
			return fmt.Errorf("unexpected blob entry: %s", path)
		}
		if extras {
			if existing, err := os.Lstat(dst); err == nil {
				if !existing.Mode().IsRegular() {
					return fmt.Errorf("unexpected blob destination: %s", dst)
				}
				return nil
			} else if !errors.Is(err, os.ErrNotExist) {
				return err
			}
			if err := os.Link(path, dst); err == nil {
				return nil
			}
		}
		return copySnapshotFile(path, dst, 0644)
	})
}

// 旧文件在全部替换成功前留在 previous。切换中断时阻止启动误建空库。
func activateRestore(live, stage string) error {
	previous := filepath.Join(live, restorePrevious)
	if err := os.Mkdir(previous, 0700); err != nil {
		return err
	}
	type move struct{ from, to string }
	var done []move
	rollback := func(cause error) error {
		for i := len(done) - 1; i >= 0; i-- {
			m := done[i]
			if err := os.Rename(m.to, m.from); err != nil {
				return errors.Join(cause, fmt.Errorf("rollback failed, inspect %s: %w", previous, err))
			}
		}
		return errors.Join(cause, os.Remove(previous))
	}
	shift := func(from, to, name string) error {
		m := move{filepath.Join(from, name), filepath.Join(to, name)}
		if err := os.Rename(m.from, m.to); err != nil {
			return err
		}
		done = append(done, m)
		return nil
	}
	for _, name := range []string{"ledger.db-wal", "ledger.db-shm", "ledger.db-journal", "blobs", "ledger.db"} {
		if err := shift(live, previous, name); err != nil && !errors.Is(err, os.ErrNotExist) {
			return rollback(err)
		}
	}
	for _, name := range []string{"blobs", "ledger.db"} {
		if err := shift(stage, live, name); err != nil {
			return rollback(err)
		}
	}
	if err := os.Rename(previous, filepath.Join(stage, "previous")); err != nil {
		return rollback(err)
	}
	return nil
}
