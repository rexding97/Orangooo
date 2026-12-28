package main

import (
	"context"
	"database/sql"
	"errors"
	"log"
	"net/http"
	"regexp"
	"strings"
	"time"
)

// 账号自助：改密码、看登录着的设备、退出登录、注销账号。

// 对外开放的服务要求新密码至少这么长；自己家里用的服务不管。
const hostedMinPassword = 8

func (a *api) passwordTooShort(password string) bool {
	return a.plan != nil && len([]rune(password)) < hostedMinPassword
}

type ChangePasswordRequest struct {
	OldPassword string `json:"old_password"`
	NewPassword string `json:"new_password"`
}

type DeleteAccountRequest struct {
	Password string `json:"password"`
}

type RevokeDeviceRequest struct {
	ID int64 `json:"id"`
}

type AccountDevice struct {
	ID        int64  `json:"id"`
	Name      string `json:"name"`
	CreatedAt string `json:"created_at"`
	LastSeen  string `json:"last_seen"`
	Current   bool   `json:"current"`
}

type AccountDevicesResponse struct {
	Devices []AccountDevice `json:"devices"`
}

// checkPassword 核对当前密码；不对时已经写好响应。
// 密码不对用 403：App 收到 401 会当成登录过期，把人退出去。
func (a *api) checkPassword(w http.ResponseWriter, user User, password string) bool {
	if !a.passwordLimiter.Allow(user.UUID) {
		writeError(w, http.StatusTooManyRequests, "too_many_attempts")
		return false
	}
	if !verifyPassword(user.PasswordHash, password) {
		writeError(w, http.StatusForbidden, "wrong_password")
		return false
	}
	return true
}

