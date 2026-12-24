package main

import (
	"strings"
	"testing"
)

func reflectTestContext() AIContext {
	return AIContext{
		Today: "2026-12-22", Me: "小橙", Members: []string{"小橙", "小团"},
		ExpenseCategories: []AICategoryNode{{Name: "餐饮", Children: []string{"正餐", "奶茶"}}, {Name: "交通", Children: []string{"打车"}}},
		Tags:              []AICategoryNode{{Name: "下午茶"}},
		Accounts:          []AIAccountContext{{Name: "微信支付", Kind: "wechat"}, {Name: "支付宝", Kind: "alipay"}},
		AI: &AIPrefsContext{Rules: []AIRuleContext{
			{ID: "u1", Text: "打车都归到交通", Keywords: []string{"滴滴"}, Category: "交通/打车"},
			{ID: "l1", Source: "learned", Text: "喜茶用微信支付", Keywords: []string{"喜茶"}, Account: "微信支付"},
		}},
	}
}

func TestReflectOnlyRemovesLearnedRulesAndWhitelistsNames(t *testing.T) {
	out, err := validateAIReflect(`{"summary":"喜茶改用支付宝","rules":[
		{"text":"喜茶用支付宝","keywords":["喜茶"],"account":"支付宝","category":"不存在的分类","scope_type":"ledger"}],
		"remove":["l1","u1","nope","l1"]}`, reflectTestContext())
	if err != nil {
		t.Fatal(err)
	}
	if len(out.Remove) != 1 || out.Remove[0] != "l1" {
		t.Fatalf("只能删自动总结的经验，got %v", out.Remove)
	}
	if len(out.Rules) != 1 || out.Rules[0].Account != "支付宝" || out.Rules[0].Category != "" || out.Rules[0].ScopeType != "personal" {
		t.Fatalf("rules = %+v", out.Rules)
	}
	broad, err := validateAIReflect(`{"rules":[
		{"text":"都归正餐","category":"餐饮/正餐"},
		{"text":"标题写短","category":"餐饮/正餐","title_mode":"简短"}]}`, reflectTestContext())
	if err != nil || len(broad.Rules) != 1 || broad.Rules[0].Category != "" || broad.Rules[0].TitleMode != "简短" {
		t.Fatalf("没有关键词的经验不能带分类，got %+v %v", broad.Rules, err)
	}
	empty, err := validateAIReflect(`{"summary":"没有规律","rules":[],"remove":[]}`, reflectTestContext())
	if err != nil || len(empty.Rules) != 0 {
		t.Fatalf("没有规律时应返回空结果，got %+v %v", empty, err)
	}
}

func TestReflectPromptMasksAndListsExisting(t *testing.T) {
	p := buildAIReflectPrompt(AIReflectRequest{
		Context:   reflectTestContext(),
		Changes:   []AIReflectChange{{Merchant: "喜茶", Fields: []AIReflectField{{Field: "备注", Before: "电话 13800138000", After: "多肉葡萄"}}}},
		Forgotten: []string{"奶茶打上下午茶标签"},
	})
	for _, want := range []string{"id=l1", "id=u1", "用户删掉过的经验", "奶茶打上下午茶标签", "138****8000"} {
		if !strings.Contains(p, want) {
			t.Errorf("prompt 缺少 %q", want)
		}
	}
	if strings.Contains(p, "13800138000") || strings.Contains(p, "【本次是") {
		t.Error("prompt 不应包含原始手机号或图片段落")
	}
}

func TestPromptMasksMemoriesAndOrdersPreferences(t *testing.T) {
	ctx := reflectTestContext()
	ctx.Mode = "auto"
	ctx.Accounts[0].Note = "绑定 13800138000"
	ctx.Hints = []AIHint{{Note: "喜茶 送到 13900139000"}}
	ctx.AI.CustomFocus = "标题里带上口味"
	ctx.AI.Memories = []AIMemoryContext{{Merchant: "喜茶", NoteStyle: "电话 13700137000"}}
	p := buildAIUserPrompt(ctx, []string{"喜 茶\n滴滴出行"})
	for _, raw := range []string{"13800138000", "13900139000", "13700137000"} {
		if strings.Contains(p, raw) {
			t.Errorf("%s 没有脱敏", raw)
		}
	}
	last := -1
	for _, want := range []string{"用户自己写的要求", "用户教过的规则", "用户让你记住的商户", "自动总结的经验"} {
		at := strings.Index(p, want)
		if at <= last {
			t.Fatalf("%q 缺失或顺序不对", want)
		}
		last = at
	}
	if ctx.Hints[0].Note != "喜茶 送到 13900139000" {
		t.Error("脱敏不应修改调用方的数据")
	}
}

func TestAgentV2ActionsOnlyForNewClients(t *testing.T) {
	content := `{"reply":"确认一下","actions":[
		{"name":"bill.create","arguments":{"type":"expense","amount_cents":2500}},
		{"name":"bill.create","arguments":{"type":"expense","amount_cents":3250}},
		{"name":"memory.add","arguments":{"text":"x"}},
		{"name":"prompt.set","arguments":{"text":"y"}}]}`
	v2, err := validateAgentOutput(content, 2)
	if err != nil || len(v2.Actions) != 3 {
		t.Fatalf("新客户端：多笔记账 + 最多一个写动作，got %+v %v", v2.Actions, err)
	}
	v1, err := validateAgentOutput(content, 0)
	if err != nil || len(v1.Actions) != 0 {
		t.Fatalf("老客户端不认识新动作，不应下发，got %+v %v", v1.Actions, err)
	}
}
