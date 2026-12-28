package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"
)

type ctxKey int

const (
	authKey ctxKey = iota
	logInfoKey
)

type requestLogInfo struct {
	user string
}

type api struct {
	store           *Store
	logger          *log.Logger
	ai              *AIService
	plan            *Plan
	loginLimiter    *attemptLimiter
	registerLimiter *attemptLimiter
	joinLimiter     *attemptLimiter
	passwordLimiter *attemptLimiter
	trialLimiter    *attemptLimiter
	// closedRegistration 为 true 时不接受注册，账号只能用 `ledgerd user add` 建。
	closedRegistration bool
	// 以下只在有等级文件时用。
	aiGate     *aiGate
	trialSlots chan struct{}
}

// newAPIHandler builds the full HTTP handler (routes + auth + logging).
func newAPIHandler(store *Store, logger *log.Logger) http.Handler {
	return newAPIHandlerWithAI(store, logger, nil)
}

func newAPIHandlerWithAI(store *Store, logger *log.Logger, ai *AIService) http.Handler {
	return newAPIHandlerWithPlan(store, logger, ai, nil)
}

// apiOption 是启动参数里和等级无关的开关。
type apiOption func(*api)

func withClosedRegistration() apiOption {
	return func(a *api) { a.closedRegistration = true }
}

// plan 为 nil 表示不分等级、没有额度（自己家里用的服务）。
func newAPIHandlerWithPlan(store *Store, logger *log.Logger, ai *AIService, plan *Plan, opts ...apiOption) http.Handler {
	if logger == nil {
		logger = log.New(io.Discard, "", 0)
	}
	a := &api{
		store:           store,
		logger:          logger,
		ai:              ai,
		plan:            plan,
		loginLimiter:    newAttemptLimiter(30, 5*time.Minute),
		registerLimiter: newAttemptLimiter(60, time.Hour),
		joinLimiter:     newAttemptLimiter(60, 10*time.Minute),
		passwordLimiter: newAttemptLimiter(10, 10*time.Minute),
	}
	for _, opt := range opts {
		opt(a)
	}
	if plan != nil {
		// 对陌生人开放注册的服务，同一个来源一小时最多注册 10 个账号。
		a.registerLimiter = newAttemptLimiter(10, time.Hour)
		a.aiGate = newAIGate()
		a.trialSlots = make(chan struct{}, aiTrialConcurrentRequests)
		if ai != nil {
			ai.requests = make(chan struct{}, aiHostedConcurrentRequests)
		}
		if plan.Trial != nil {
			a.trialLimiter = newAttemptLimiter(plan.Trial.newDevicesPerIP(), 24*time.Hour)
		}
	}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", a.handleHealth)
	mux.HandleFunc("GET /v1/server/info", a.handleServerInfo)
	mux.HandleFunc("GET /v1/account/plan", a.withAuth(a.handleAccountPlan))
	mux.HandleFunc("POST /v1/auth/login", a.handleLogin)
	mux.HandleFunc("POST /v1/auth/register", a.handleRegister)
	mux.HandleFunc("POST /v1/auth/logout", a.withAuth(a.handleLogout))
	mux.HandleFunc("POST /v1/account/password", a.withAuth(a.handleChangePassword))
	mux.HandleFunc("GET /v1/account/devices", a.withAuth(a.handleAccountDevices))
	mux.HandleFunc("POST /v1/account/devices/revoke", a.withAuth(a.handleRevokeDevice))
	mux.HandleFunc("POST /v1/account/delete", a.withAuth(a.handleDeleteAccount))
	mux.HandleFunc("GET /v1/ledgers", a.withAuth(a.handleLedgers))
	mux.HandleFunc("POST /v1/ledgers", a.withAuth(a.handleCreateLedger))
	mux.HandleFunc("POST /v1/ledgers/switch", a.withAuth(a.handleSwitchLedger))
	mux.HandleFunc("POST /v1/ledgers/share", a.withLedger(a.handleShareLedger))
	mux.HandleFunc("POST /v1/ledgers/join", a.withAuth(a.handleJoinLedger))
	mux.HandleFunc("POST /v1/ledgers/delete", a.withAuth(a.handleRemoveLedger(a.store.DeleteLedger)))
	mux.HandleFunc("POST /v1/ledgers/leave", a.withAuth(a.handleRemoveLedger(a.store.LeaveLedger)))
	mux.HandleFunc("POST /v1/sync/push", a.withLedger(a.handlePush))
	mux.HandleFunc("GET /v1/sync/handoff/pull", a.withLedger(a.handleHandoffPull))
	mux.HandleFunc("POST /v1/sync/handoff/push", a.withLedger(a.handleHandoffPush))
	mux.HandleFunc("GET /v1/sync/pull", a.withLedger(a.handlePull))
	mux.HandleFunc("POST /v1/ai/complete", a.withLedger(a.handleAIComplete))
	mux.HandleFunc("POST /v1/ai/ocr", a.withLedger(a.handleAIOCR))
	// 没有账号的手机试用 AI。
	mux.HandleFunc("GET /v1/trial", a.withTrial(a.handleTrialStatus))
	mux.HandleFunc("POST /v1/trial/complete", a.withTrial(a.handleTrialComplete))
	// 以下给 m48 及更早的 App 用。对外开放的服务不提供：它们不走额度。
	if plan == nil {
		mux.HandleFunc("POST /v1/ai/recognize", a.withLedger(a.handleAIRecognize))
		mux.HandleFunc("POST /v1/ai/recognize_text", a.withLedger(a.handleAIRecognizeText))
		mux.HandleFunc("POST /v1/ai/chat", a.withLedger(a.handleAIChat))
		mux.HandleFunc("POST /v1/ai/rule-propose", a.withLedger(a.handleAIRulePropose))
		mux.HandleFunc("POST /v1/ai/agent", a.withLedger(a.handleAIAgent))
		mux.HandleFunc("POST /v1/ai/reflect", a.withLedger(a.handleAIReflect))
	}

	mux.HandleFunc("PUT /v1/blobs/{sha}", a.withLedger(a.handleBlobPut(false)))
	mux.HandleFunc("PUT /v1/blobs/{sha}/thumb", a.withLedger(a.handleBlobPut(true)))
	mux.HandleFunc("HEAD /v1/blobs/{sha}", a.withLedger(a.handleBlobHead(false)))
	mux.HandleFunc("HEAD /v1/blobs/{sha}/thumb", a.withLedger(a.handleBlobHead(true)))
	mux.HandleFunc("GET /v1/blobs/{sha}", a.withLedger(a.handleBlobGet(false)))
	mux.HandleFunc("GET /v1/blobs/{sha}/thumb", a.withLedger(a.handleBlobGet(true)))

	return a.loggingMiddleware(mux)
}

