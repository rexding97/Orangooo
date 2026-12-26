package main

import (
	"errors"
	"net/http"
	"strings"
)

func userInfoOf(u User) UserInfo {
	return UserInfo{
		UUID:       u.UUID,
		Username:   u.Username,
		Display:    u.Display,
		MemberUUID: u.MemberUUID,
	}
}

func ledgerInfoOf(l Ledger) LedgerInfo {
	return LedgerInfo{UUID: l.UUID, Name: l.Name}
}

func (a *api) handleRegister(w http.ResponseWriter, r *http.Request) {
	if a.closedRegistration {
		writeError(w, http.StatusForbidden, "registration_closed")
		return
	}
	var req RegisterRequest
	if err := decodeJSONBody(w, r, &req, 1<<20); err != nil {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	display := strings.TrimSpace(req.Display)
	if display == "" {
		display = strings.TrimSpace(req.Username)
	}
	ledgerName := strings.TrimSpace(req.LedgerName)
	if ledgerName == "" {
		ledgerName = display + "的账本"
	}
	if a.passwordTooShort(req.Password) {
		writeError(w, http.StatusBadRequest, "password_too_short")
		return
	}
	if !a.registerLimiter.Allow("register|" + requestClientIP(r)) {
		writeError(w, http.StatusTooManyRequests, "too_many_attempts")
		return
	}
	var (
		token  string
		user   User
		ledger Ledger
		err    error
	)
	if a.plan != nil && a.plan.RequireInvite {
		token, user, ledger, err = a.store.RegisterWithInvite(
			req.InviteCode, req.Username, display, req.Password, ledgerName, req.DeviceID, req.DeviceName,
		)
	} else {
		token, user, ledger, err = a.store.Register(
			req.Username, display, req.Password, ledgerName, req.DeviceID, req.DeviceName,
		)
	}
	if err != nil {
		switch {
		case errors.Is(err, ErrInvalidInvite):
			// 没填和填错给不同的提示；次数由上面的限流挡住，猜不出来。
			if strings.TrimSpace(req.InviteCode) == "" {
				writeError(w, http.StatusForbidden, "invite_required")
			} else {
				writeError(w, http.StatusForbidden, "invalid_invite")
			}
		case errors.Is(err, ErrConflict):
			writeError(w, http.StatusConflict, "username_taken")
		case errors.Is(err, ErrInvalidCredentials):
			writeError(w, http.StatusUnauthorized, "unauthorized")
		default:
			writeError(w, http.StatusBadRequest, "bad_request")
		}
		return
	}
	if info, _ := r.Context().Value(logInfoKey).(*requestLogInfo); info != nil {
		info.user = user.Username
	}
	writeJSON(w, http.StatusOK, LoginResponse{
		Token:  token,
		User:   userInfoOf(user),
		Ledger: ledgerInfoOf(ledger),
	})
}

func (a *api) handleLedgers(w http.ResponseWriter, r *http.Request) {
	auth := authFromRequest(r)
	ledgers, err := a.store.ListLedgers(auth.User.ID)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error")
		return
	}
	writeJSON(w, http.StatusOK, LedgerListResponse{Ledgers: ledgers})
}

func (a *api) handleCreateLedger(w http.ResponseWriter, r *http.Request) {
	auth := authFromRequest(r)
	var req CreateLedgerRequest
	if err := decodeJSONBody(w, r, &req, 1<<20); err != nil {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	session, err := a.store.CreateLedger(auth.User, req.Name)
	if err != nil {
		if errors.Is(err, ErrConflict) {
			writeError(w, http.StatusConflict, "conflict")
		} else {
			writeError(w, http.StatusBadRequest, "bad_request")
		}
		return
	}
	writeJSON(w, http.StatusOK, LedgerSessionResponse{
		User:   userInfoOf(session.User),
		Ledger: ledgerInfoOf(session.Ledger),
	})
}

func (a *api) handleSwitchLedger(w http.ResponseWriter, r *http.Request) {
	auth := authFromRequest(r)
	var req SwitchLedgerRequest
	if err := decodeJSONBody(w, r, &req, 1<<20); err != nil {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	session, err := a.store.SwitchLedger(auth.User, req.LedgerUUID)
	if err != nil {
		if errors.Is(err, ErrNotFound) {
			writeError(w, http.StatusNotFound, "ledger_not_found")
		} else {
			writeError(w, http.StatusInternalServerError, "internal_error")
		}
		return
	}
	writeJSON(w, http.StatusOK, LedgerSessionResponse{
		User:   userInfoOf(session.User),
		Ledger: ledgerInfoOf(session.Ledger),
	})
}

func (a *api) handleShareLedger(w http.ResponseWriter, r *http.Request) {
	auth := authFromRequest(r)
	code, err := a.store.ShareLedger(auth.User)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error")
		return
	}
	writeJSON(w, http.StatusOK, ShareLedgerResponse{Code: code, LedgerUUID: auth.Ledger.UUID})
}

func (a *api) handleJoinLedger(w http.ResponseWriter, r *http.Request) {
	auth := authFromRequest(r)
	if !a.joinLimiter.Allow("join|" + requestClientIP(r)) {
		writeError(w, http.StatusTooManyRequests, "too_many_attempts")
		return
	}
	var req JoinLedgerRequest
	if err := decodeJSONBody(w, r, &req, 1<<20); err != nil {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	session, err := a.store.JoinLedger(auth.User, req.Code)
	if err != nil {
		if errors.Is(err, ErrNotFound) {
			writeError(w, http.StatusNotFound, "invalid_invite")
		} else {
			writeError(w, http.StatusInternalServerError, "internal_error")
		}
		return
	}
	writeJSON(w, http.StatusOK, LedgerSessionResponse{
		User:   userInfoOf(session.User),
		Ledger: ledgerInfoOf(session.Ledger),
	})
}

// handleRemoveLedger 处理删除 / 退出账本，两者只有 store 里的规则不同。
func (a *api) handleRemoveLedger(remove func(User, string) error) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		auth := authFromRequest(r)
		var req SwitchLedgerRequest
		if err := decodeJSONBody(w, r, &req, 1<<20); err != nil {
			writeError(w, http.StatusBadRequest, "bad_request")
			return
		}
		switch err := remove(auth.User, req.LedgerUUID); {
		case err == nil:
			writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
		case errors.Is(err, ErrNotFound):
			writeError(w, http.StatusNotFound, "ledger_not_found")
		case errors.Is(err, ErrLedgerActive):
			writeError(w, http.StatusConflict, "ledger_active")
		case errors.Is(err, ErrLedgerHasMembers):
			writeError(w, http.StatusConflict, "ledger_has_members")
		case errors.Is(err, ErrLastMember):
			writeError(w, http.StatusConflict, "last_member")
		default:
			writeError(w, http.StatusInternalServerError, "internal_error")
		}
	}
}
