package main

// 试用：没有账号的手机装好 App 就能用几次 AI。只有等级文件里写了 trial 才开放。
//
// 接口不用登录，所以不能照 /v1/ai/complete 那样什么都转发，否则等于送人一个免费大模型：
// 系统提示词必须是 App 自带的（trial_prompts.txt），每部手机、每天全站、每个来源各有上限。

import (
	_ "embed"
	"errors"
	"fmt"
	"net/http"
	"net/netip"
	"strings"
	"time"
)

// Trial 是等级文件里的试用设置。
type Trial struct {
	// Requests 是每部手机一共能用几次，用完不恢复。
	Requests int64 `json:"requests"`
	// TokensPerDay 是所有试用手机每天合用的 AI 额度，花费的上限。
	TokensPerDay int64 `json:"tokens_per_day"`
	// NewDevicesPerIP 是同一个来源一天最多有几部新手机开始试用，默认 5。
	NewDevicesPerIP int `json:"new_devices_per_ip"`
}

const (
	trialDeviceHeader = "X-Trial-Device"
	trialScope        = "trial"
	maxTrialBytes     = 192 << 10
)

//go:embed trial_prompts.txt
var trialPromptsFile string

// trialPrompts 是 App 各个版本用过的系统提示词的 sha256。
var trialPrompts = func() map[string]bool {
	out := map[string]bool{}
	for _, line := range strings.Split(trialPromptsFile, "\n") {
		if hash, _, _ := strings.Cut(strings.TrimSpace(line), " "); len(hash) == 64 {
			out[hash] = true
		}
	}
	return out
}()

func (t *Trial) validate() error {
	if t == nil {
		return nil
	}
	if t.Requests <= 0 || t.TokensPerDay <= 0 {
		return errors.New("plan file: trial needs requests and tokens_per_day greater than 0")
	}
	if t.NewDevicesPerIP < 0 {
		return errors.New("plan file: trial.new_devices_per_ip must not be negative")
	}
	return nil
}

func (t *Trial) newDevicesPerIP() int {
	if t.NewDevicesPerIP == 0 {
		return 5
	}
	return t.NewDevicesPerIP
}

// TrialStatusResponse：GET /v1/trial。
type TrialStatusResponse struct {
	Limit int64 `json:"limit"`
	Left  int64 `json:"left"`
}

type TrialCompleteResponse struct {
	AICompleteResponse
	TrialLeft int64 `json:"trial_left"`
}

// withTrial 检查试用开没开，取出手机的标识。库里只存标识再算一次的摘要。
func (a *api) withTrial(next func(w http.ResponseWriter, r *http.Request, device string)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if a.plan == nil || a.plan.Trial == nil {
			writeError(w, http.StatusNotFound, "trial_off")
			return
		}
		id := strings.ToLower(strings.TrimSpace(r.Header.Get(trialDeviceHeader)))
		if len(id) != 64 || strings.Trim(id, "0123456789abcdef") != "" {
			writeError(w, http.StatusBadRequest, "bad_request")
			return
		}
		next(w, r, sha256Hex("trial:"+id))
	}
}

func (a *api) handleTrialStatus(w http.ResponseWriter, _ *http.Request, device string) {
	limit := a.plan.Trial.Requests
	used, _ := a.store.TrialUsed(device)
	writeJSON(w, http.StatusOK, TrialStatusResponse{Limit: limit, Left: max(0, limit-used)})
}

