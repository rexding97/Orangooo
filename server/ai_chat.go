package main

// AI 助手：POST /v1/ai/chat（JSON）。
//
// 分两步，都由客户端发起：
//  1. stage=plan：只带对话 + 分类/标签/账户/成员等上下文，模型判断意图：
//     record（说话记账，返回草稿）、query（要查账，返回查询条件）、chat（直接回答）。
//  2. stage=answer：客户端按查询条件在手机本地取出账单、算好汇总，把汇总 + 账单明细发上来，
//     服务端对文字字段脱敏后交给模型回答。
//
// 账单数据只在 answer 这一步、且只发与问题相关的那部分（明细在发送前统一脱敏）。

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"
)

const (
	maxChatRequestBytes = 4 << 20
	maxChatMessages     = 16
	maxChatMessageRunes = 2000
	maxChatRanges       = 3
	maxChatBills        = 600
	maxChatKeywordRunes = 20
	maxChatReplyRunes   = 3000
)

type AIChatMessage struct {
	Role    string `json:"role"`
	Content string `json:"content"`
}

// AIChatBill 是客户端发来的一笔账单（金额已格式化为「元」字符串，方便模型直接引用）。
type AIChatBill struct {
	Date     string   `json:"date"`
	Type     string   `json:"type"`
	Amount   string   `json:"amount"`
	Net      string   `json:"net,omitempty"`
	Category string   `json:"category,omitempty"`
	Title    string   `json:"title,omitempty"`
	Note     string   `json:"note,omitempty"`
	Merchant string   `json:"merchant,omitempty"`
	Member   string   `json:"member,omitempty"`
	Account  string   `json:"account,omitempty"`
	Tags     []string `json:"tags,omitempty"`
	Refunded string   `json:"refunded,omitempty"`
}

// AIChatRangeData 是一个时间段的查询结果：客户端算好的汇总 + 账单明细。
type AIChatRangeData struct {
	Label     string          `json:"label"`
	Start     string          `json:"start"`
	End       string          `json:"end"`
	Summary   json.RawMessage `json:"summary"`
	Bills     []AIChatBill    `json:"bills"`
	Truncated bool            `json:"truncated"`
}

type AIChatData struct {
	Filters string            `json:"filters,omitempty"`
	Ranges  []AIChatRangeData `json:"ranges"`
}

type AIChatRequest struct {
	Stage    string          `json:"stage"`
	Context  AIContext       `json:"context"`
	Messages []AIChatMessage `json:"messages"`
	Data     *AIChatData     `json:"data,omitempty"`
}

type AIChatRange struct {
	Label string `json:"label"`
	Start string `json:"start"`
	End   string `json:"end"`
}

type AIChatQuery struct {
	Ranges     []AIChatRange `json:"ranges"`
	Type       string        `json:"type"`
	Categories []string      `json:"categories"`
	Tags       []string      `json:"tags"`
	Members    []string      `json:"members"`
	Accounts   []string      `json:"accounts"`
	Keyword    string        `json:"keyword"`
}

type AIChatResponse struct {
	Intent    string       `json:"intent"`
	Reply     string       `json:"reply"`
	Drafts    []AIDraft    `json:"drafts,omitempty"`
	Query     *AIChatQuery `json:"query,omitempty"`
	Model     string       `json:"model"`
	ElapsedMS int64        `json:"elapsed_ms"`
}

