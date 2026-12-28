package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"golang.org/x/crypto/argon2"
	_ "modernc.org/sqlite"
)

var (
	ErrNotFound           = errors.New("not found")
	ErrUnauthorized       = errors.New("unauthorized")
	ErrInvalidCredentials = errors.New("invalid credentials")
	ErrConflict           = errors.New("conflict")
)

const (
	argonTime    uint32 = 3
	argonMemory  uint32 = 64 * 1024
	argonThreads uint8  = 2
	argonKeyLen  uint32 = 32
	argonSaltLen        = 16
)

type Store struct {
	db       *sql.DB
	dataDir  string
	dbPath   string
	blobsDir string
}

type Ledger struct {
	ID     int64
	UUID   string
	Name   string
	MaxSeq int64
}

type User struct {
	ID           int64
	UUID         string
	Username     string
	Display      string
	PasswordHash string
	MemberUUID   string
	LedgerID     int64
}

type Auth struct {
	User     User
	Ledger   Ledger
	DeviceID string
}

type UserListRow struct {
	Username   string
	Display    string
	UUID       string
	MemberUUID string
	LedgerName string
	CreatedAt  string
	Tier       string
}

type TokenInfo struct {
	ID         int64
	Username   string
	DeviceID   string
	DeviceName string
	CreatedAt  string
	LastSeen   string
}

type HealthStatus struct {
	DBOK       bool
	BlobsDirOK bool
}

type BackupStats struct {
	DBPath    string
	BlobFiles int
}

// requireMountedVolume 防止外置盘未挂载时在内置盘上悄悄新建一个空库：
// 数据目录位于 /Volumes/<名称>/ 下时，要求该卷与根分区不是同一设备。
func requireMountedVolume(absData string) error {
	rel, ok := strings.CutPrefix(absData, "/Volumes/")
	if !ok {
		return nil
	}
	name, _, _ := strings.Cut(rel, "/")
	if name == "" {
		return nil
	}
	vol := filepath.Join("/Volumes", name)
	volInfo, err := os.Stat(vol)
	if err != nil {
		return fmt.Errorf("external volume %s not mounted: %w", vol, err)
	}
	rootInfo, err := os.Stat("/")
	if err != nil {
		return err
	}
	vs, ok1 := volInfo.Sys().(*syscall.Stat_t)
	rs, ok2 := rootInfo.Sys().(*syscall.Stat_t)
	if ok1 && ok2 && vs.Dev == rs.Dev {
		return fmt.Errorf("external volume %s not mounted (same device as /); refusing to write to internal disk", vol)
	}
	return nil
}

func openStore(dataDir string) (*Store, error) {
	if strings.TrimSpace(dataDir) == "" {
		return nil, errors.New("data directory must not be empty")
	}
	absData, err := filepath.Abs(dataDir)
	if err != nil {
		return nil, err
	}
	if err := requireMountedVolume(absData); err != nil {
		return nil, err
	}
	if err := checkRestoreState(absData); err != nil {
		return nil, err
	}
	blobsDir := filepath.Join(absData, "blobs")
	if err := os.MkdirAll(blobsDir, 0o755); err != nil {
		return nil, fmt.Errorf("create data directory: %w", err)
	}
	dbPath := filepath.Join(absData, "ledger.db")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		return nil, err
	}
	// A single connection serializes push transactions inside this process.
	// SQLite itself still protects the file across processes.
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	if err := db.Ping(); err != nil {
		db.Close()
		return nil, fmt.Errorf("open database: %w", err)
	}
	for _, pragma := range []string{
		"PRAGMA journal_mode=WAL",
		"PRAGMA busy_timeout=5000",
		"PRAGMA foreign_keys=ON",
		// FULL：掉电也不丢已经答复过手机的写入，否则手机的游标会跑到服务器前面。
		"PRAGMA synchronous=FULL",
	} {
		if _, err := db.Exec(pragma); err != nil {
			db.Close()
			return nil, fmt.Errorf("%s: %w", pragma, err)
		}
	}
	s := &Store{db: db, dataDir: absData, dbPath: dbPath, blobsDir: blobsDir}
	if err := s.initSchema(); err != nil {
		db.Close()
		return nil, err
	}
	return s, nil
}

func (s *Store) Close() error {
	if s == nil || s.db == nil {
		return nil
	}
	return s.db.Close()
}