// handleTrialComplete：POST /v1/trial/complete。日志只记长度和耗时，不记内容和手机标识。
func (a *api) handleTrialComplete(w http.ResponseWriter, r *http.Request, device string) {
	start := time.Now()
	var req AICompleteRequest
	status := "bad_request"
	defer func() {
		a.logger.Printf("time=%s msg=trial_complete in=%d result=%s duration=%s",
			start.UTC().Format(time.RFC3339Nano), len(req.User), status, time.Since(start).Round(time.Millisecond))
	}()
	if err := decodeJSONBody(w, r, &req, maxTrialBytes); err != nil {
		var tooLarge *http.MaxBytesError
		if errors.As(err, &tooLarge) {
			status = "too_large"
			writeError(w, http.StatusRequestEntityTooLarge, status)
			return
		}
		writeError(w, http.StatusBadRequest, status)
		return
	}
	if strings.TrimSpace(req.User) == "" {
		writeError(w, http.StatusBadRequest, status)
		return
	}
	refuse := func(httpStatus int, code string) {
		status = code
		writeError(w, httpStatus, code)
	}
	if !trialPrompts[sha256Hex(req.System)] {
		refuse(http.StatusForbidden, "trial_unknown_app")
		return
	}
	trial := a.plan.Trial
	used, known := a.store.TrialUsed(device)
	if used >= trial.Requests {
		refuse(http.StatusTooManyRequests, "trial_used_up")
		return
	}
	if a.store.AIUsage(planDay(start), trialScope) >= trial.TokensPerDay {
		refuse(http.StatusTooManyRequests, "trial_busy")
		return
	}
	ctx, release, ok := a.acquireAI(w, r)
	if !ok {
		status = "unavailable"
		return
	}
	defer release()
	if !known && !a.trialLimiter.Allow(networkOf(requestClientIP(r))) {
		refuse(http.StatusTooManyRequests, "trial_busy")
		return
	}
	// 先占一次再问模型，同时来的几个请求也不会超。
	left, err := a.store.TakeTrial(device, trial.Requests)
	if errors.Is(err, ErrTrialUsedUp) {
		refuse(http.StatusTooManyRequests, "trial_used_up")
		return
	}
	if err != nil {
		refuse(http.StatusInternalServerError, "internal_error")
		return
	}
	meter := &tokenMeter{}
	content, err := a.ai.chat.Complete(withTokenMeter(ctx, meter), req.System, req.User)
	tokens := meter.used.Load()
	if tokens > 0 {
		if err := a.store.AddAIUsage(planDay(time.Now()), trialScope, tokens); err != nil {
			a.logger.Printf("time=%s msg=ai_usage_error", time.Now().UTC().Format(time.RFC3339Nano))
		}
	}
	if err != nil {
		// 模型没答上来又没花钱（比如上游断了），这次不算；已经发出去、人先走了的要算。
		if tokens == 0 && r.Context().Err() == nil {
			a.store.ReturnTrial(device)
		}
		status = "llm_failed"
		if r.Context().Err() == nil {
			writeError(w, http.StatusBadGateway, status)
		}
		return
	}
	status = fmt.Sprintf("ok out=%d", len(content))
	writeJSON(w, http.StatusOK, TrialCompleteResponse{
		AICompleteResponse: AICompleteResponse{
			Content:   content,
			Model:     a.ai.modelName(),
			ElapsedMS: time.Since(start).Milliseconds(),
		},
		TrialLeft: left,
	})
}

// networkOf 把 IPv6 地址归到 /64：一条家庭宽带有无数个地址，按单个地址限不住。
func networkOf(ip string) string {
	addr, err := netip.ParseAddr(ip)
	if err != nil {
		return ip
	}
	addr = addr.Unmap().WithZone("")
	if addr.Is4() {
		return addr.String()
	}
	prefix, err := addr.Prefix(64)
	if err != nil {
		return ip
	}
	return prefix.String()
}

// ---- 存储 ----

var ErrTrialUsedUp = errors.New("trial used up")

// TrialUsed 返回这部手机用过几次，以及以前有没有试用过。
func (s *Store) TrialUsed(device string) (used int64, known bool) {
	err := s.db.QueryRow(`SELECT used FROM trial_devices WHERE device = ?`, device).Scan(&used)
	return used, err == nil
}

// TakeTrial 占用一次，返回还剩几次；用完了返回 ErrTrialUsedUp。
func (s *Store) TakeTrial(device string, limit int64) (int64, error) {
	res, err := s.db.Exec(`INSERT INTO trial_devices(device, used, first_day) VALUES (?, 1, ?)
		ON CONFLICT(device) DO UPDATE SET used = used + 1 WHERE used < ?`, device, planDay(time.Now()), limit)
	if err != nil {
		return 0, err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return 0, ErrTrialUsedUp
	}
	used, _ := s.TrialUsed(device)
	return max(0, limit-used), nil
}

func (s *Store) ReturnTrial(device string) {
	_, _ = s.db.Exec(`UPDATE trial_devices SET used = used - 1 WHERE device = ? AND used > 0`, device)
}
