package main

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"
)

// LedgerSession is a user's active membership in a ledger after create/switch/join.
type LedgerSession struct {
	User       User
	Ledger     Ledger
	MemberUUID string
	Role       string
}

func createUniqueLedgerTx(tx *sql.Tx, desiredName string) (Ledger, error) {
	base := strings.TrimSpace(desiredName)
	if base == "" {
		base = "我的账本"
	}
	if len([]rune(base)) > 90 {
		base = string([]rune(base)[:90])
	}
	name := base
	for i := 2; i < 1000; i++ {
		var id int64
		err := tx.QueryRow(`SELECT id FROM ledgers WHERE name = ?`, name).Scan(&id)
		if errors.Is(err, sql.ErrNoRows) {
			break
		}
		if err != nil {
			return Ledger{}, err
		}
		name = fmt.Sprintf("%s (%d)", base, i)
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
	return Ledger{ID: id, UUID: uuid, Name: name}, nil
}

// createMemberRecordTx adds a members record into the ledger's sync log.
func createMemberRecordTx(tx *sql.Tx, ledger Ledger, display string) (string, error) {
	var memberCount int64
	if err := tx.QueryRow(`SELECT COUNT(*) FROM records
		WHERE ledger_id = ? AND table_name = 'members' AND deleted_at IS NULL`, ledger.ID).
		Scan(&memberCount); err != nil {
		return "", err
	}
	memberUUID := newUUID()
	now := nowISO()
	seq, err := nextSeqTx(tx, ledger.ID)
	if err != nil {
		return "", err
	}
	data, err := json.Marshal(struct {
		Name       string `json:"name"`
		ColorSlot  int    `json:"color_slot"`
		LedgerUUID string `json:"ledger_uuid"`
	}{
		Name:       display,
		ColorSlot:  int(memberCount % 4),
		LedgerUUID: ledger.UUID,
	})
	if err != nil {
		return "", err
	}
	if _, err := tx.Exec(`INSERT INTO records
		(ledger_id, table_name, uuid, rev, updated_at, device_id, deleted_at, data_json, seq)
		VALUES (?, 'members', ?, 1, ?, 'server', NULL, ?, ?)`,
		ledger.ID, memberUUID, now, string(data), seq); err != nil {
		return "", err
	}
	return memberUUID, nil
}

// Register creates a new self-serve account with its own ledger and logs it in.
func (s *Store) Register(username, display, password, ledgerName, deviceID, deviceName string) (string, User, Ledger, error) {
	username, display, ledgerName, err := validateUserInput(username, display, ledgerName, password)
	if err != nil {
		return "", User{}, Ledger{}, err
	}
	if strings.TrimSpace(deviceID) == "" {
		return "", User{}, Ledger{}, errors.New("device_id is required")
	}
	pwHash, err := hashPassword(password)
	if err != nil {
		return "", User{}, Ledger{}, err
	}
	tx, err := s.db.BeginTx(context.Background(), nil)
	if err != nil {
		return "", User{}, Ledger{}, err
	}
	defer tx.Rollback()

	var existing int64
	err = tx.QueryRow(`SELECT id FROM users WHERE username = ?`, username).Scan(&existing)
	if err == nil {
		return "", User{}, Ledger{}, fmt.Errorf("%w: username already exists", ErrConflict)
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return "", User{}, Ledger{}, err
	}
	ledger, err := createUniqueLedgerTx(tx, ledgerName)
	if err != nil {
		return "", User{}, Ledger{}, err
	}
	memberUUID, err := createMemberRecordTx(tx, ledger, display)
	if err != nil {
		return "", User{}, Ledger{}, err
	}
	now := nowISO()
	userUUID := newUUID()
	res, err := tx.Exec(`INSERT INTO users
		(uuid, username, display, password_hash, member_uuid, ledger_id, created_at)
		VALUES (?, ?, ?, ?, ?, ?, ?)`,
		userUUID, username, display, pwHash, memberUUID, ledger.ID, now)
	if err != nil {
		return "", User{}, Ledger{}, err
	}
	userID, err := res.LastInsertId()
	if err != nil {
		return "", User{}, Ledger{}, err
	}
	if _, err := tx.Exec(`INSERT INTO ledger_members (ledger_id, user_id, member_uuid, role, joined_at)
		VALUES (?, ?, ?, 'owner', ?)`, ledger.ID, userID, memberUUID, now); err != nil {
		return "", User{}, Ledger{}, err
	}
	if err := tx.Commit(); err != nil {
		return "", User{}, Ledger{}, err
	}
	return s.Login(username, password, deviceID, deviceName)
}

// ledgerNameSQL 取账本现在的名字（表别名须为 l）。改名走普通同步记录，ledgers.name
// 只是创建时的名字，还兼作唯一键，不能跟着改。
const ledgerNameSQL = `COALESCE((SELECT NULLIF(TRIM(json_extract(r.data_json, '$.name')), '')
	FROM records r WHERE r.ledger_id = l.id AND r.table_name = 'ledgers' AND r.uuid = l.uuid
	AND r.deleted_at IS NULL), l.name)`

// ListLedgers returns every ledger the user belongs to.
func (s *Store) ListLedgers(userID int64) ([]LedgerSummary, error) {
	rows, err := s.db.Query(`SELECT l.uuid, `+ledgerNameSQL+`, lm.member_uuid, lm.role,
			(SELECT COUNT(*) FROM ledger_members m2 WHERE m2.ledger_id = l.id),
			CASE WHEN u.ledger_id = l.id THEN 1 ELSE 0 END,
			(SELECT COUNT(*) FROM records r WHERE r.ledger_id = l.id AND r.table_name = 'bills' AND r.deleted_at IS NULL)
		FROM ledger_members lm
		JOIN ledgers l ON l.id = lm.ledger_id
		JOIN users u ON u.id = lm.user_id
		WHERE lm.user_id = ?
		ORDER BY CASE WHEN u.ledger_id = l.id THEN 0 ELSE 1 END, lm.joined_at, l.id`, userID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]LedgerSummary, 0)
	for rows.Next() {
		var r LedgerSummary
		var active int
		if err := rows.Scan(&r.UUID, &r.Name, &r.MemberUUID, &r.Role, &r.MemberCount, &active, &r.BillCount); err != nil {
			return nil, err
		}
		r.Active = active == 1
		out = append(out, r)
	}
	return out, rows.Err()
}