type statusRecorder struct {
	http.ResponseWriter
	status int
	wrote  bool
}

func (r *statusRecorder) WriteHeader(code int) {
	if r.wrote {
		return
	}
	r.wrote = true
	r.status = code
	r.ResponseWriter.WriteHeader(code)
}

func (r *statusRecorder) Write(p []byte) (int, error) {
	if !r.wrote {
		r.WriteHeader(http.StatusOK)
	}
	return r.ResponseWriter.Write(p)
}

func (a *api) loggingMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		info := &requestLogInfo{user: "-"}
		rec := &statusRecorder{ResponseWriter: w}
		r = r.WithContext(context.WithValue(r.Context(), logInfoKey, info))
		next.ServeHTTP(rec, r)
		status := rec.status
		if status == 0 {
			status = http.StatusOK
		}
		a.logger.Printf("time=%s user=%s method=%s path=%s status=%d duration=%s",
			start.UTC().Format(time.RFC3339Nano), info.user, r.Method, r.URL.Path, status,
			time.Since(start).Round(time.Microsecond))
	})
}

func (a *api) withAuth(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		token, ok := bearerToken(r.Header.Get("Authorization"))
		if !ok {
			writeError(w, http.StatusUnauthorized, "unauthorized")
			return
		}
		auth, err := a.store.LookupToken(token)
		if err != nil {
			if errors.Is(err, ErrUnauthorized) {
				writeError(w, http.StatusUnauthorized, "unauthorized")
			} else {
				writeError(w, http.StatusInternalServerError, "internal_error")
			}
			return
		}
		if info, _ := r.Context().Value(logInfoKey).(*requestLogInfo); info != nil {
			info.user = auth.User.Username
		}
		next(w, r.WithContext(context.WithValue(r.Context(), authKey, auth)))
	}
}

// ledgerHeader 指明请求针对哪本账。同一账号的“当前账本”是共用的，一台手机切换后，
// 另一台若不说明自己在哪本账，就会把账记进错误的账本。
const ledgerHeader = "X-Ledger-Uuid"

