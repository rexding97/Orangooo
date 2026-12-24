package main

import (
	"crypto/rand"
	"database/sql"
	"errors"
	"fmt"
	"strings"
	"time"
)

// 注册邀请码。只有等级文件里写了 "require_invite": true 的公开服务才用：
// 没有邀请码不能注册。它和「邀请家人加入账本」的邀请码是两回事。

var ErrInvalidInvite = errors.New("invalid invite")

// RegisterInvite 是一个注册邀请码。
type RegisterInvite struct {
	Code      string
	MaxUses   int
	Used      int
	Tier      string
	Note      string
	CreatedAt string
	ExpiresAt string
}

// 去掉了容易看错的 0 O 1 I L。
const inviteAlphabet = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"

func newInviteCode() (string, error) {
	buf := make([]byte, 10)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	for i, b := range buf {
		buf[i] = inviteAlphabet[int(b)%len(inviteAlphabet)]
	}
	return string(buf), nil
}

// normalizeInvite 让用户怎么抄都行：不分大小写，空格和横线不算。
func normalizeInvite(code string) string {
	code = strings.ToUpper(strings.TrimSpace(code))
	return strings.NewReplacer(" ", "", "-", "").Replace(code)
}

// AddRegisterInvite 新建一个邀请码。days 为 0 表示不过期；tier 为空表示用默认等级。
func (s *Store) AddRegisterInvite(maxUses, days int, tier, note string) (RegisterInvite, error) {
	if maxUses < 1 || days < 0 {
		return RegisterInvite{}, errors.New("uses must be at least 1 and days must not be negative")
	}
	code, err := newInviteCode()
	if err != nil {
		return RegisterInvite{}, err
	}
	inv := RegisterInvite{Code: code, MaxUses: maxUses, Tier: strings.TrimSpace(tier), Note: strings.TrimSpace(note), CreatedAt: nowISO()}
	var expires any
	if days > 0 {
		inv.ExpiresAt = time.Now().UTC().Add(time.Duration(days) * 24 * time.Hour).Format(isoMillisLayout)
		expires = inv.ExpiresAt
	}
	_, err = s.db.Exec(`INSERT INTO register_invites(code, max_uses, used, tier, note, created_at, expires_at)
		VALUES (?, ?, 0, ?, ?, ?, ?)`, inv.Code, inv.MaxUses, inv.Tier, inv.Note, inv.CreatedAt, expires)
	return inv, err
}

func (s *Store) ListRegisterInvites() ([]RegisterInvite, error) {
	rows, err := s.db.Query(`SELECT code, max_uses, used, tier, note, created_at, COALESCE(expires_at, '')
		FROM register_invites ORDER BY created_at`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []RegisterInvite
	for rows.Next() {
		var r RegisterInvite
		if err := rows.Scan(&r.Code, &r.MaxUses, &r.Used, &r.Tier, &r.Note, &r.CreatedAt, &r.ExpiresAt); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// RevokeRegisterInvite 作废一个邀请码；已经用它注册的账号不受影响。
func (s *Store) RevokeRegisterInvite(code string) error {
	res, err := s.db.Exec(`DELETE FROM register_invites WHERE code = ?`, normalizeInvite(code))
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return ErrNotFound
	}
	return nil
}

// useRegisterInvite 占用一次邀请码，返回它带的等级。用完、过期或不存在都是 ErrInvalidInvite。
func (s *Store) useRegisterInvite(code string) (string, error) {
	code = normalizeInvite(code)
	if code == "" {
		return "", ErrInvalidInvite
	}
	var tier string
	err := s.db.QueryRow(`UPDATE register_invites SET used = used + 1
		WHERE code = ? AND used < max_uses AND (expires_at IS NULL OR expires_at > ?)
		RETURNING tier`, code, nowISO()).Scan(&tier)
	if errors.Is(err, sql.ErrNoRows) {
		return "", ErrInvalidInvite
	}
	return tier, err
}

// RegisterWithInvite 凭邀请码注册。注册没成功（比如用户名被占）时把这一次还回去。
func (s *Store) RegisterWithInvite(invite, username, display, password, ledgerName, deviceID, deviceName string) (string, User, Ledger, error) {
	tier, err := s.useRegisterInvite(invite)
	if err != nil {
		return "", User{}, Ledger{}, err
	}
	token, user, ledger, err := s.Register(username, display, password, ledgerName, deviceID, deviceName)
	if err != nil {
		_, _ = s.db.Exec(`UPDATE register_invites SET used = used - 1 WHERE code = ? AND used > 0`, normalizeInvite(invite))
		return "", User{}, Ledger{}, err
	}
	if tier != "" {
		if err := s.SetUserTier(user.Username, tier); err != nil {
			return "", User{}, Ledger{}, fmt.Errorf("set tier: %w", err)
		}
	}
	return token, user, ledger, nil
}