const aiChatPlanSystemPrompt = `你是家庭记账 App「橙团记账」里的 AI 助手，用户是一个家庭（常见是情侣或夫妻）。你要先判断用户最新一句话的意图，只输出一个 JSON 对象，不要输出 Markdown 或多余文字。

intent 只能是：
- record：用户要记账（例如「中午吃面 25 微信」「昨天打车 32.5」「发工资 8000」）。
- query：用户要查账、统计、对比、分析、要建议（例如「这个月花了多少」「上个月和这个月比多花在哪」「最近奶茶喝了多少」「帮我看看哪里能省钱」）。
- chat：其他（打招呼、问用法、闲聊），直接在 reply 里简短回答，可以顺带说明你能记账和查账。

record 规则：
1. drafts 是数组，一句话里有几笔就输出几条。type 只能是 expense、income；amount_cents 是金额（分，大于 0 的整数，25 元写 2500）。
2. occurred_at：用户说了时间（「昨天」「中午」「12 月 3 号晚上」）就按「今天」推算，输出带时区的 ISO-8601（例如 2026-12-18T12:00:00+08:00）；没说就填 null。
3. category、tags、account、member 只能从给定列表里选，没有合适的就 null / 空数组，不要发明新名称。category 是「一级」或「一级/二级」。member：用户提到成员名或「老婆/老公/她/他」之类就选对应成员，没说就 null。
4. title：2–12 字简短标题，概括买了什么（例如「牛肉面」「打车回家」），不能是店名，不能带金额；note：把用户话里的补充信息完整保留（店名、口味、和谁、为什么），没有就空字符串；merchant：提到店名就填，否则空字符串。
5. reply：一句简短的确认，例如「帮你生成了 1 条草稿，确认一下就能保存～」。
6. 参考 hints 里用户的历史习惯选分类、标签和账户。
7. 金额说不清（例如「买了个东西」没有金额）就改用 intent=chat，在 reply 里问用户金额。

query 规则：
1. query.ranges：1 到 3 个时间段，每个 {"label","start","end"}，start/end 是 YYYY-MM-DD（含首尾），按「今天」推算：「这个月」= 本月 1 日到今天，「上个月」= 上月整月，「今年」= 1 月 1 日到今天，「最近」默认近 30 天。要对比时给多个时间段，label 用中文（如「本月」「上月」）。没说时间默认本月。
2. query.type：expense、income 或 all（问「花了多少」是 expense，问收入是 income，问结余/总体是 all）。
3. query.categories / tags / members / accounts：只在用户明确提到时填，只能用给定列表里的名称（分类可以是一级或「一级/二级」）；否则空数组。
4. query.keyword：用户问的是具体东西但不在分类里（例如「奶茶」「星巴克」「打车」不是分类名时）填一个关键词，用于在标题/备注/商户里搜索；否则空字符串。如果关键词正好对应一个分类，优先用 categories。
5. reply 填空字符串（第二步再回答）。

输出格式：
{"intent":"record","reply":"...","drafts":[{"type":"expense","amount_cents":2500,"occurred_at":null,"merchant":"","title":"牛肉面","note":"","category":"餐饮/正餐","tags":[],"account":"微信支付","member":null}]}
{"intent":"query","reply":"","query":{"ranges":[{"label":"本月","start":"2026-12-01","end":"2026-12-19"}],"type":"expense","categories":[],"tags":[],"members":[],"accounts":[],"keyword":""}}
{"intent":"chat","reply":"..."}`

const aiChatAnswerSystemPrompt = `你是家庭记账 App「橙团记账」里的 AI 助手，用户是一个家庭（常见是情侣或夫妻）。用户问了一个关于账本的问题，App 已经在手机上按问题查好了账单（已脱敏），连同算好的汇总一起给你。请根据这些数据回答。

只输出一个 JSON 对象：{"reply":"..."}。

要求：
1. 金额单位是元。总数、分类合计、成员合计等一律直接用 summary 里的数字，不要自己把明细加起来（容易算错）；需要举例时再引用 bills 里的具体账单。
2. 支出按「净额」算（原金额扣掉退款和已报销），summary 里的 expense 已经是净额。
3. 回答口语化、亲切、简洁：先一句话给结论，再用几行「· 」开头的要点展开（最多 6 行）。不用 Markdown 标题和表格。
4. 用户要建议时，结合数据给 2–3 条具体可行的建议，不要说教。
5. 数据里 truncated=true 表示明细太多只给了一部分，此时明细只作举例，结论以 summary 为准。
6. 没查到账单就直说这段时间没有相关记录，并提示可以换个说法或时间。
7. 不要编造数据里没有的内容。`

func validChatRole(role string) bool {
	return role == "user" || role == "assistant"
}