// withLedger 用于按账本隔离的接口：带了 X-Ledger-Uuid 就按那本账处理并回显，
// 没带则与旧版一致，用账号的当前账本。
func (a *api) withLedger(next http.HandlerFunc) http.HandlerFunc {
	return a.withAuth(func(w http.ResponseWriter, r *http.Request) {
		values := r.Header.Values(ledgerHeader)
		if len(values) == 0 {
			next(w, r)
			return
		}
		// 空值或多个值说明调用方有误，不能退回当前账本，否则又会写错地方。
		auth, err := Auth{}, ErrNotFound
		if len(values) == 1 {
			auth, err = a.store.AuthForLedger(authFromRequest(r), values[0])
		}
		if err != nil {
			if errors.Is(err, ErrNotFound) {
				writeError(w, http.StatusNotFound, "ledger_not_found")
			} else {
				writeError(w, http.StatusInternalServerError, "internal_error")
			}
			return
		}
		w.Header().Set(ledgerHeader, auth.Ledger.UUID)
		next(w, r.WithContext(context.WithValue(r.Context(), authKey, auth)))
	})
}

func bearerToken(header string) (string, bool) {
	parts := strings.Fields(header)
	if len(parts) != 2 || !strings.EqualFold(parts[0], "Bearer") || parts[1] == "" {
		return "", false
	}
	return parts[1], true
}

func authFromRequest(r *http.Request) Auth {
	auth, _ := r.Context().Value(authKey).(Auth)
	return auth
}

func writeJSON(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(value)
}

func writeError(w http.ResponseWriter, status int, code string) {
	writeJSON(w, status, ErrorResponse{Error: code})
}

func decodeJSONBody(w http.ResponseWriter, r *http.Request, dst any, maxBytes int64) error {
	r.Body = http.MaxBytesReader(w, r.Body, maxBytes)
	dec := json.NewDecoder(r.Body)
	if err := dec.Decode(dst); err != nil {
		return err
	}
	// Reject trailing non-whitespace tokens.
	if err := dec.Decode(&struct{}{}); !errors.Is(err, io.EOF) {
		return errors.New("unexpected trailing JSON")
	}
	return nil
}

func (a *api) handleHealth(w http.ResponseWriter, r *http.Request) {
	h := a.store.Health()
	ok := h.DBOK && h.BlobsDirOK
	status := http.StatusOK
	if !ok {
		status = http.StatusServiceUnavailable
	}
	writeJSON(w, status, HealthResponse{
		Ok:         ok,
		Version:    Version,
		DBOK:       h.DBOK,
		BlobsDirOK: h.BlobsDirOK,
	})
}