func (s *Store) initSchema() error {
	if _, err := s.db.Exec(`CREATE TABLE IF NOT EXISTS schema_migrations (
		version INTEGER PRIMARY KEY,
		applied_at TEXT NOT NULL
	)`); err != nil {
		return fmt.Errorf("init schema_migrations: %w", err)
	}

	baseline := []string{
		`CREATE TABLE IF NOT EXISTS ledgers (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			uuid TEXT NOT NULL UNIQUE,
			name TEXT NOT NULL UNIQUE,
			max_seq INTEGER NOT NULL DEFAULT 0,
			created_at TEXT NOT NULL
		)`,
		`CREATE TABLE IF NOT EXISTS users (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			uuid TEXT NOT NULL UNIQUE,
			username TEXT NOT NULL UNIQUE,
			display TEXT NOT NULL,
			password_hash TEXT NOT NULL,
			member_uuid TEXT NOT NULL,
			ledger_id INTEGER NOT NULL REFERENCES ledgers(id),
			created_at TEXT NOT NULL
		)`,
		`CREATE TABLE IF NOT EXISTS devices (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			token_hash TEXT NOT NULL UNIQUE,
			user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
			device_id TEXT NOT NULL,
			name TEXT NOT NULL DEFAULT '',
			created_at TEXT NOT NULL,
			last_seen TEXT NOT NULL
		)`,
		`CREATE INDEX IF NOT EXISTS idx_devices_user_device ON devices(user_id, device_id)`,
		`CREATE TABLE IF NOT EXISTS records (
			ledger_id INTEGER NOT NULL REFERENCES ledgers(id),
			table_name TEXT NOT NULL,
			uuid TEXT NOT NULL,
			rev INTEGER NOT NULL,
			updated_at TEXT NOT NULL,
			device_id TEXT NOT NULL,
			deleted_at TEXT,
			data_json TEXT NOT NULL,
			seq INTEGER NOT NULL,
			PRIMARY KEY (ledger_id, uuid)
		)`,
		`CREATE INDEX IF NOT EXISTS idx_records_ledger_seq ON records(ledger_id, seq)`,
		`CREATE TABLE IF NOT EXISTS ledger_members (
			ledger_id INTEGER NOT NULL REFERENCES ledgers(id),
			user_id INTEGER NOT NULL REFERENCES users(id),
			member_uuid TEXT NOT NULL,
			role TEXT NOT NULL DEFAULT 'member',
			joined_at TEXT NOT NULL,
			PRIMARY KEY (ledger_id, user_id)
		)`,
		`CREATE INDEX IF NOT EXISTS idx_ledger_members_user ON ledger_members(user_id)`,
		`CREATE TABLE IF NOT EXISTS ledger_invites (
			code TEXT PRIMARY KEY,
			ledger_id INTEGER NOT NULL REFERENCES ledgers(id),
			created_by INTEGER NOT NULL REFERENCES users(id),
			created_at TEXT NOT NULL
		)`,
		`INSERT OR IGNORE INTO ledger_members (ledger_id, user_id, member_uuid, role, joined_at)
		 SELECT ledger_id, id, member_uuid, 'member', created_at FROM users`,
	}
	v2 := []string{
		`CREATE TABLE IF NOT EXISTS ledger_blobs (
			ledger_id INTEGER NOT NULL REFERENCES ledgers(id) ON DELETE CASCADE,
			sha256 TEXT NOT NULL,
			created_at TEXT NOT NULL,
			PRIMARY KEY (ledger_id, sha256)
		)`,
		`CREATE INDEX IF NOT EXISTS idx_ledger_blobs_sha ON ledger_blobs(sha256)`,
	}
	v3 := []string{
		`ALTER TABLE ledger_invites ADD COLUMN expires_at TEXT`,
	}
	// v4：删除 / 退出账本。删除先打标记，保留期内管理员可以找回，到期由 purgeDeletedLedgers 清除；
	// 退出时记下成员身份，再次加入沿用原来的，旧账不会变成另一个人记的。
	v4 := []string{
		`ALTER TABLE ledgers ADD COLUMN deleted_at TEXT`,
		`CREATE TABLE IF NOT EXISTS ledger_past_members (
			ledger_id INTEGER NOT NULL REFERENCES ledgers(id),
			user_id INTEGER NOT NULL REFERENCES users(id),
			member_uuid TEXT NOT NULL,
			PRIMARY KEY (ledger_id, user_id)
		)`,
	}
	// v5：用户等级、每天的 AI 用量、每张图占多少空间（公开服务的额度用）。
	v5 := []string{
		`ALTER TABLE users ADD COLUMN tier TEXT NOT NULL DEFAULT ''`,
		`ALTER TABLE ledger_blobs ADD COLUMN size INTEGER NOT NULL DEFAULT 0`,
		`CREATE TABLE IF NOT EXISTS ai_usage (
			day TEXT NOT NULL,
			scope TEXT NOT NULL,
			tokens INTEGER NOT NULL DEFAULT 0,
			PRIMARY KEY (day, scope)
		)`,
	}
	// v6：注册邀请码（公开服务用来限制谁能注册）。
	v6 := []string{
		`CREATE TABLE IF NOT EXISTS register_invites (
			code TEXT PRIMARY KEY,
			max_uses INTEGER NOT NULL,
			used INTEGER NOT NULL DEFAULT 0,
			tier TEXT NOT NULL DEFAULT '',
			note TEXT NOT NULL DEFAULT '',
			created_at TEXT NOT NULL,
			expires_at TEXT
		)`,
	}
	// v7：记下账本是谁删的，注销账号时把他以前删掉的账本一起彻底清掉。
	// 以前删的没有记，只剩一个人待过的能确定就是他。
	v7 := []string{
		`ALTER TABLE ledgers ADD COLUMN deleted_by INTEGER`,
		`UPDATE ledgers SET deleted_by = (SELECT MIN(user_id) FROM ledger_past_members p WHERE p.ledger_id = ledgers.id)
			WHERE deleted_at IS NOT NULL
			AND (SELECT COUNT(*) FROM ledger_past_members p WHERE p.ledger_id = ledgers.id) = 1`,
	}
	// v8：没有账号的手机试用过几次 AI。device 是手机标识的摘要。
	v8 := []string{
		`CREATE TABLE IF NOT EXISTS trial_devices (
			device TEXT PRIMARY KEY,
			used INTEGER NOT NULL DEFAULT 0,
			first_day TEXT NOT NULL
		)`,
	}
	// v9：数据库代号。
	v9 := []string{
		`CREATE TABLE IF NOT EXISTS server_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)`,
		`INSERT OR IGNORE INTO server_meta (key, value) VALUES ('epoch', lower(hex(randomblob(16))))`,
	}
	v10 := []string{
		"CREATE TABLE IF NOT EXISTS pending_blob_deletions (sha256 TEXT PRIMARY KEY NOT NULL)",
	}
	for _, m := range []struct {
		version int
		stmts   []string
	}{{1, baseline}, {2, v2}, {3, v3}, {4, v4}, {5, v5}, {6, v6}, {7, v7}, {8, v8}, {9, v9}, {10, v10}} {
		if err := s.applyMigration(m.version, m.stmts); err != nil {
			return err
		}
	}
	return nil
}