func (s *Store) CreateLedger(user User, name string) (LedgerSession, error) {
	name = strings.TrimSpace(name)
	if name == "" || len([]rune(name)) > 100 {
		return LedgerSession{}, errors.New("ledger name must be 1-100 characters")
	}
	tx, err := s.db.BeginTx(context.Background(), nil)
	if err != nil {
		return LedgerSession{}, err
	}
	defer tx.Rollback()
	ledger, err := createUniqueLedgerTx(tx, name)
	if err != nil {
		return LedgerSession{}, err
	}
	memberUUID, err := createMemberRecordTx(tx, ledger, user.Display)
	if err != nil {
		return LedgerSession{}, err
	}
	now := nowISO()
	if _, err := tx.Exec(`INSERT INTO ledger_members (ledger_id, user_id, member_uuid, role, joined_at)
		VALUES (?, ?, ?, 'owner', ?)`, ledger.ID, user.ID, memberUUID, now); err != nil {
		return LedgerSession{}, err
	}
	if _, err := tx.Exec(`UPDATE users SET ledger_id = ?, member_uuid = ? WHERE id = ?`, ledger.ID, memberUUID, user.ID); err != nil {
		return LedgerSession{}, err
	}
	if err := tx.Commit(); err != nil {
		return LedgerSession{}, err
	}
	user.LedgerID = ledger.ID
	user.MemberUUID = memberUUID
	return LedgerSession{User: user, Ledger: ledger, MemberUUID: memberUUID, Role: "owner"}, nil
}