// sanitizeChatMessages 只保留最近的消息，截断过长内容并脱敏（手机号/卡号等不发给模型）。
func sanitizeChatMessages(msgs []AIChatMessage) []AIChatMessage {
	out := make([]AIChatMessage, 0, len(msgs))
	for _, m := range msgs {
		role := strings.ToLower(strings.TrimSpace(m.Role))
		content := strings.TrimSpace(m.Content)
		if !validChatRole(role) || content == "" {
			continue
		}
		content = desensitizeText(truncateRunes(content, maxChatMessageRunes))
		out = append(out, AIChatMessage{Role: role, Content: content})
	}
	if len(out) > maxChatMessages {
		out = out[len(out)-maxChatMessages:]
	}
	return out
}

func writeChatHistory(b *strings.Builder, msgs []AIChatMessage) {
	b.WriteString("对话记录（最后一条是用户最新的话）：\n")
	for _, m := range msgs {
		who := "用户"
		if m.Role == "assistant" {
			who = "助手"
		}
		fmt.Fprintf(b, "[%s] %s\n", who, m.Content)
	}
}

func buildAIChatPlanPrompt(ctx AIContext, msgs []AIChatMessage) string {
	var b strings.Builder
	// 复用识图的上下文段落（今天/成员/分类/标签/账户/hints），去掉末尾的图片和输出格式部分。
	base := buildAIUserPrompt(ctx, nil)
	if idx := strings.Index(base, "\n【本次是"); idx >= 0 {
		base = base[:idx]
	}
	b.WriteString(strings.TrimSpace(base))
	b.WriteString("\n\n")
	writeChatHistory(&b, msgs)
	return b.String()
}

func maskChatBill(bill AIChatBill) AIChatBill {
	bill.Title = desensitizeText(bill.Title)
	bill.Note = desensitizeText(bill.Note)
	bill.Merchant = desensitizeText(bill.Merchant)
	return bill
}

func buildAIChatAnswerPrompt(ctx AIContext, msgs []AIChatMessage, data *AIChatData) string {
	var b strings.Builder
	today := strings.TrimSpace(ctx.Today)
	if today == "" {
		today = time.Now().Format("2006-01-02")
	}
	fmt.Fprintf(&b, "今天：%s。当前成员：%s。成员列表：%s\n\n", today, strings.TrimSpace(ctx.Me), strings.Join(ctx.Members, "、"))
	writeChatHistory(&b, msgs)
	b.WriteString("\n查询结果：\n")
	if data != nil && strings.TrimSpace(data.Filters) != "" {
		fmt.Fprintf(&b, "筛选条件：%s\n", strings.TrimSpace(data.Filters))
	}
	ranges := []AIChatRangeData{}
	total := 0
	if data != nil {
		for i, r := range data.Ranges {
			if i >= maxChatRanges {
				break
			}
			masked := make([]AIChatBill, 0, len(r.Bills))
			for _, bill := range r.Bills {
				if total >= maxChatBills {
					r.Truncated = true
					break
				}
				masked = append(masked, maskChatBill(bill))
				total++
			}
			r.Bills = masked
			ranges = append(ranges, r)
		}
	}
	raw, _ := json.Marshal(ranges)
	b.Write(raw)
	b.WriteString("\n")
	return b.String()
}

type aiChatPlanModel struct {
	Intent string          `json:"intent"`
	Reply  string          `json:"reply"`
	Drafts json.RawMessage `json:"drafts"`
	Query  *AIChatQuery    `json:"query"`
}