func (s *Store) applyMigration(version int, stmts []string) error {
	var count int
	if err := s.db.QueryRow(`SELECT COUNT(*) FROM schema_migrations WHERE version = ?`, version).Scan(&count); err != nil {
		return fmt.Errorf("check schema migration %d: %w", version, err)
	}
	if count > 0 {
		return nil
	}
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	for _, stmt := range stmts {
		if _, err := tx.Exec(stmt); err != nil {
			_ = tx.Rollback()
			return fmt.Errorf("apply schema migration %d: %w", version, err)
		}
	}
	if _, err := tx.Exec(`INSERT INTO schema_migrations(version, applied_at) VALUES (?, ?)`, version, nowISO()); err != nil {
		_ = tx.Rollback()
		return fmt.Errorf("record schema migration %d: %w", version, err)
	}
	return tx.Commit()
}

// Epoch 返回数据库代号；读不出来返回空串，手机就当服务器没有这个功能。
func (s *Store) Epoch() string {
	var v string
	_ = s.db.QueryRow(`SELECT value FROM server_meta WHERE key = 'epoch'`).Scan(&v)
	return v
}

// NewEpoch 换一个代号。从备份恢复后调用：序号倒退了，手机要从头对一遍。
func (s *Store) NewEpoch() error {
	_, err := s.db.Exec(`UPDATE server_meta SET value = lower(hex(randomblob(16))) WHERE key = 'epoch'`)
	return err
}

func nowISO() string {
	return time.Now().UTC().Format(isoMillisLayout)
}

func newUUID() string {
	b := make([]byte, 16)
	if _, err := rand.Read(b); err != nil {
		panic(fmt.Sprintf("crypto/rand failed: %v", err))
	}
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

func randomToken() (token, hash string, err error) {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		return "", "", err
	}
	token = base64.RawURLEncoding.EncodeToString(b)
	return token, sha256Hex(token), nil
}

func sha256Hex(s string) string {
	sum := sha256.Sum256([]byte(s))
	return hex.EncodeToString(sum[:])
}

func hashPassword(password string) (string, error) {
	if password == "" {
		return "", errors.New("password must not be empty")
	}
	salt := make([]byte, argonSaltLen)
	if _, err := rand.Read(salt); err != nil {
		return "", err
	}
	key := argon2.IDKey([]byte(password), salt, argonTime, argonMemory, argonThreads, argonKeyLen)
	return fmt.Sprintf("$argon2id$v=19$m=%d,t=%d,p=%d$%s$%s",
		argonMemory, argonTime, argonThreads,
		base64.RawStdEncoding.EncodeToString(salt),
		base64.RawStdEncoding.EncodeToString(key),
	), nil
}

func verifyPassword(encoded, password string) bool {
	parts := strings.Split(encoded, "$")
	if len(parts) != 6 || parts[1] != "argon2id" || parts[2] != "v=19" {
		return false
	}
	var memory, iterations uint32
	var threads uint8
	if _, err := fmt.Sscanf(parts[3], "m=%d,t=%d,p=%d", &memory, &iterations, &threads); err != nil {
		return false
	}
	if memory == 0 || memory > 1024*1024 || iterations == 0 || iterations > 20 || threads == 0 || threads > 32 {
		return false
	}
	salt, err := base64.RawStdEncoding.DecodeString(parts[4])
	if err != nil {
		return false
	}
	want, err := base64.RawStdEncoding.DecodeString(parts[5])
	if err != nil || len(want) == 0 {
		return false
	}
	got := argon2.IDKey([]byte(password), salt, iterations, memory, threads, uint32(len(want)))
	return subtle.ConstantTimeCompare(got, want) == 1
}

func ensureLedgerTx(tx *sql.Tx, name string) (Ledger, error) {
	var l Ledger
	err := tx.QueryRow(`SELECT id, uuid, name, max_seq FROM ledgers WHERE name = ?`, name).
		Scan(&l.ID, &l.UUID, &l.Name, &l.MaxSeq)
	if err == nil {
		return l, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return Ledger{}, err
	}
	now := nowISO()
	uuid := newUUID()
	res, err := tx.Exec(`INSERT INTO ledgers (uuid, name, max_seq, created_at) VALUES (?, ?, 0, ?)`, uuid, name, now)
	if err != nil {
		return Ledger{}, err
	}
	id, err := res.LastInsertId()
	if err != nil {
		return Ledger{}, err
	}
	return Ledger{ID: id, UUID: uuid, Name: name, MaxSeq: 0}, nil
}

func nextSeqTx(tx *sql.Tx, ledgerID int64) (int64, error) {
	if _, err := tx.Exec(`UPDATE ledgers SET max_seq = max_seq + 1 WHERE id = ?`, ledgerID); err != nil {
		return 0, err
	}
	var seq int64
	if err := tx.QueryRow(`SELECT max_seq FROM ledgers WHERE id = ?`, ledgerID).Scan(&seq); err != nil {
		return 0, err
	}
	return seq, nil
}

func ledgerMaxSeqTx(tx *sql.Tx, ledgerID int64) (int64, error) {
	var seq int64
	err := tx.QueryRow(`SELECT max_seq FROM ledgers WHERE id = ?`, ledgerID).Scan(&seq)
	return seq, err
}

func getLedgerByID(db *sql.DB, id int64) (Ledger, error) {
	var l Ledger
	err := db.QueryRow(`SELECT id, uuid, name, max_seq FROM ledgers WHERE id = ?`, id).
		Scan(&l.ID, &l.UUID, &l.Name, &l.MaxSeq)
	if errors.Is(err, sql.ErrNoRows) {
		return Ledger{}, ErrNotFound
	}
	return l, err
}

