package main

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"
)

// monthObservation 模拟手机查一个月账单的结果（和 assistant_query_runner.dart 的结构一致）。
func monthObservation(n int) json.RawMessage {
	bills := make([]map[string]any, n)
	for i := range bills {
		bills[i] = map[string]any{
			"date": "2026-12-20 12:00", "type": "expense", "amount": fmt.Sprintf("%d.00", i+1),
			"category": "三餐四季/早午晚餐", "title": fmt.Sprintf("账单%d", i+1), "merchant": "某某旗舰店", "member": "小橙",
			"account": "微信支付", "tags": []string{"淘宝"}, "note": strings.Repeat("很长的商品说明", 20),
		}
	}
	raw, _ := json.Marshal(map[string]any{"filters": "支出", "ranges": []any{map[string]any{
		"label": "本月", "start": "2026-12-01", "end": "2026-12-23", "truncated": false, "bills": bills,
		"summary": map[string]any{"count": n, "expense": "16108.40", "by_category": []any{
			map[string]any{"name": "生活杂货铺", "amount": "6200.10", "count": 40},
			map[string]any{"name": "三餐四季", "amount": "5400.30", "count": 45},
			map[string]any{"name": "公司", "amount": "1200.00", "count": 6},
		}},
	}}})
	return raw
}

func TestLargeObservationKeepsSummary(t *testing.T) {
	raw := monthObservation(125)
	if len(raw) < 50000 {
		t.Fatalf("测试数据应当远超上限，got %d", len(raw))
	}
	p := buildAIAgentUserPrompt(AIContext{Today: "2026-12-23"}, []AIChatMessage{{Role: "user", Content: "这个月的钱都花哪里了"}},
		[]AIAgentObservation{{Action: "bill.query", Summary: "查询完成（支出）", Data: raw}})
	for _, want := range []string{"16108.40", "生活杂货铺", "6200.10", "明细共 125 笔", "账单125"} {
		if !strings.Contains(p, want) {
			t.Errorf("prompt 里缺少 %q", want)
		}
	}
	if strings.Contains(p, `"账单1"`) {
		t.Error("应优先保留金额大的明细")
	}
	out, err := fitObservationData(raw, maxObservationBytes)
	if err != nil || len(out) > maxObservationBytes {
		t.Fatalf("len=%d err=%v", len(out), err)
	}
	small := json.RawMessage(`{"total":1,"bills":[{"id":3}]}`)
	if got, _ := fitObservationData(small, maxObservationBytes); string(got) != string(small) {
		t.Fatalf("没超限不应改动：%s", got)
	}
}

func TestObservationTooLargeIsReportedNotDropped(t *testing.T) {
	raw := json.RawMessage(`{"blob":"` + strings.Repeat("x", maxObservationBytes+1) + `"}`)
	p := buildAIAgentUserPrompt(AIContext{}, []AIChatMessage{{Role: "user", Content: "?"}}, []AIAgentObservation{{Action: "bill.query", Data: raw}})
	if !strings.Contains(p, "查询结果太大没能带上") {
		t.Fatal("放不下时要告诉模型，不能悄悄丢掉")
	}
}