// validateChatQuery 校验模型给的查询条件：日期合法、最多 3 段、名称必须在列表里。
func validateChatQuery(q *AIChatQuery, ctx AIContext, today time.Time) *AIChatQuery {
	out := &AIChatQuery{Type: "expense", Categories: []string{}, Tags: []string{}, Members: []string{}, Accounts: []string{}, Ranges: []AIChatRange{}}
	if q != nil {
		switch strings.ToLower(strings.TrimSpace(q.Type)) {
		case "income":
			out.Type = "income"
		case "all":
			out.Type = "all"
		}
		for _, r := range q.Ranges {
			if len(out.Ranges) >= maxChatRanges {
				break
			}
			start, err1 := time.Parse("2006-01-02", strings.TrimSpace(r.Start))
			end, err2 := time.Parse("2006-01-02", strings.TrimSpace(r.End))
			if err1 != nil || err2 != nil {
				continue
			}
			if end.Before(start) {
				start, end = end, start
			}
			if end.Sub(start) > 6*366*24*time.Hour {
				start = end.AddDate(-6, 0, 0)
			}
			label := truncateRunes(strings.TrimSpace(r.Label), 12)
			if label == "" {
				label = start.Format("1月2日") + "–" + end.Format("1月2日")
			}
			out.Ranges = append(out.Ranges, AIChatRange{Label: label, Start: start.Format("2006-01-02"), End: end.Format("2006-01-02")})
		}
		allowedCats := aiAllowedCategories(ctx)
		for _, c := range q.Categories {
			if p := normalizeCategoryPath(c); p != "" && allowedCats[p] {
				out.Categories = appendUnique(out.Categories, p)
			}
		}
		allowedTags := aiAllowedTags(ctx)
		for _, t := range q.Tags {
			if t = strings.TrimSpace(t); t != "" && allowedTags[t] {
				out.Tags = appendUnique(out.Tags, t)
			}
		}
		for _, m := range q.Members {
			m = strings.TrimSpace(m)
			for _, allowed := range ctx.Members {
				if m != "" && m == strings.TrimSpace(allowed) {
					out.Members = appendUnique(out.Members, m)
				}
			}
		}
		for _, a := range q.Accounts {
			a = strings.TrimSpace(a)
			for _, acc := range ctx.Accounts {
				if a != "" && a == strings.TrimSpace(acc.Name) {
					out.Accounts = appendUnique(out.Accounts, a)
				}
			}
		}
		out.Keyword = truncateRunes(strings.TrimSpace(q.Keyword), maxChatKeywordRunes)
	}
	if len(out.Ranges) == 0 {
		start := time.Date(today.Year(), today.Month(), 1, 0, 0, 0, 0, time.UTC)
		out.Ranges = []AIChatRange{{Label: "本月", Start: start.Format("2006-01-02"), End: today.Format("2006-01-02")}}
	}
	return out
}

func appendUnique(list []string, v string) []string {
	for _, x := range list {
		if x == v {
			return list
		}
	}
	return append(list, v)
}

func parseContextToday(ctx AIContext) time.Time {
	if t, err := time.Parse("2006-01-02", strings.TrimSpace(ctx.Today)); err == nil {
		return t
	}
	now := time.Now()
	return time.Date(now.Year(), now.Month(), now.Day(), 0, 0, 0, 0, time.UTC)
}

// validateAIChatPlan 解析第一步的模型输出。
func validateAIChatPlan(content string, ctx AIContext) (AIChatResponse, error) {
	obj, err := extractJSONObject(content)
	if err != nil {
		return AIChatResponse{}, err
	}
	var m aiChatPlanModel
	if err := json.Unmarshal([]byte(obj), &m); err != nil {
		return AIChatResponse{}, err
	}
	resp := AIChatResponse{
		Intent: strings.ToLower(strings.TrimSpace(m.Intent)),
		Reply:  truncateRunes(strings.TrimSpace(m.Reply), maxChatReplyRunes),
	}
	switch resp.Intent {
	case "record":
		// 复用识图的草稿校验（金额、名称白名单、标题规则）；没有图片。
		draftsJSON := strings.TrimSpace(string(m.Drafts))
		if draftsJSON == "" || draftsJSON == "null" {
			draftsJSON = "[]"
		}
		wrapped := `{"images":[],"drafts":` + draftsJSON + `,"unassigned_image_indexes":[]}`
		_, drafts, _, err := validateAIOutput(wrapped, ctx, nil)
		if err != nil {
			return AIChatResponse{}, err
		}
		kept := make([]AIDraft, 0, len(drafts))
		for _, d := range drafts {
			if d.Type == "refund" {
				continue
			}
			d.ImageIndexes = []int{}
			kept = append(kept, d)
		}
		if len(kept) == 0 {
			resp.Intent = "chat"
			if resp.Reply == "" {
				resp.Reply = "没听出金额呢，可以说得具体一点，比如「中午吃面 25 微信」。"
			}
			return resp, nil
		}
		resp.Drafts = kept
		if resp.Reply == "" {
			resp.Reply = fmt.Sprintf("帮你生成了 %d 条草稿，确认一下就能保存～", len(kept))
		}
	case "query":
		resp.Query = validateChatQuery(m.Query, ctx, parseContextToday(ctx))
		resp.Reply = ""
	default:
		resp.Intent = "chat"
		if resp.Reply == "" {
			return AIChatResponse{}, errors.New("empty chat reply")
		}
	}
	return resp, nil
}