func getUserByUsername(db *sql.DB, username string) (User, error) {
	var u User
	err := db.QueryRow(`SELECT id, uuid, username, display, password_hash, member_uuid, ledger_id
		FROM users WHERE username = ?`, username).
		Scan(&u.ID, &u.UUID, &u.Username, &u.Display, &u.PasswordHash, &u.MemberUUID, &u.LedgerID)
	if errors.Is(err, sql.ErrNoRows) {
		return User{}, ErrNotFound
	}
	return u, err
}

func validateUserInput(username, display, ledgerName, password string) (string, string, string, error) {
	username = strings.TrimSpace(username)
	display = strings.TrimSpace(display)
	ledgerName = strings.TrimSpace(ledgerName)
	if !usernameRegex.MatchString(username) {
		return "", "", "", errors.New("username must be 1-64 chars of letters, digits, _ . -")
	}
	if display == "" || len([]rune(display)) > 64 {
		return "", "", "", errors.New("display name must be 1-64 characters")
	}
	if ledgerName == "" || len(ledgerName) > 100 {
		return "", "", "", errors.New("ledger name must be 1-100 characters")
	}
	if password == "" {
		return "", "", "", errors.New("password must not be empty")
	}
	return username, display, ledgerName, nil
}

// AddUser creates a user in the named ledger (creating the ledger if needed)
// and inserts the matching members record as the first record in that ledger.
func (s *Store) AddUser(username, display, ledgerName, password string) (User, Ledger, error) {
	username, display, ledgerName, err := validateUserInput(username, display, ledgerName, password)
	if err != nil {
		return User{}, Ledger{}, err
	}
	pwHash, err := hashPassword(password)
	if err != nil {
		return User{}, Ledger{}, err
	}
	tx, err := s.db.BeginTx(context.Background(), nil)
	if err != nil {
		return User{}, Ledger{}, err
	}
	defer tx.Rollback()

	var existing int64
	err = tx.QueryRow(`SELECT id FROM users WHERE username = ?`, username).Scan(&existing)
	if err == nil {
		return User{}, Ledger{}, fmt.Errorf("%w: username already exists", ErrConflict)
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return User{}, Ledger{}, err
	}

	ledger, err := ensureLedgerTx(tx, ledgerName)
	if err != nil {
		return User{}, Ledger{}, err
	}
	var memberCount int64
	if err := tx.QueryRow(`SELECT COUNT(*) FROM records
		WHERE ledger_id = ? AND table_name = 'members' AND deleted_at IS NULL`, ledger.ID).
		Scan(&memberCount); err != nil {
		return User{}, Ledger{}, err
	}
	memberUUID := newUUID()
	now := nowISO()
	seq, err := nextSeqTx(tx, ledger.ID)
	if err != nil {
		return User{}, Ledger{}, err
	}
	memberData, err := json.Marshal(struct {
		Name       string `json:"name"`
		ColorSlot  int    `json:"color_slot"`
		LedgerUUID string `json:"ledger_uuid"`
	}{
		Name:       display,
		ColorSlot:  int(memberCount % 4),
		LedgerUUID: ledger.UUID,
	})
	if err != nil {
		return User{}, Ledger{}, err
	}
	if _, err := tx.Exec(`INSERT INTO records
		(ledger_id, table_name, uuid, rev, updated_at, device_id, deleted_at, data_json, seq)
		VALUES (?, 'members', ?, 1, ?, 'server', NULL, ?, ?)`,
		ledger.ID, memberUUID, now, string(memberData), seq); err != nil {
		return User{}, Ledger{}, err
	}

	userUUID := newUUID()
	res, err := tx.Exec(`INSERT INTO users
		(uuid, username, display, password_hash, member_uuid, ledger_id, created_at)
		VALUES (?, ?, ?, ?, ?, ?, ?)`,
		userUUID, username, display, pwHash, memberUUID, ledger.ID, now)
	if err != nil {
		return User{}, Ledger{}, err
	}
	userID, err := res.LastInsertId()
	if err != nil {
		return User{}, Ledger{}, err
	}
	role := "owner"
	var memberCount2 int64
	if err := tx.QueryRow(`SELECT COUNT(*) FROM ledger_members WHERE ledger_id = ?`, ledger.ID).Scan(&memberCount2); err == nil && memberCount2 > 0 {
		role = "member"
	}
	if _, err := tx.Exec(`INSERT OR IGNORE INTO ledger_members (ledger_id, user_id, member_uuid, role, joined_at)
		VALUES (?, ?, ?, ?, ?)`, ledger.ID, userID, memberUUID, role, now); err != nil {
		return User{}, Ledger{}, err
	}
	if err := tx.Commit(); err != nil {
		return User{}, Ledger{}, err
	}
	ledger.MaxSeq = seq
	user := User{
		ID:           userID,
		UUID:         userUUID,
		Username:     username,
		Display:      display,
		PasswordHash: pwHash,
		MemberUUID:   memberUUID,
		LedgerID:     ledger.ID,
	}
	return user, ledger, nil
}