func (a *api) handleChangePassword(w http.ResponseWriter, r *http.Request) {
	auth := authFromRequest(r)
	var req ChangePasswordRequest
	if err := decodeJSONBody(w, r, &req, 1<<16); err != nil || req.NewPassword == "" {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	if a.passwordTooShort(req.NewPassword) {
		writeError(w, http.StatusBadRequest, "password_too_short")
		return
	}
	if !a.checkPassword(w, auth.User, req.OldPassword) {
		return
	}
	if err := a.store.ChangePassword(auth.User.ID, auth.DeviceID, req.NewPassword); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error")
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (a *api) handleAccountDevices(w http.ResponseWriter, r *http.Request) {
	auth := authFromRequest(r)
	devices, err := a.store.AccountDevices(auth.User.ID, auth.DeviceID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error")
		return
	}
	writeJSON(w, http.StatusOK, AccountDevicesResponse{Devices: devices})
}

func (a *api) handleRevokeDevice(w http.ResponseWriter, r *http.Request) {
	var req RevokeDeviceRequest
	if err := decodeJSONBody(w, r, &req, 1<<16); err != nil {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	switch err := a.store.RevokeAccountDevice(authFromRequest(r).User.ID, req.ID); {
	case err == nil:
		writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
	case errors.Is(err, ErrNotFound):
		writeError(w, http.StatusNotFound, "device_not_found")
	default:
		writeError(w, http.StatusInternalServerError, "internal_error")
	}
}

// handleLogout 让这次请求用的登录信息失效。
func (a *api) handleLogout(w http.ResponseWriter, r *http.Request) {
	token, _ := bearerToken(r.Header.Get("Authorization"))
	if err := a.store.RevokeTokenValue(token); err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error")
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (a *api) handleDeleteAccount(w http.ResponseWriter, r *http.Request) {
	auth := authFromRequest(r)
	var req DeleteAccountRequest
	if err := decodeJSONBody(w, r, &req, 1<<16); err != nil {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	if !a.checkPassword(w, auth.User, req.Password) {
		return
	}
	res, err := a.store.DeleteAccount(auth.User.ID)
	if err != nil {
		a.logger.Printf("delete account failed: user=%s err=%v", auth.User.Username, err)
		writeError(w, http.StatusInternalServerError, "internal_error")
		return
	}
	logDeletion(a.logger, auth.User.Username, res)
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func logDeletion(l *log.Logger, username string, res DeletionResult) {
	l.Printf("account deleted: user=%s ledgers=%d left=%d images=%d image_errors=%d",
		username, res.Ledgers, res.Left, res.Images, res.ImageErrors)
}

// ---- 存储 ----

// ChangePassword 换密码，并让其他设备都要重新登录；keepDevice 是正在操作的这台。
func (s *Store) ChangePassword(userID int64, keepDevice, newPassword string) error {
	hash, err := hashPassword(newPassword)
	if err != nil {
		return err
	}
	tx, err := s.db.BeginTx(context.Background(), nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.Exec(`UPDATE users SET password_hash = ? WHERE id = ?`, hash, userID); err != nil {
		return err
	}
	if _, err := tx.Exec(`DELETE FROM devices WHERE user_id = ? AND device_id <> ?`, userID, keepDevice); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) AccountDevices(userID int64, currentDevice string) ([]AccountDevice, error) {
	rows, err := s.db.Query(`SELECT id, name, created_at, last_seen, device_id FROM devices
		WHERE user_id = ? ORDER BY last_seen DESC, id DESC`, userID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]AccountDevice, 0)
	for rows.Next() {
		var d AccountDevice
		var deviceID string
		if err := rows.Scan(&d.ID, &d.Name, &d.CreatedAt, &d.LastSeen, &deviceID); err != nil {
			return nil, err
		}
		d.Current = deviceID == currentDevice
		out = append(out, d)
	}
	return out, rows.Err()
}

// RevokeAccountDevice 只能动自己账号下的设备。
func (s *Store) RevokeAccountDevice(userID, id int64) error {
	res, err := s.db.Exec(`DELETE FROM devices WHERE id = ? AND user_id = ?`, id, userID)
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return ErrNotFound
	}
	return nil
}

func (s *Store) RevokeTokenValue(token string) error {
	_, err := s.db.Exec(`DELETE FROM devices WHERE token_hash = ?`, sha256Hex(token))
	return err
}

// DeletionResult 是注销时实际做了什么。
type DeletionResult struct {
	Ledgers     int // 彻底删掉的账本
	Left        int // 还有别人在用、只是退出的账本
	Images      int // 删掉的图片
	ImageErrors int // 没删掉的图片文件
}

var blobRef = regexp.MustCompile(`[0-9a-f]{64}`)

// DeleteAccount 注销账号，不能恢复：
//   - 只有自己的账本（包括自己以前删掉、还留在库里的）连记录和图片一起删掉；
//   - 和别人共用的账本只是退出，账还在，创建者的身份交给最早加入的人；
//   - 登录信息、邀请码、AI 用量一起删掉。
func (s *Store) DeleteAccount(userID int64) (DeletionResult, error) {
	var res DeletionResult
	tx, err := s.db.BeginTx(context.Background(), nil)
	if err != nil {
		return res, err
	}
	defer tx.Rollback()

	purge, err := queryInt64s(tx, `SELECT lm.ledger_id FROM ledger_members lm WHERE lm.user_id = ?
			AND NOT EXISTS (SELECT 1 FROM ledger_members o WHERE o.ledger_id = lm.ledger_id AND o.user_id <> lm.user_id)
		UNION SELECT id FROM ledgers WHERE deleted_at IS NOT NULL AND deleted_by = ?`, userID, userID)
	if err != nil {
		return res, err
	}
	shared, err := queryInt64s(tx, `SELECT lm.ledger_id FROM ledger_members lm WHERE lm.user_id = ?
		AND EXISTS (SELECT 1 FROM ledger_members o WHERE o.ledger_id = lm.ledger_id AND o.user_id <> lm.user_id)`, userID)
	if err != nil {
		return res, err
	}

	for _, id := range shared {
		if err := leaveLedgerTx(tx, id, userID); err != nil {
			return res, err
		}
	}
	for _, q := range []string{
		`DELETE FROM ledger_invites WHERE created_by = ?`,
		`DELETE FROM ledger_members WHERE user_id = ?`,
		`DELETE FROM ledger_past_members WHERE user_id = ?`,
		`DELETE FROM ai_usage WHERE scope = 'user:' || ?`,
		`DELETE FROM users WHERE id = ?`, // 登录信息（devices）跟着一起删
	} {
		if _, err := tx.Exec(q, userID); err != nil {
			return res, err
		}
	}
	images, err := purgeLedgersTx(tx, purge)
	if err != nil {
		return res, err
	}
	if err := tx.Commit(); err != nil {
		return res, err
	}

	// 提交后不能回报注销失败。即使此时进程退出，清理任务也已持久化。
	if len(images) > 0 {
		res.Images, res.ImageErrors, err = s.cleanupBlobs(images)
		if err != nil {
			res.Images = 0
			res.ImageErrors = len(images)
		}
	}
	res.Ledgers, res.Left = len(purge), len(shared)
	return res, nil
}

// purgeLedgersTx 彻底删掉这几本账，并在同一事务里登记只有它们用到的图片。提交后由 cleanupBlobs 删文件。
func purgeLedgersTx(tx *sql.Tx, ledgers []int64) ([]string, error) {
	images, err := blobsOnlyIn(tx, ledgers)
	if err != nil {
		return nil, err
	}
	for _, id := range ledgers {
		for _, q := range []string{
			`DELETE FROM ledger_invites WHERE ledger_id = ?`,
			`DELETE FROM ledger_past_members WHERE ledger_id = ?`,
			`DELETE FROM ledger_blobs WHERE ledger_id = ?`,
			`DELETE FROM records WHERE ledger_id = ?`,
			`DELETE FROM ledgers WHERE id = ?`,
		} {
			if _, err := tx.Exec(q, id); err != nil {
				return nil, err
			}
		}
	}
	for _, sha := range images {
		if _, err := tx.Exec("INSERT OR IGNORE INTO pending_blob_deletions (sha256) VALUES (?)", sha); err != nil {
			return nil, err
		}
	}
	return images, nil
}

// 用户删掉的账本留 14 天，误删时管理员还能找回，到期彻底清除。
const deletedLedgerRetention = 14 * 24 * time.Hour

// purgeDeletedLedgers 清除到期的已删除账本。升级到 v10 以前删的，从升级那天起算。
func (s *Store) purgeDeletedLedgers(now time.Time) (int, error) {
	tx, err := s.db.Begin()
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	cutoff := now.UTC().Add(-deletedLedgerRetention).Format(isoMillisLayout)
	expired, err := queryInt64s(tx, `SELECT id FROM ledgers l WHERE deleted_at <= ?
		AND (SELECT applied_at FROM schema_migrations WHERE version = 10) <= ?
		AND NOT EXISTS (SELECT 1 FROM ledger_members m WHERE m.ledger_id = l.id)
		AND NOT EXISTS (SELECT 1 FROM users u WHERE u.ledger_id = l.id)`, cutoff, cutoff)
	if err != nil || len(expired) == 0 {
		return 0, err
	}
	if _, err := purgeLedgersTx(tx, expired); err != nil {
		return 0, err
	}
	return len(expired), tx.Commit()
}

// blobsOnlyIn 找出只有这几本账用到的图片。
func blobsOnlyIn(tx *sql.Tx, ledgers []int64) ([]string, error) {
	if len(ledgers) == 0 {
		return nil, nil
	}
	purge := map[int64]bool{}
	for _, id := range ledgers {
		purge[id] = true
	}
	mine, others := map[string]bool{}, map[string]bool{}
	scan := func(query string, each func(ledgerID int64, text string)) error {
		rows, err := tx.Query(query)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id int64
			var text string
			if err := rows.Scan(&id, &text); err != nil {
				return err
			}
			each(id, text)
		}
		return rows.Err()
	}
	if err := scan(`SELECT ledger_id, sha256 FROM ledger_blobs`, func(id int64, sha string) {
		if purge[id] {
			mine[sha] = true
		} else {
			others[sha] = true
		}
	}); err != nil {
		return nil, err
	}
	if len(mine) == 0 {
		return nil, nil
	}
	// 老数据和命令行导入的图标没有登记归属，要看别的账本的记录里有没有提到。
	if err := scan(`SELECT ledger_id, data_json FROM records`, func(id int64, text string) {
		if purge[id] {
			return
		}
		for _, sha := range blobRef.FindAllString(text, -1) {
			others[sha] = true
		}
	}); err != nil {
		return nil, err
	}
	out := make([]string, 0, len(mine))
	for sha := range mine {
		// 名字要拼进文件路径，不像图片编号的一律不碰。
		if !others[sha] && len(sha) == 64 && blobRef.MatchString(sha) {
			out = append(out, sha)
		}
	}
	return out, nil
}

func queryInt64s(tx *sql.Tx, query string, args ...any) ([]int64, error) {
	rows, err := tx.Query(query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []int64
	for rows.Next() {
		var v int64
		if err := rows.Scan(&v); err != nil {
			return nil, err
		}
		out = append(out, v)
	}
	return out, rows.Err()
}

// DeleteUser 给管理员用：按用户名注销，规则和 App 里自己注销一样。
func (s *Store) DeleteUser(username string) (DeletionResult, error) {
	u, err := getUserByUsername(s.db, strings.TrimSpace(username))
	if err != nil {
		return DeletionResult{}, err
	}
	return s.DeleteAccount(u.ID)
}
