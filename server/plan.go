package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"sort"
	"strings"
	"sync/atomic"
	"time"
)

// 用户等级与额度。只有公开给陌生人注册的服务才需要：给了等级文件才生效，
// 不给就和以前一样没有任何上限，自己家里用的服务不用管它。

// Tier 是一个用户等级的额度。0 表示不限。
type Tier struct {
	// Name 是给用户看的名字，比如「普通」。
	Name string `json:"name"`
	// AITokensPerDay 是每天能用的 AI 字数额度（模型返回的 total_tokens）。
	AITokensPerDay int64 `json:"ai_tokens_per_day"`
	// AIShared 为 true 时，这个等级的所有用户合用一份额度；否则每人一份。
	AIShared bool `json:"ai_shared"`
	// AITokensPerDayTotal 是这个等级所有人加起来每天的上限，和每人一份的额度同时生效；
	// 账号可以注册很多个，只限每个人就管不住总花费。
	AITokensPerDayTotal int64 `json:"ai_tokens_per_day_total,omitempty"`
	// StorageMB 是每人名下账本的图片空间上限。
	StorageMB int64 `json:"storage_mb"`
}

// Plan 是等级文件的内容。
type Plan struct {
	// Notice 是登录页和账号页给用户看的一段说明，比如谁在出钱维持这个服务。
	Notice string `json:"notice"`
	// DonateURL 是「支持一下」按钮打开的网址，留空就不显示按钮。
	DonateURL string `json:"donate_url"`
	// DefaultTier 是新注册用户和没有设置过等级的用户所在的等级。
	DefaultTier string `json:"default_tier"`
	// RequireInvite 为 true 时，注册必须带一个有效的邀请码（`ledgerd invite add` 生成）。
	RequireInvite bool            `json:"require_invite"`
	Tiers         map[string]Tier `json:"tiers"`
	// Trial 让没有账号的手机免费试用几次 AI；不写就不开放。
	Trial *Trial `json:"trial,omitempty"`
}

const maxPlanFileBytes = 64 << 10