func (s *Store) ListUsers() ([]UserListRow, error) {
	rows, err := s.db.Query(`SELECT u.username, u.display, u.uuid, u.member_uuid, l.name, u.created_at, u.tier
		FROM users u JOIN ledgers l ON l.id = u.ledger_id ORDER BY u.id`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]UserListRow, 0)
	for rows.Next() {
		var r UserListRow
		if err := rows.Scan(&r.Username, &r.Display, &r.UUID, &r.MemberUUID, &r.LedgerName, &r.CreatedAt, &r.Tier); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

func (s *Store) SetPassword(username, newPassword string) error {
	if strings.TrimSpace(username) == "" || newPassword == "" {
		return errors.New("username and password are required")
	}
	hash, err := hashPassword(newPassword)
	if err != nil {
		return err
	}
	res, err := s.db.Exec(`UPDATE users SET password_hash = ? WHERE username = ?`, hash, strings.TrimSpace(username))
	if err != nil {
		return err
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return ErrNotFound
	}
	return nil
}

// RenameUser updates the display name and the matching members record, bumps
// that record's rev/updated_at and assigns a new seq so clients pull it.
func (s *Store) RenameUser(username, newDisplay string) (User, Ledger, error) {
	username = strings.TrimSpace(username)
	newDisplay = strings.TrimSpace(newDisplay)
	if username == "" || newDisplay == "" || len([]rune(newDisplay)) > 64 {
		return User{}, Ledger{}, errors.New("username and display (1-64 chars) are required")
	}
	tx, err := s.db.BeginTx(context.Background(), nil)
	if err != nil {
		return User{}, Ledger{}, err
	}
	defer tx.Rollback()

	var u User
	err = tx.QueryRow(`SELECT id, uuid, username, display, password_hash, member_uuid, ledger_id
		FROM users WHERE username = ?`, username).
		Scan(&u.ID, &u.UUID, &u.Username, &u.Display, &u.PasswordHash, &u.MemberUUID, &u.LedgerID)
	if errors.Is(err, sql.ErrNoRows) {
		return User{}, Ledger{}, ErrNotFound
	}
	if err != nil {
		return User{}, Ledger{}, err
	}
	var l Ledger
	if err := tx.QueryRow(`SELECT l.id, l.uuid, `+ledgerNameSQL+`, l.max_seq FROM ledgers l WHERE l.id = ?`, u.LedgerID).
		Scan(&l.ID, &l.UUID, &l.Name, &l.MaxSeq); err != nil {
		return User{}, Ledger{}, err
	}

	if _, err := tx.Exec(`UPDATE users SET display = ? WHERE id = ?`, newDisplay, u.ID); err != nil {
		return User{}, Ledger{}, err
	}

	var rev int64
	var dataJSON string
	err = tx.QueryRow(`SELECT rev, data_json FROM records
		WHERE ledger_id = ? AND uuid = ?`, l.ID, u.MemberUUID).Scan(&rev, &dataJSON)
	if err != nil {
		return User{}, Ledger{}, fmt.Errorf("load member record: %w", err)
	}
	data := map[string]json.RawMessage{}
	if err := json.Unmarshal([]byte(dataJSON), &data); err != nil {
		return User{}, Ledger{}, fmt.Errorf("decode member record: %w", err)
	}
	nameRaw, err := json.Marshal(newDisplay)
	if err != nil {
		return User{}, Ledger{}, err
	}
	data["name"] = nameRaw
	newData, err := json.Marshal(data)
	if err != nil {
		return User{}, Ledger{}, err
	}
	seq, err := nextSeqTx(tx, l.ID)
	if err != nil {
		return User{}, Ledger{}, err
	}
	now := nowISO()
	if _, err := tx.Exec(`UPDATE records
		SET rev = ?, updated_at = ?, device_id = 'server', deleted_at = NULL, data_json = ?, seq = ?
		WHERE ledger_id = ? AND uuid = ?`,
		rev+1, now, string(newData), seq, l.ID, u.MemberUUID); err != nil {
		return User{}, Ledger{}, err
	}
	if err := tx.Commit(); err != nil {
		return User{}, Ledger{}, err
	}
	u.Display = newDisplay
	l.MaxSeq = seq
	return u, l, nil
}

// Login verifies the password and issues a new device token. Logging in again
// from the same device replaces that device's previous token.
func (s *Store) Login(username, password, deviceID, deviceName string) (string, User, Ledger, error) {
	username = strings.TrimSpace(username)
	deviceID = strings.TrimSpace(deviceID)
	deviceName = strings.TrimSpace(deviceName)
	if username == "" || password == "" || deviceID == "" {
		return "", User{}, Ledger{}, ErrInvalidCredentials
	}
	u, err := getUserByUsername(s.db, username)
	if errors.Is(err, ErrNotFound) {
		return "", User{}, Ledger{}, ErrInvalidCredentials
	}
	if err != nil {
		return "", User{}, Ledger{}, err
	}
	if !verifyPassword(u.PasswordHash, password) {
		return "", User{}, Ledger{}, ErrInvalidCredentials
	}
	l, err := getLedgerByID(s.db, u.LedgerID)
	if err != nil {
		return "", User{}, Ledger{}, err
	}
	token, tokenHash, err := randomToken()
	if err != nil {
		return "", User{}, Ledger{}, err
	}
	now := nowISO()
	tx, err := s.db.BeginTx(context.Background(), nil)
	if err != nil {
		return "", User{}, Ledger{}, err
	}
	defer tx.Rollback()
	if _, err := tx.Exec(`DELETE FROM devices WHERE user_id = ? AND device_id = ?`, u.ID, deviceID); err != nil {
		return "", User{}, Ledger{}, err
	}
	if _, err := tx.Exec(`INSERT INTO devices (token_hash, user_id, device_id, name, created_at, last_seen)
		VALUES (?, ?, ?, ?, ?, ?)`, tokenHash, u.ID, deviceID, deviceName, now, now); err != nil {
		return "", User{}, Ledger{}, err
	}
	if err := tx.Commit(); err != nil {
		return "", User{}, Ledger{}, err
	}
	return token, u, l, nil
}

func (s *Store) LookupToken(token string) (Auth, error) {
	token = strings.TrimSpace(token)
	if token == "" {
		return Auth{}, ErrUnauthorized
	}
	tokenHash := sha256Hex(token)
	var a Auth
	err := s.db.QueryRow(`SELECT u.id, u.uuid, u.username, u.display, u.password_hash, u.member_uuid, u.ledger_id,
			l.id, l.uuid, l.name, l.max_seq, d.device_id
		FROM devices d
		JOIN users u ON u.id = d.user_id
		JOIN ledgers l ON l.id = u.ledger_id
		WHERE d.token_hash = ?`, tokenHash).
		Scan(&a.User.ID, &a.User.UUID, &a.User.Username, &a.User.Display, &a.User.PasswordHash,
			&a.User.MemberUUID, &a.User.LedgerID,
			&a.Ledger.ID, &a.Ledger.UUID, &a.Ledger.Name, &a.Ledger.MaxSeq, &a.DeviceID)
	if errors.Is(err, sql.ErrNoRows) {
		return Auth{}, ErrUnauthorized
	}
	if err != nil {
		return Auth{}, err
	}
	if _, err := s.db.Exec(`UPDATE devices SET last_seen = ? WHERE token_hash = ?`, nowISO(), tokenHash); err != nil {
		return Auth{}, err
	}
	return a, nil
}

func (s *Store) ListTokens(username string) ([]TokenInfo, error) {
	username = strings.TrimSpace(username)
	query := `SELECT d.id, u.username, d.device_id, d.name, d.created_at, d.last_seen
		FROM devices d JOIN users u ON u.id = d.user_id`
	args := []any{}
	if username != "" {
		query += ` WHERE u.username = ?`
		args = append(args, username)
	}
	query += ` ORDER BY d.id`
	rows, err := s.db.Query(query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]TokenInfo, 0)
	for rows.Next() {
		var t TokenInfo
		if err := rows.Scan(&t.ID, &t.Username, &t.DeviceID, &t.DeviceName, &t.CreatedAt, &t.LastSeen); err != nil {
			return nil, err
		}
		out = append(out, t)
	}
	return out, rows.Err()
}

