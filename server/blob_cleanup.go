package main

import (
	"database/sql"
	"errors"
	"log"
	"maps"
	"os"
	"strings"
	"time"
)

// 同一个摘要对应原图和缩略图。只处理注销或账本到期清除时明确登记的文件，不能推断无归属的老图片应被删除。
type blobSet map[string]bool

func (b blobSet) excludes(name string) bool {
	return b[strings.TrimSuffix(name, ".thumb")]
}

type blobReader interface {
	Query(string, ...any) (*sql.Rows, error)
}

func queryBlobText(db blobReader, q string, each func(string)) error {
	rows, err := db.Query(q)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var text string
		if err := rows.Scan(&text); err != nil {
			return err
		}
		each(text)
	}
	return rows.Err()
}

// 旧图标可能只有记录里的路径，没有 ledger_blobs 行。一次扫描保护整批任务，包含软删除记录。
func (b blobSet) protectReferences(db blobReader) error {
	if len(b) == 0 {
		return nil
	}
	if err := queryBlobText(db, "SELECT sha256 FROM ledger_blobs", func(sha string) { delete(b, sha) }); err != nil {
		return err
	}
	if len(b) == 0 {
		return nil
	}
	return queryBlobText(db, "SELECT data_json FROM records", func(text string) {
		for _, sha := range blobRef.FindAllString(text, -1) {
			delete(b, sha)
		}
	})
}

func pendingBlobs(db blobReader) (blobSet, error) {
	pending := blobSet{}
	err := queryBlobText(db, "SELECT sha256 FROM pending_blob_deletions", func(sha string) { pending[sha] = true })
	if err != nil {
		return nil, err
	}
	for sha := range pending {
		if len(sha) != 64 || !blobRef.MatchString(sha) {
			return nil, errors.New("invalid pending blob identifier")
		}
	}
	return pending, nil
}

func excludedBlobs(db blobReader) (blobSet, error) {
	pending, err := pendingBlobs(db)
	if err != nil {
		return nil, err
	}
	return pending, pending.protectReferences(db)
}

// 新打开的快照不会变动。读取恢复目标时要求已停服，不在旧库上建表或触发清理。
func livePendingBlobs(path string) (blobSet, error) {
	if _, err := os.Stat(path); errors.Is(err, os.ErrNotExist) {
		return blobSet{}, nil
	} else if err != nil {
		return nil, err
	}
	db, err := readOnlyDatabase(path)
	if err != nil {
		return nil, err
	}
	defer db.Close()
	var version int
	if err := db.QueryRow("SELECT coalesce(max(version),0) FROM schema_migrations").Scan(&version); err != nil {
		return nil, err
	}
	if version < 10 {
		return blobSet{}, nil
	}
	return excludedBlobs(db)
}

// 在 SQLite 写事务内重新检查引用再删除。CLI 和服务器可能是两个进程，不能只靠进程内互斥锁。
// 删除完成但提交前崩溃时任务仍在，下次遇到不存在的文件即可安全完成。
func (s *Store) cleanupBlobs(only []string) (removed, failed int, err error) {
	tx, err := s.db.Begin()
	if err != nil {
		return 0, 0, err
	}
	defer tx.Rollback()
	if _, err = tx.Exec("UPDATE pending_blob_deletions SET sha256=sha256 WHERE 0"); err != nil {
		return 0, 0, err
	}
	pending, err := pendingBlobs(tx)
	if err != nil {
		return 0, 0, err
	}
	if only != nil {
		subset := blobSet{}
		for _, sha := range only {
			if pending[sha] {
				subset[sha] = true
			}
		}
		pending = subset
	}
	candidates := maps.Clone(pending)
	if err := candidates.protectReferences(tx); err != nil {
		return 0, 0, err
	}
	for sha := range pending {
		if candidates[sha] {
			ok := true
			for _, thumb := range []bool{false, true} {
				if err := os.Remove(s.blobPath(sha, thumb)); err != nil && !errors.Is(err, os.ErrNotExist) {
					ok = false
				}
			}
			if !ok {
				failed++
				continue
			}
			removed++
		}
		if _, err = tx.Exec("DELETE FROM pending_blob_deletions WHERE sha256=?", sha); err != nil {
			return 0, len(pending), err
		}
	}
	return removed, failed, tx.Commit()
}

// 只在 serve 中启动，备份、恢复预检和其他 CLI 打开数据库时不得触发。
func (s *Store) startBlobCleanup(logger *log.Logger, interval time.Duration) func() {
	retry := func() {
		if purged, err := s.purgeDeletedLedgers(time.Now()); err != nil || purged > 0 {
			logger.Printf("msg=ledger_purge ledgers=%d err=%v", purged, err)
		}
		removed, failed, err := s.cleanupBlobs(nil)
		if err != nil || failed > 0 || removed > 0 {
			logger.Printf("msg=blob_cleanup images=%d image_errors=%d err=%v", removed, failed, err)
		}
	}
	retry()
	stop, done := make(chan struct{}), make(chan struct{})
	go func() {
		defer close(done)
		tick := time.NewTicker(interval)
		defer tick.Stop()
		for {
			select {
			case <-stop:
				return
			case <-tick.C:
				retry()
			}
		}
	}()
	return func() { close(stop); <-done }
}