func (s *Store) SwitchLedger(user User, ledgerUUID string) (LedgerSession, error) {
	ledgerUUID = strings.TrimSpace(ledgerUUID)
	if ledgerUUID == "" {
		return LedgerSession{}, ErrNotFound
	}
	tx, err := s.db.BeginTx(context.Background(), nil)
	if err != nil {
		return LedgerSession{}, err
	}
	defer tx.Rollback()
	var ledger Ledger
	err = tx.QueryRow(`SELECT l.id, l.uuid, `+ledgerNameSQL+`, l.max_seq
		FROM ledger_members lm JOIN ledgers l ON l.id = lm.ledger_id
		WHERE lm.user_id = ? AND l.uuid = ?`, user.ID, ledgerUUID).
		Scan(&ledger.ID, &ledger.UUID, &ledger.Name, &ledger.MaxSeq)
	if errors.Is(err, sql.ErrNoRows) {
		return LedgerSession{}, ErrNotFound
	}
	if err != nil {
		return LedgerSession{}, err
	}
	var memberUUID, role string
	if err := tx.QueryRow(`SELECT member_uuid, role FROM ledger_members WHERE ledger_id = ? AND user_id = ?`,
		ledger.ID, user.ID).Scan(&memberUUID, &role); err != nil {
		return LedgerSession{}, err
	}
	if _, err := tx.Exec(`UPDATE users SET ledger_id = ?, member_uuid = ? WHERE id = ?`, ledger.ID, memberUUID, user.ID); err != nil {
		return LedgerSession{}, err
	}
	if err := tx.Commit(); err != nil {
		return LedgerSession{}, err
	}
	user.LedgerID = ledger.ID
	user.MemberUUID = memberUUID
	return LedgerSession{User: user, Ledger: ledger, MemberUUID: memberUUID, Role: role}, nil
}

// AuthForLedger 把登录身份换成用户在指定账本里的身份，不改动账号的当前账本。
// 不是成员、账本不存在或已删除时都返回 ErrNotFound。
func (s *Store) AuthForLedger(auth Auth, ledgerUUID string) (Auth, error) {
	err := s.db.QueryRow(`SELECT l.id, l.uuid, l.name, l.max_seq, lm.member_uuid
		FROM ledger_members lm JOIN ledgers l ON l.id = lm.ledger_id
		WHERE lm.user_id = ? AND l.uuid = ? AND l.deleted_at IS NULL`, auth.User.ID, strings.TrimSpace(ledgerUUID)).
		Scan(&auth.Ledger.ID, &auth.Ledger.UUID, &auth.Ledger.Name, &auth.Ledger.MaxSeq, &auth.User.MemberUUID)
	if errors.Is(err, sql.ErrNoRows) {
		return Auth{}, ErrNotFound
	}
	if err != nil {
		return Auth{}, err
	}
	auth.User.LedgerID = auth.Ledger.ID
	return auth, nil
}

func randomInviteCode() (string, error) {
	const alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
	b := make([]byte, 8)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	for i := range b {
		b[i] = alphabet[int(b[i])%len(alphabet)]
	}
	return string(b), nil
}

const inviteTTL = 7 * 24 * time.Hour

func (s *Store) ShareLedger(user User) (string, error) {
	ledger, err := getLedgerByID(s.db, user.LedgerID)
	if err != nil {
		return "", err
	}
	now := nowISO()
	var existing string
	err = s.db.QueryRow(`SELECT code FROM ledger_invites
		WHERE ledger_id = ? AND (expires_at IS NULL OR expires_at > ?)
		ORDER BY created_at DESC LIMIT 1`, ledger.ID, now).Scan(&existing)
	if err == nil && existing != "" {
		return existing, nil
	}
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return "", err
	}
	expiresAt := time.Now().UTC().Add(inviteTTL).Format(isoMillisLayout)
	for i := 0; i < 10; i++ {
		code, err := randomInviteCode()
		if err != nil {
			return "", err
		}
		_, err = s.db.Exec(`INSERT INTO ledger_invites (code, ledger_id, created_by, created_at, expires_at) VALUES (?, ?, ?, ?, ?)`,
			code, ledger.ID, user.ID, now, expiresAt)
		if err == nil {
			return code, nil
		}
	}
	return "", errors.New("could not generate invite code")
}