func (s *Store) RevokeToken(id int64) (bool, error) {
	res, err := s.db.Exec(`DELETE FROM devices WHERE id = ?`, id)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n > 0, nil
}

// Push stores a batch of records in one transaction using record-level LWW.
func (s *Store) Push(ledgerID int64, records []Record) (PushResponse, error) {
	return s.push(ledgerID, records, nil)
}

func (s *Store) push(ledgerID int64, records []Record, guard *handoffGuard) (PushResponse, error) {
	result := PushResponse{
		Accepted: make([]string, 0, len(records)),
		Rejected: make([]Record, 0),
	}
	tx, err := s.db.BeginTx(context.Background(), nil)
	if err != nil {
		return result, err
	}
	defer tx.Rollback()

	if guard != nil {
		current, err := readHandoffScope(tx, guard.auth)
		if err != nil {
			return result, err
		}
		if current != guard.scope {
			return result, errHandoffChanged
		}
	}

	// Allocate in input order within this transaction. Only winning writes
	// consume sequence numbers, including repeated UUIDs in the same batch.
	base, err := ledgerMaxSeqTx(tx, ledgerID)
	if err != nil {
		return result, err
	}
	seq := base
	for _, rec := range records {
		existing, found, err := getRecordTx(tx, ledgerID, rec.UUID)
		if err != nil {
			return result, err
		}
		if found {
			cmp := compareRecords(existing, rec)
			// 接管不能把低版本或同版本不同内容当作重复成功，冲突时整批回滚。
			if guard != nil && (existing.Table != rec.Table || cmp < 0 || (cmp == 0 && !sameHandoffRecord(existing, rec))) {
				return result, errHandoffConflict
			}
			if cmp < 0 {
				result.Rejected = append(result.Rejected, existing)
				continue
			}
			if cmp == 0 {
				result.Accepted = append(result.Accepted, rec.UUID)
				continue
			}
		}
		if seq == math.MaxInt64 {
			return result, errors.New("ledger sequence exhausted")
		}
		seq++
		if found {
			err = updateRecordTx(tx, ledgerID, rec, seq)
		} else {
			err = insertRecordTx(tx, ledgerID, rec, seq)
		}
		if err != nil {
			return result, err
		}
		result.Accepted = append(result.Accepted, rec.UUID)
	}
	if seq != base {
		if _, err := tx.Exec("UPDATE ledgers SET max_seq = ? WHERE id = ?", seq, ledgerID); err != nil {
			return result, err
		}
	}
	result.ServerSeq = seq
	if err := tx.Commit(); err != nil {
		return result, err
	}
	return result, nil
}

func getRecordTx(tx *sql.Tx, ledgerID int64, uuid string) (Record, bool, error) {
	var rec Record
	var deleted sql.NullString
	var dataJSON string
	err := tx.QueryRow(`SELECT table_name, uuid, rev, updated_at, device_id, deleted_at, data_json
		FROM records WHERE ledger_id = ? AND uuid = ?`, ledgerID, uuid).
		Scan(&rec.Table, &rec.UUID, &rec.Rev, &rec.UpdatedAt, &rec.DeviceID, &deleted, &dataJSON)
	if errors.Is(err, sql.ErrNoRows) {
		return Record{}, false, nil
	}
	if err != nil {
		return Record{}, false, err
	}
	if deleted.Valid {
		d := deleted.String
		rec.DeletedAt = &d
	}
	rec.Data = json.RawMessage(append([]byte(nil), dataJSON...))
	return rec, true, nil
}

func nullableDeletedAt(rec Record) any {
	if rec.DeletedAt == nil {
		return nil
	}
	return *rec.DeletedAt
}