func validateAIChatAnswer(content string) (string, error) {
	obj, err := extractJSONObject(content)
	if err != nil {
		return "", err
	}
	var m struct {
		Reply string `json:"reply"`
	}
	if err := json.Unmarshal([]byte(obj), &m); err != nil {
		return "", err
	}
	reply := strings.TrimSpace(m.Reply)
	if reply == "" {
		return "", errors.New("empty reply")
	}
	return truncateRunes(reply, maxChatReplyRunes), nil
}

func (a *api) handleAIChat(w http.ResponseWriter, r *http.Request) {
	start := time.Now()
	auth := authFromRequest(r)
	stage, intent := "", ""
	defer func() {
		a.logger.Printf("time=%s msg=ai_chat user=%s stage=%s intent=%s duration=%s",
			start.UTC().Format(time.RFC3339Nano), auth.User.Username, stage, intent,
			time.Since(start).Round(time.Millisecond))
	}()

	if a.ai == nil || !a.ai.ready() {
		writeError(w, http.StatusServiceUnavailable, "ai_not_configured")
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, maxChatRequestBytes)
	var req AIChatRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			writeError(w, http.StatusRequestEntityTooLarge, "too_large")
			return
		}
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	stage = strings.ToLower(strings.TrimSpace(req.Stage))
	msgs := sanitizeChatMessages(req.Messages)
	if len(msgs) == 0 || msgs[len(msgs)-1].Role != "user" || (stage != "plan" && stage != "answer") {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}

	ctx, cancel := context.WithTimeout(r.Context(), a.ai.timeout)
	defer cancel()
	select {
	case a.ai.requests <- struct{}{}:
		defer func() { <-a.ai.requests }()
	case <-ctx.Done():
		writeError(w, http.StatusGatewayTimeout, "timeout")
		return
	}

	if stage == "plan" {
		content, err := a.ai.chat.Complete(ctx, aiChatPlanSystemPrompt, buildAIChatPlanPrompt(req.Context, msgs))
		if err != nil {
			if r.Context().Err() != nil {
				return
			}
			writeError(w, http.StatusBadGateway, "llm_failed")
			return
		}
		resp, err := validateAIChatPlan(content, req.Context)
		if err != nil {
			writeError(w, http.StatusBadGateway, "llm_failed")
			return
		}
		intent = resp.Intent
		resp.Model = a.ai.modelName()
		resp.ElapsedMS = time.Since(start).Milliseconds()
		writeJSON(w, http.StatusOK, resp)
		return
	}

	content, err := a.ai.chat.Complete(ctx, aiChatAnswerSystemPrompt, buildAIChatAnswerPrompt(req.Context, msgs, req.Data))
	if err != nil {
		if r.Context().Err() != nil {
			return
		}
		writeError(w, http.StatusBadGateway, "llm_failed")
		return
	}
	reply, err := validateAIChatAnswer(content)
	if err != nil {
		writeError(w, http.StatusBadGateway, "llm_failed")
		return
	}
	intent = "answer"
	writeJSON(w, http.StatusOK, AIChatResponse{
		Intent:    "answer",
		Reply:     reply,
		Model:     a.ai.modelName(),
		ElapsedMS: time.Since(start).Milliseconds(),
	})
}