func (s *Store) JoinLedger(user User, code string) (LedgerSession, error) {
	code = strings.ToUpper(strings.TrimSpace(code))
	if code == "" {
		return LedgerSession{}, ErrNotFound
	}
	var ledgerID int64
	var expiresAt sql.NullString
	err := s.db.QueryRow(`SELECT ledger_id, expires_at FROM ledger_invites WHERE code = ?`, code).Scan(&ledgerID, &expiresAt)
	if errors.Is(err, sql.ErrNoRows) {
		return LedgerSession{}, ErrNotFound
	}
	if err != nil {
		return LedgerSession{}, err
	}
	if expiresAt.Valid && strings.TrimSpace(expiresAt.String) != "" {
		exp, err := time.Parse(isoMillisLayout, expiresAt.String)
		if err != nil {
			return LedgerSession{}, ErrNotFound
		}
		if !time.Now().UTC().Before(exp) {
			return LedgerSession{}, ErrNotFound
		}
	}
	tx, err := s.db.BeginTx(context.Background(), nil)
	if err != nil {
		return LedgerSession{}, err
	}
	defer tx.Rollback()
	ledger, err := getLedgerByIDTx(tx, ledgerID)
	if err != nil {
		return LedgerSession{}, err
	}
	var memberUUID, role string
	err = tx.QueryRow(`SELECT member_uuid, role FROM ledger_members WHERE ledger_id = ? AND user_id = ?`, ledger.ID, user.ID).
		Scan(&memberUUID, &role)
	if errors.Is(err, sql.ErrNoRows) {
		err = tx.QueryRow(`SELECT member_uuid FROM ledger_past_members WHERE ledger_id = ? AND user_id = ?`, ledger.ID, user.ID).
			Scan(&memberUUID)
		if errors.Is(err, sql.ErrNoRows) {
			memberUUID, err = createMemberRecordTx(tx, ledger, user.Display)
		}
		if err != nil {
			return LedgerSession{}, err
		}
		role = "member"
		if _, err := tx.Exec(`INSERT INTO ledger_members (ledger_id, user_id, member_uuid, role, joined_at)
			VALUES (?, ?, ?, ?, ?)`, ledger.ID, user.ID, memberUUID, role, nowISO()); err != nil {
			return LedgerSession{}, err
		}
	} else if err != nil {
		return LedgerSession{}, err
	}
	if _, err := tx.Exec(`UPDATE users SET ledger_id = ?, member_uuid = ? WHERE id = ?`, ledger.ID, memberUUID, user.ID); err != nil {
		return LedgerSession{}, err
	}
	if err := tx.Commit(); err != nil {
		return LedgerSession{}, err
	}
	user.LedgerID = ledger.ID
	user.MemberUUID = memberUUID
	return LedgerSession{User: user, Ledger: ledger, MemberUUID: memberUUID, Role: role}, nil
}

var (
	// ErrLedgerActive：正在使用的账本不能删除或退出，要先切换到别的。
	ErrLedgerActive = errors.New("ledger is active")
	// ErrLedgerHasMembers：还有其他成员的账本不能删除，否则会把别人的账一起删掉。
	ErrLedgerHasMembers = errors.New("ledger has other members")
	// ErrLastMember：只剩自己时不能退出（退出后谁都进不去），应当删除。
	ErrLastMember = errors.New("last member cannot leave")
)

// removableLedgerTx 找到用户所在、且当前没在用的账本，返回成员数。
func removableLedgerTx(tx *sql.Tx, userID int64, ledgerUUID string) (ledgerID int64, members int, err error) {
	var activeID int64
	err = tx.QueryRow(`SELECT l.id, u.ledger_id, (SELECT COUNT(*) FROM ledger_members m WHERE m.ledger_id = l.id)
		FROM ledger_members lm JOIN ledgers l ON l.id = lm.ledger_id JOIN users u ON u.id = lm.user_id
		WHERE lm.user_id = ? AND l.uuid = ?`, userID, strings.TrimSpace(ledgerUUID)).Scan(&ledgerID, &activeID, &members)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, 0, ErrNotFound
	}
	if err == nil && activeID == ledgerID {
		err = ErrLedgerActive
	}
	return ledgerID, members, err
}