func insertRecordTx(tx *sql.Tx, ledgerID int64, rec Record, seq int64) error {
	_, err := tx.Exec(`INSERT INTO records
		(ledger_id, table_name, uuid, rev, updated_at, device_id, deleted_at, data_json, seq)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		ledgerID, rec.Table, rec.UUID, rec.Rev, rec.UpdatedAt, rec.DeviceID,
		nullableDeletedAt(rec), string(rec.Data), seq)
	return err
}

func updateRecordTx(tx *sql.Tx, ledgerID int64, rec Record, seq int64) error {
	_, err := tx.Exec(`UPDATE records
		SET table_name = ?, rev = ?, updated_at = ?, device_id = ?, deleted_at = ?, data_json = ?, seq = ?
		WHERE ledger_id = ? AND uuid = ?`,
		rec.Table, rec.Rev, rec.UpdatedAt, rec.DeviceID, nullableDeletedAt(rec), string(rec.Data), seq,
		ledgerID, rec.UUID)
	return err
}

// Pull returns records with seq > since in ascending seq order.
func (s *Store) Pull(ledgerID, since int64, limit int) ([]PulledRecord, int64, bool, error) {
	return pullRecords(s.db, ledgerID, since, limit)
}

func pullRecords(db interface {
	Query(string, ...any) (*sql.Rows, error)
}, ledgerID, since int64, limit int) ([]PulledRecord, int64, bool, error) {
	if limit <= 0 {
		limit = MaxPullLimit
	}
	if limit > MaxPullLimit {
		limit = MaxPullLimit
	}
	rows, err := db.Query(`SELECT table_name, uuid, rev, updated_at, device_id, deleted_at, data_json, seq
		FROM records WHERE ledger_id = ? AND seq > ? ORDER BY seq ASC LIMIT ?`,
		ledgerID, since, limit+1)
	if err != nil {
		return nil, since, false, err
	}
	defer rows.Close()
	records := make([]PulledRecord, 0, limit)
	for rows.Next() {
		var r PulledRecord
		var deleted sql.NullString
		var dataJSON string
		if err := rows.Scan(&r.Table, &r.UUID, &r.Rev, &r.UpdatedAt, &r.DeviceID, &deleted, &dataJSON, &r.Seq); err != nil {
			return nil, since, false, err
		}
		if deleted.Valid {
			d := deleted.String
			r.DeletedAt = &d
		}
		r.Data = json.RawMessage(append([]byte(nil), dataJSON...))
		records = append(records, r)
	}
	if err := rows.Err(); err != nil {
		return nil, since, false, err
	}
	hasMore := len(records) > limit
	if hasMore {
		records = records[:limit]
	}
	nextSince := since
	if len(records) > 0 {
		nextSince = records[len(records)-1].Seq
	}
	return records, nextSince, hasMore, nil
}

// Health checks that the DB file is readable and the blobs directory is writable.
func (s *Store) Health() HealthStatus {
	var h HealthStatus
	if _, err := os.Stat(s.dbPath); err == nil {
		if err := s.db.Ping(); err == nil {
			var count int
			if err := s.db.QueryRow(`SELECT COUNT(*) FROM ledgers`).Scan(&count); err == nil {
				h.DBOK = true
			}
		}
	}
	h.BlobsDirOK = s.blobsWritable()
	return h
}

func (s *Store) blobsWritable() bool {
	info, err := os.Stat(s.blobsDir)
	if err != nil || !info.IsDir() {
		return false
	}
	f, err := os.CreateTemp(s.blobsDir, ".health-*")
	if err != nil {
		return false
	}
	name := f.Name()
	_ = f.Close()
	_ = os.Remove(name)
	return true
}

// AssociateBlob 为已有图片登记引用，同时取消失效的清理任务。
func (s *Store) AssociateBlob(ledgerID int64, sha string) error {
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := associateBlob(tx, ledgerID, sha); err != nil {
		return err
	}
	return tx.Commit()
}

func associateBlob(tx *sql.Tx, ledgerID int64, sha string) error {
	if _, err := tx.Exec("INSERT OR IGNORE INTO ledger_blobs(ledger_id,sha256,created_at) VALUES (?,?,?)", ledgerID, sha, nowISO()); err != nil {
		return err
	}
	_, err := tx.Exec("DELETE FROM pending_blob_deletions WHERE sha256=?", sha)
	return err
}

// PutBlobForLedger 在发布文件前先拿到 SQLite 写锁并核对账本。
// 即使与注销、清理分属不同进程，写文件与登记引用也不会被清理任务截断。
func (s *Store) PutBlobForLedger(ledgerID int64, sha string, data []byte, thumb bool) error {
	// 写大文件期间不占用数据库连接。临时文件不会进入备份，最终重命名才需要和清理互斥。
	path := s.blobPath(sha, thumb)
	tmp, err := stageBlob(path, data)
	if err != nil {
		return err
	}
	defer os.Remove(tmp)
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if err := associateBlob(tx, ledgerID, sha); err != nil {
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		return err
	}
	var size int64
	for _, t := range []bool{false, true} {
		if info, err := s.BlobStat(sha, t); err == nil {
			size += info.Size()
		}
	}
	if _, err = tx.Exec("UPDATE ledger_blobs SET size=? WHERE ledger_id=? AND sha256=?", size, ledgerID, sha); err != nil {
		return err
	}
	return tx.Commit()
}

// CanAccessBlob reports whether a ledger may read a blob.
// New uploads are always associated with the uploading ledger; blobs with no
// association (legacy data or CLI-imported shared category icons) stay readable
// by authenticated users for backward compatibility.
func (s *Store) CanAccessBlob(ledgerID int64, sha string) bool {
	var own int
	if err := s.db.QueryRow(
		`SELECT COUNT(*) FROM ledger_blobs WHERE ledger_id = ? AND sha256 = ?`,
		ledgerID, sha,
	).Scan(&own); err != nil {
		return false
	}
	if own > 0 {
		return true
	}
	var total int
	if err := s.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM ledger_blobs WHERE sha256 = ?) OR EXISTS(SELECT 1 FROM pending_blob_deletions WHERE sha256 = ?)`, sha, sha).Scan(&total); err != nil {
		return false
	}
	return total == 0
}

