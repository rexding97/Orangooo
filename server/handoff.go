package main

import (
	"bytes"
	"database/sql"
	"encoding/json"
	"errors"
	"net/http"
	"reflect"
	"strconv"
)

// 独立路径让旧服务器明确拒绝接管，不会忽略额外字段后执行普通推送。
type handoffScope struct {
	UserUUID   string `json:"user_uuid"`
	MemberUUID string `json:"member_uuid"`
	LedgerUUID string `json:"ledger_uuid"`
	Epoch      string `json:"epoch"`
	MaxSeq     int64  `json:"max_seq"`
}

type handoffGuard struct {
	auth  Auth
	scope handoffScope
}

var errHandoffChanged = errors.New("handoff_scope_changed")
var errHandoffConflict = errors.New("handoff_conflict")

// 查询身份、成员关系、数据库代号和进度使用与记录相同的事务。
func readHandoffScope(tx *sql.Tx, auth Auth) (handoffScope, error) {
	var scope handoffScope
	err := tx.QueryRow(`SELECT u.uuid, lm.member_uuid, l.uuid, m.value, l.max_seq
 FROM ledger_members lm JOIN users u ON lm.user_id=u.id
 JOIN ledgers l ON l.id=lm.ledger_id
 JOIN server_meta m ON m.key='epoch'
 WHERE u.id=? AND l.id=? AND l.deleted_at IS NULL`, auth.User.ID, auth.Ledger.ID).
		Scan(&scope.UserUUID, &scope.MemberUUID, &scope.LedgerUUID, &scope.Epoch, &scope.MaxSeq)
	if errors.Is(err, sql.ErrNoRows) {
		return scope, errHandoffChanged
	}
	if err != nil {
		return scope, err
	}
	if scope.Epoch == "" || scope.UserUUID != auth.User.UUID || scope.MemberUUID != auth.User.MemberUUID || scope.LedgerUUID != auth.Ledger.UUID {
		return scope, errHandoffChanged
	}
	return scope, nil
}

func sameHandoffRecord(a, b Record) bool {
	if a.Rev != b.Rev || !reflect.DeepEqual(a.DeletedAt, b.DeletedAt) {
		return false
	}
	// 忽略 JSON 对象字段顺序，但不能把大整数舍入为相同的浮点数。
	var left, right any
	decode := func(data []byte, v *any) error {
		dec := json.NewDecoder(bytes.NewReader(data))
		dec.UseNumber()
		return dec.Decode(v)
	}
	return decode(a.Data, &left) == nil && decode(b.Data, &right) == nil && reflect.DeepEqual(left, right)
}

func handoffError(w http.ResponseWriter, err error) {
	if errors.Is(err, errHandoffChanged) || errors.Is(err, errHandoffConflict) {
		writeError(w, http.StatusConflict, err.Error())
	} else {
		writeError(w, http.StatusInternalServerError, "internal_error")
	}
}

func (a *api) handleHandoffPull(w http.ResponseWriter, r *http.Request) {
	since, err := strconv.ParseInt(r.URL.Query().Get("since"), 10, 64)
	if r.Header.Get(ledgerHeader) == "" || err != nil || since < 0 {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	auth := authFromRequest(r)
	tx, err := a.store.db.Begin()
	if err != nil {
		handoffError(w, err)
		return
	}
	defer tx.Rollback()
	scope, err := readHandoffScope(tx, auth)
	if err != nil {
		handoffError(w, err)
		return
	}
	if since > scope.MaxSeq {
		handoffError(w, errHandoffChanged)
		return
	}
	rows, next, more, err := pullRecords(tx, auth.Ledger.ID, since, MaxPullLimit)
	if err != nil {
		handoffError(w, err)
		return
	}
	if err := tx.Commit(); err != nil {
		handoffError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, struct {
		handoffScope
		Records []PulledRecord `json:"records"`
		Next    int64          `json:"next_since"`
		More    bool           `json:"has_more"`
	}{scope, rows, next, more})
}

func (a *api) handleHandoffPush(w http.ResponseWriter, r *http.Request) {
	var req struct {
		PushRequest
		Scope handoffScope `json:"scope"`
	}
	if r.Header.Get(ledgerHeader) == "" || decodeJSONBody(w, r, &req, 32<<20) != nil || len(req.Records) > MaxBatchRecords || req.Scope.Epoch == "" {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	for i := range req.Records {
		// 不允许旧操作缺少来源时回退到当前登录设备。
		if err := normalizeRecord(&req.Records[i], ""); err != nil {
			writeError(w, http.StatusBadRequest, "invalid_record")
			return
		}
	}
	auth := authFromRequest(r)
	result, err := a.store.push(auth.Ledger.ID, req.Records, &handoffGuard{auth, req.Scope})
	if err != nil {
		handoffError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, result)
}