func (a *api) handleLogin(w http.ResponseWriter, r *http.Request) {
	var req LoginRequest
	if err := decodeJSONBody(w, r, &req, 1<<20); err != nil {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	username := strings.TrimSpace(req.Username)
	if username == "" || req.Password == "" || strings.TrimSpace(req.DeviceID) == "" {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	if !a.loginLimiter.Allow(strings.ToLower(username) + "|" + requestClientIP(r)) {
		writeError(w, http.StatusTooManyRequests, "too_many_attempts")
		return
	}
	token, user, ledger, err := a.store.Login(username, req.Password, req.DeviceID, req.DeviceName)
	if err != nil {
		if errors.Is(err, ErrInvalidCredentials) {
			writeError(w, http.StatusUnauthorized, "unauthorized")
		} else {
			writeError(w, http.StatusInternalServerError, "internal_error")
		}
		return
	}
	if info, _ := r.Context().Value(logInfoKey).(*requestLogInfo); info != nil {
		info.user = user.Username
	}
	writeJSON(w, http.StatusOK, LoginResponse{
		Token: token,
		User: UserInfo{
			UUID:       user.UUID,
			Username:   user.Username,
			Display:    user.Display,
			MemberUUID: user.MemberUUID,
		},
		Ledger: LedgerInfo{UUID: ledger.UUID, Name: ledger.Name},
	})
}

func (a *api) handlePush(w http.ResponseWriter, r *http.Request) {
	var req PushRequest
	if err := decodeJSONBody(w, r, &req, 32<<20); err != nil {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	if len(req.Records) > MaxBatchRecords {
		writeError(w, http.StatusBadRequest, "too_many_records")
		return
	}
	auth := authFromRequest(r)
	fallback := strings.TrimSpace(req.DeviceID)
	if fallback == "" {
		fallback = auth.DeviceID
	}
	for i := range req.Records {
		if err := normalizeRecord(&req.Records[i], fallback); err != nil {
			writeError(w, http.StatusBadRequest, "invalid_record")
			return
		}
	}
	res, err := a.store.Push(auth.Ledger.ID, req.Records)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error")
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (a *api) handlePull(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	var since int64
	if raw := strings.TrimSpace(q.Get("since")); raw != "" {
		v, err := strconv.ParseInt(raw, 10, 64)
		if err != nil || v < 0 {
			writeError(w, http.StatusBadRequest, "bad_request")
			return
		}
		since = v
	}
	limit := MaxPullLimit
	if raw := strings.TrimSpace(q.Get("limit")); raw != "" {
		v, err := strconv.Atoi(raw)
		if err != nil || v <= 0 {
			writeError(w, http.StatusBadRequest, "bad_request")
			return
		}
		if v > MaxPullLimit {
			v = MaxPullLimit
		}
		limit = v
	}
	auth := authFromRequest(r)
	records, nextSince, hasMore, err := a.store.Pull(auth.Ledger.ID, since, limit)
	if err != nil {
		writeError(w, http.StatusInternalServerError, "internal_error")
		return
	}
	writeJSON(w, http.StatusOK, PullResponse{
		Records:   records,
		NextSince: nextSince,
		HasMore:   hasMore,
		Epoch:     a.store.Epoch(),
	})
}

var errBodyTooLarge = errors.New("body too large")

func readLimited(r io.Reader, limit int64) ([]byte, error) {
	data, err := io.ReadAll(io.LimitReader(r, limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > limit {
		return nil, errBodyTooLarge
	}
	return data, nil
}

func (a *api) handleBlobPut(thumb bool) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		sha, err := normalizeSHA(r.PathValue("sha"))
		if err != nil {
			writeError(w, http.StatusBadRequest, "invalid_sha")
			return
		}
		body, err := readLimited(r.Body, MaxBlobBytes)
		if err != nil {
			if errors.Is(err, errBodyTooLarge) {
				writeError(w, http.StatusRequestEntityTooLarge, "too_large")
			} else {
				writeError(w, http.StatusBadRequest, "bad_request")
			}
			return
		}
		if !thumb {
			sum := sha256.Sum256(body)
			if hex.EncodeToString(sum[:]) != sha {
				writeError(w, http.StatusBadRequest, "sha256_mismatch")
				return
			}
		}
		auth := authFromRequest(r)
		// 已经登记过的图重传（补缩略图、断点重试）不再算一次。
		if !a.store.HasLedgerBlob(auth.Ledger.ID, sha) && !a.storageAllowed(auth, int64(len(body))) {
			writeError(w, http.StatusForbidden, "storage_quota_exceeded")
			return
		}
		if err := a.store.PutBlobForLedger(auth.Ledger.ID, sha, body, thumb); err != nil {
			writeError(w, http.StatusServiceUnavailable, "storage_unavailable")
			return
		}
		writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
	}
}

func (a *api) handleBlobHead(thumb bool) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		sha, err := normalizeSHA(r.PathValue("sha"))
		if err != nil {
			writeError(w, http.StatusBadRequest, "invalid_sha")
			return
		}
		auth := authFromRequest(r)
		if !a.store.CanAccessBlob(auth.Ledger.ID, sha) {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		info, err := a.store.BlobStat(sha, thumb)
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				w.WriteHeader(http.StatusNotFound)
				return
			}
			writeError(w, http.StatusServiceUnavailable, "storage_unavailable")
			return
		}
		w.Header().Set("Content-Type", "application/octet-stream")
		w.Header().Set("Content-Length", strconv.FormatInt(info.Size(), 10))
		w.WriteHeader(http.StatusOK)
	}
}

func (a *api) handleBlobGet(thumb bool) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		sha, err := normalizeSHA(r.PathValue("sha"))
		if err != nil {
			writeError(w, http.StatusBadRequest, "invalid_sha")
			return
		}
		auth := authFromRequest(r)
		if !a.store.CanAccessBlob(auth.Ledger.ID, sha) {
			writeError(w, http.StatusNotFound, "not_found")
			return
		}
		f, info, err := a.store.OpenBlob(sha, thumb)
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				writeError(w, http.StatusNotFound, "not_found")
				return
			}
			writeError(w, http.StatusServiceUnavailable, "storage_unavailable")
			return
		}
		defer f.Close()
		if thumb {
			w.Header().Set("Content-Type", "image/jpeg")
		} else {
			w.Header().Set("Content-Type", "application/octet-stream")
		}
		http.ServeContent(w, r, "", info.ModTime(), f)
	}
}