func (s *Store) blobPath(sha string, thumb bool) string {
	name := sha
	if thumb {
		name += ".thumb"
	}
	return filepath.Join(s.blobsDir, sha[:2], name)
}

// PutBlob writes via a temp file in the same directory then atomically renames.
func (s *Store) PutBlob(sha string, data []byte, thumb bool) error {
	path := s.blobPath(sha, thumb)
	tmp, err := stageBlob(path, data)
	if err != nil {
		return err
	}
	defer os.Remove(tmp)
	return os.Rename(tmp, path)
}

func stageBlob(path string, data []byte) (string, error) {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return "", err
	}
	tmp, err := os.CreateTemp(dir, ".upload-*")
	if err != nil {
		return "", err
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return "", err
	}
	if err := tmp.Close(); err != nil {
		return "", err
	}
	if err := os.Chmod(tmpName, 0o644); err != nil {
		return "", err
	}
	cleanup = false
	return tmpName, nil
}

func (s *Store) BlobStat(sha string, thumb bool) (os.FileInfo, error) {
	return os.Stat(s.blobPath(sha, thumb))
}

func (s *Store) OpenBlob(sha string, thumb bool) (*os.File, os.FileInfo, error) {
	path := s.blobPath(sha, thumb)
	f, err := os.Open(path)
	if err != nil {
		return nil, nil, err
	}
	info, err := f.Stat()
	if err != nil {
		_ = f.Close()
		return nil, nil, err
	}
	return f, info, nil
}

// BackupTo 生成完整快照。复制图片时可能正好有人注销，图片随之删除，此时换新的数据库快照重做。
// 图片确实丢失时，几次都会失败，不会发布残缺备份。
func (s *Store) BackupTo(destDir string) (BackupStats, error) {
	for attempt := 1; ; attempt++ {
		stats, err := s.backupOnce(destDir)
		if !errors.Is(err, os.ErrNotExist) || attempt == 3 {
			return stats, err
		}
	}
}

// backupOnce runs SQLite VACUUM INTO for ledger.db and hardlinks (or copies) blobs.
// 失败时清空自己写入的内容，目标目录可以直接重用。
func (s *Store) backupOnce(destDir string) (BackupStats, error) {
	var stats BackupStats
	destDir = strings.TrimSpace(destDir)
	if destDir == "" {
		return stats, errors.New("backup destination must not be empty")
	}
	absDest, err := filepath.Abs(destDir)
	if err != nil {
		return stats, err
	}
	if err := requireMountedVolume(absDest); err != nil {
		return stats, err
	}
	if err := os.MkdirAll(absDest, 0755); err != nil {
		return stats, err
	}
	absDest, err = filepath.EvalSymlinks(absDest)
	if err != nil {
		return stats, err
	}
	live, err := filepath.EvalSymlinks(s.dataDir)
	if err != nil {
		return stats, err
	}
	if !separateSnapshotDirs(absDest, live) {
		return stats, errors.New("backup and data directories must be separate")
	}
	entries, err := os.ReadDir(absDest)
	if err != nil {
		return stats, err
	}
	if len(entries) != 0 {
		return stats, errors.New("backup destination must be empty; choose a new directory")
	}

	// 独占新建图片目录，防止并发备份混写。核对完成后才放入 ledger.db。
	destBlobs := filepath.Join(absDest, "blobs")
	if err := os.Mkdir(destBlobs, 0755); err != nil {
		return stats, err
	}
	defer func() {
		if stats.DBPath == "" {
			_ = os.RemoveAll(destBlobs)
		}
	}()
	tmpDB := filepath.Join(absDest, ".ledger.db.tmp-"+newUUID())
	defer os.Remove(tmpDB)
	escaped := strings.ReplaceAll(tmpDB, "'", "''")
	if _, err := s.db.Exec("VACUUM INTO '" + escaped + "'"); err != nil {
		return stats, fmt.Errorf("vacuum into: %w", err)
	}
	db, err := sql.Open("sqlite", tmpDB)
	if err != nil {
		return stats, err
	}
	defer db.Close()
	snapshot := &Store{db: db, blobsDir: destBlobs}
	if err := snapshot.initSchema(); err != nil {
		return stats, err
	}
	// 按 VACUUM 时刻的数据库过滤。独立备份进程遍历期间，活库里的任务可能已经完成。
	excluded, err := excludedBlobs(db)
	if err != nil {
		return stats, err
	}
	err = filepath.WalkDir(s.blobsDir, func(path string, d os.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if strings.HasPrefix(d.Name(), ".") || excluded.excludes(d.Name()) {
			if d.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if d.IsDir() {
			return nil
		}
		rel, err := filepath.Rel(s.blobsDir, path)
		if err != nil {
			return err
		}
		target := filepath.Join(destBlobs, rel)
		if err := os.MkdirAll(filepath.Dir(target), 0o755); err != nil {
			return err
		}
		info, err := d.Info()
		if err != nil {
			return err
		}
		if !info.Mode().IsRegular() || info.Size() == 0 {
			return fmt.Errorf("invalid blob: %s", path)
		}
		if err := os.Link(path, target); err != nil {
			if err := copySnapshotFile(path, target, 0644); err != nil {
				return err
			}
		}
		stats.BlobFiles++
		return nil
	})
	if err != nil {
		return stats, err
	}
	if err := errors.Join(snapshot.verifySnapshotBlobs(), snapshot.Close()); err != nil {
		return stats, err
	}
	finalDB := filepath.Join(absDest, "ledger.db")
	if err := os.Rename(tmpDB, finalDB); err != nil {
		return stats, err
	}
	stats.DBPath = finalDB
	return stats, nil
}