func loadPlan(path string) (*Plan, error) {
	path = strings.TrimSpace(path)
	if path == "" {
		return nil, nil
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	if len(data) > maxPlanFileBytes {
		return nil, errors.New("plan file too large")
	}
	var p Plan
	if err := json.Unmarshal(data, &p); err != nil {
		return nil, fmt.Errorf("decode plan file: %w", err)
	}
	if err := p.validate(); err != nil {
		return nil, err
	}
	return &p, nil
}

func (p *Plan) validate() error {
	if len(p.Tiers) == 0 {
		return errors.New("plan file: tiers must not be empty")
	}
	if _, ok := p.Tiers[p.DefaultTier]; !ok {
		return fmt.Errorf("plan file: default_tier %q is not in tiers", p.DefaultTier)
	}
	for key, t := range p.Tiers {
		if strings.TrimSpace(key) == "" || strings.TrimSpace(t.Name) == "" {
			return errors.New("plan file: every tier needs a key and a name")
		}
		if t.AITokensPerDay < 0 || t.AITokensPerDayTotal < 0 || t.StorageMB < 0 {
			return fmt.Errorf("plan file: tier %q has a negative limit", key)
		}
		if t.AIShared && t.AITokensPerDayTotal > 0 {
			return fmt.Errorf("plan file: tier %q is already shared, ai_tokens_per_day_total is not needed", key)
		}
	}
	if u := strings.TrimSpace(p.DonateURL); u != "" && !strings.HasPrefix(u, "https://") {
		return errors.New("plan file: donate_url must start with https://")
	}
	return p.Trial.validate()
}

func (p *Plan) tierKeys() []string {
	keys := make([]string, 0, len(p.Tiers))
	for k := range p.Tiers {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

// tierOf 返回用户实际所在的等级；没设置过或等级已从文件里删掉的，算默认等级。
func (p *Plan) tierOf(saved string) (string, Tier) {
	if t, ok := p.Tiers[saved]; ok {
		return saved, t
	}
	return p.DefaultTier, p.Tiers[p.DefaultTier]
}

// 额度按北京时间的自然日算，每天 0 点清零。
var planZone = time.FixedZone("UTC+8", 8*3600)

func planDay(now time.Time) string {
	return now.In(planZone).Format("2006-01-02")
}

func aiScope(tierKey string, tier Tier, userID int64) string {
	if tier.AIShared {
		return "tier:" + tierKey
	}
	return fmt.Sprintf("user:%d", userID)
}

// aiLimit 是一份额度：用量记在 scope 名下，到 limit 为止。
type aiLimit struct {
	scope string
	limit int64
}

// aiLimitsOf 返回这个用户同时受哪几份额度限制；没有上限的不列，也不记账。
func (a *api) aiLimitsOf(userID int64) []aiLimit {
	if a.plan == nil {
		return nil
	}
	key, tier := a.plan.tierOf(a.store.UserTier(userID))
	var out []aiLimit
	if tier.AITokensPerDay > 0 {
		out = append(out, aiLimit{aiScope(key, tier, userID), tier.AITokensPerDay})
	}
	if tier.AITokensPerDayTotal > 0 {
		out = append(out, aiLimit{"tier:" + key, tier.AITokensPerDayTotal})
	}
	return out
}

func (a *api) aiQuotaLeft(limits []aiLimit) bool {
	day := planDay(time.Now())
	for _, l := range limits {
		if a.store.AIUsage(day, l.scope) >= l.limit {
			return false
		}
	}
	return true
}

func (a *api) recordAIUsage(limits []aiLimit, tokens int64) {
	if tokens <= 0 {
		return
	}
	day := planDay(time.Now())
	for _, l := range limits {
		if err := a.store.AddAIUsage(day, l.scope, tokens); err != nil {
			a.logger.Printf("time=%s msg=ai_usage_error", time.Now().UTC().Format(time.RFC3339Nano))
		}
	}
}

// tokenMeter 跟着一次请求走，模型每答一次就把用掉的额度记进来。
type tokenMeter struct{ used atomic.Int64 }

type tokenMeterKey struct{}

func withTokenMeter(ctx context.Context, m *tokenMeter) context.Context {
	return context.WithValue(ctx, tokenMeterKey{}, m)
}

func addTokens(ctx context.Context, n int64) {
	if m, _ := ctx.Value(tokenMeterKey{}).(*tokenMeter); m != nil && n > 0 {
		m.used.Add(n)
	}
}

// storageAllowed 判断往这本账再放 add 字节的图片会不会超出账本主人的空间。
func (a *api) storageAllowed(auth Auth, add int64) bool {
	if a.plan == nil {
		return true
	}
	owner := a.store.LedgerOwner(auth.Ledger.ID, auth.User.ID)
	_, tier := a.plan.tierOf(a.store.UserTier(owner))
	if tier.StorageMB <= 0 {
		return true
	}
	return a.store.StorageUsed(owner)+add <= tier.StorageMB<<20
}

// ServerInfoResponse：GET /v1/server/info，不用登录。
type ServerInfoResponse struct {
	// Hosted 为 true 表示这是一个有等级和额度的公开服务。
	Hosted    bool   `json:"hosted"`
	Notice    string `json:"notice,omitempty"`
	DonateURL string `json:"donate_url,omitempty"`
	// InviteRequired 为 true 时注册要填邀请码。
	InviteRequired bool `json:"invite_required,omitempty"`
}

// AccountPlanResponse：GET /v1/account/plan。Limit 为 0 表示不限。
type AccountPlanResponse struct {
	Hosted       bool   `json:"hosted"`
	Tier         string `json:"tier,omitempty"`
	TierName     string `json:"tier_name,omitempty"`
	AIUsed       int64  `json:"ai_used"`
	AILimit      int64  `json:"ai_limit"`
	AIShared     bool   `json:"ai_shared"`
	StorageUsed  int64  `json:"storage_used"`
	StorageLimit int64  `json:"storage_limit"`
	Notice       string `json:"notice,omitempty"`
	DonateURL    string `json:"donate_url,omitempty"`
}

func (a *api) handleServerInfo(w http.ResponseWriter, _ *http.Request) {
	if a.plan == nil {
		writeJSON(w, http.StatusOK, ServerInfoResponse{})
		return
	}
	writeJSON(w, http.StatusOK, ServerInfoResponse{
		Hosted: true, Notice: a.plan.Notice, DonateURL: a.plan.DonateURL, InviteRequired: a.plan.RequireInvite,
	})
}

func (a *api) handleAccountPlan(w http.ResponseWriter, r *http.Request) {
	if a.plan == nil {
		writeJSON(w, http.StatusOK, AccountPlanResponse{})
		return
	}
	user := authFromRequest(r).User
	key, tier := a.plan.tierOf(a.store.UserTier(user.ID))
	writeJSON(w, http.StatusOK, AccountPlanResponse{
		Hosted:       true,
		Tier:         key,
		TierName:     tier.Name,
		AIUsed:       a.store.AIUsage(planDay(time.Now()), aiScope(key, tier, user.ID)),
		AILimit:      tier.AITokensPerDay,
		AIShared:     tier.AIShared,
		StorageUsed:  a.store.StorageUsed(user.ID),
		StorageLimit: tier.StorageMB << 20,
		Notice:       a.plan.Notice,
		DonateURL:    a.plan.DonateURL,
	})
}

// ---- 存储 ----

// UserTier 返回用户存下来的等级，没设置过是空字符串。
func (s *Store) UserTier(userID int64) string {
	var tier string
	_ = s.db.QueryRow(`SELECT tier FROM users WHERE id = ?`, userID).Scan(&tier)
	return tier
}

func (s *Store) SetUserTier(username, tier string) error {
	res, err := s.db.Exec(`UPDATE users SET tier = ? WHERE username = ?`, tier, strings.TrimSpace(username))
	if err != nil {
		return err
	}
	if n, _ := res.RowsAffected(); n == 0 {
		return ErrNotFound
	}
	return nil
}

func (s *Store) AIUsage(day, scope string) int64 {
	var n int64
	_ = s.db.QueryRow(`SELECT tokens FROM ai_usage WHERE day = ? AND scope = ?`, day, scope).Scan(&n)
	return n
}

func (s *Store) AddAIUsage(day, scope string, tokens int64) error {
	_, err := s.db.Exec(`INSERT INTO ai_usage(day, scope, tokens) VALUES (?, ?, ?)
		ON CONFLICT(day, scope) DO UPDATE SET tokens = tokens + excluded.tokens`, day, scope, tokens)
	return err
}

// LedgerOwner 返回账本主人；老数据里没有主人的，算在 fallback（上传的人）头上。
func (s *Store) LedgerOwner(ledgerID, fallback int64) int64 {
	var id int64
	if err := s.db.QueryRow(`SELECT user_id FROM ledger_members WHERE ledger_id = ? AND role = 'owner'
		ORDER BY joined_at LIMIT 1`, ledgerID).Scan(&id); err != nil {
		return fallback
	}
	return id
}

// StorageUsed 是这个人名下所有账本的图片占用（原图加缩略图）。已删除的账本不算。
func (s *Store) StorageUsed(userID int64) int64 {
	var n int64
	_ = s.db.QueryRow(`SELECT COALESCE(SUM(b.size), 0) FROM ledger_blobs b
		JOIN ledger_members m ON m.ledger_id = b.ledger_id AND m.role = 'owner'
		JOIN ledgers l ON l.id = b.ledger_id AND l.deleted_at IS NULL
		WHERE m.user_id = ?`, userID).Scan(&n)
	return n
}

// HasLedgerBlob 判断这本账是否已经登记过这张图。
func (s *Store) HasLedgerBlob(ledgerID int64, sha string) bool {
	var n int
	_ = s.db.QueryRow(`SELECT COUNT(*) FROM ledger_blobs WHERE ledger_id = ? AND sha256 = ?`, ledgerID, sha).Scan(&n)
	return n > 0
}