// DeleteLedger 删除只有自己一个成员的账本：打上删除标记并解除成员关系，数据保留 14 天后由 purgeDeletedLedgers 清除。
func (s *Store) DeleteLedger(user User, ledgerUUID string) error {
	tx, err := s.db.BeginTx(context.Background(), nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	id, members, err := removableLedgerTx(tx, user.ID, ledgerUUID)
	if err != nil {
		return err
	}
	if members > 1 {
		return ErrLedgerHasMembers
	}
	if _, err := tx.Exec(`UPDATE ledgers SET deleted_by = ? WHERE id = ?`, user.ID, id); err != nil {
		return err
	}
	for _, q := range []string{
		// 改名是为了让出原来的名字（name 有唯一约束），以后还能新建同名账本。
		`UPDATE ledgers SET deleted_at = '` + nowISO() + `', name = name || ' #已删除-' || substr(uuid, 1, 8) WHERE id = ?`,
		`INSERT OR REPLACE INTO ledger_past_members (ledger_id, user_id, member_uuid)
			SELECT ledger_id, user_id, member_uuid FROM ledger_members WHERE ledger_id = ?`,
		`DELETE FROM ledger_members WHERE ledger_id = ?`,
		`DELETE FROM ledger_invites WHERE ledger_id = ?`,
	} {
		if _, err := tx.Exec(q, id); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// LeaveLedger 退出一本还有其他成员的账本，别人不受影响；之后凭邀请码可以再加入。
func (s *Store) LeaveLedger(user User, ledgerUUID string) error {
	tx, err := s.db.BeginTx(context.Background(), nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	id, members, err := removableLedgerTx(tx, user.ID, ledgerUUID)
	if err != nil {
		return err
	}
	if members <= 1 {
		return ErrLastMember
	}
	if err := leaveLedgerTx(tx, id, user.ID); err != nil {
		return err
	}
	return tx.Commit()
}

// leaveLedgerTx 让一个人离开还有别人的账本；记下成员身份，再次加入时沿用。
func leaveLedgerTx(tx *sql.Tx, id, userID int64) error {
	var role string
	if err := tx.QueryRow(`SELECT role FROM ledger_members WHERE ledger_id = ? AND user_id = ?`, id, userID).Scan(&role); err != nil {
		return err
	}
	if _, err := tx.Exec(`INSERT OR REPLACE INTO ledger_past_members (ledger_id, user_id, member_uuid)
		SELECT ledger_id, user_id, member_uuid FROM ledger_members WHERE ledger_id = ? AND user_id = ?`, id, userID); err != nil {
		return err
	}
	if _, err := tx.Exec(`DELETE FROM ledger_members WHERE ledger_id = ? AND user_id = ?`, id, userID); err != nil {
		return err
	}
	if role == "owner" {
		// 创建者退出后，交给最早加入的人。
		if _, err := tx.Exec(`UPDATE ledger_members SET role = 'owner' WHERE ledger_id = ? AND user_id =
			(SELECT user_id FROM ledger_members WHERE ledger_id = ? ORDER BY joined_at, user_id LIMIT 1)`, id, id); err != nil {
			return err
		}
	}
	return nil
}

func getLedgerByIDTx(tx *sql.Tx, id int64) (Ledger, error) {
	var l Ledger
	err := tx.QueryRow(`SELECT l.id, l.uuid, `+ledgerNameSQL+`, l.max_seq FROM ledgers l WHERE l.id = ?`, id).
		Scan(&l.ID, &l.UUID, &l.Name, &l.MaxSeq)
	if errors.Is(err, sql.ErrNoRows) {
		return Ledger{}, ErrNotFound
	}
	return l, err
}

// keep time import used in tests/other files.
var _ = time.Now
