package main

import (
	"strings"
	"testing"
)

func TestDesensitizeText(t *testing.T) {
	t.Run("身份证保留后4位", func(t *testing.T) {
		out := desensitizeText("身份证 11010119900101123X 已核验")
		if strings.Contains(out, "11010119900101") {
			t.Fatalf("id card leaked: %s", out)
		}
		if !strings.Contains(out, "********") || !strings.Contains(out, "123X") {
			t.Fatalf("id card should keep last 4: %s", out)
		}
	})

	t.Run("手机号格式化为 138****1234", func(t *testing.T) {
		cases := []string{
			"联系电话 13812341234 请查收",
			"电话:+8613812341234",
			"电话 86 13812341234",
		}
		for _, in := range cases {
			out := desensitizeText(in)
			if !strings.Contains(out, "138****1234") {
				t.Fatalf("%q -> %q, want masked phone", in, out)
			}
			if strings.Contains(out, "13812341234") {
				t.Fatalf("%q leaked phone: %q", in, out)
			}
		}
		// 不能把长数字/卡号里的 11 位误判为手机号。
		out := desensitizeText("卡号 6222021234567890123")
		if strings.Contains(out, "****1234") {
			t.Fatalf("card wrongly masked as phone: %s", out)
		}
		if !strings.Contains(out, "90123") && !strings.Contains(out, "0123") {
			t.Fatalf("card last 4 should be kept: %s", out)
		}
	})

	t.Run("银行卡与长数字保留后4位", func(t *testing.T) {
		out := desensitizeText("银行卡 6222 0212 3456 7890 123")
		if strings.Contains(out, "6222") || strings.Contains(out, "7890") {
			t.Fatalf("card leaked: %s", out)
		}
		if !strings.Contains(out, "123") || !strings.Contains(out, "*") {
			t.Fatalf("card should be masked with last4: %s", out)
		}
		order := desensitizeText("交易单号 4200001234202412181234567890")
		if strings.Contains(order, "420000123") {
			t.Fatalf("order leaked: %s", order)
		}
		if !strings.Contains(order, "7890") {
			t.Fatalf("order should keep last 4 digits: %s", order)
		}
		// 11 位以下的数字不应被误伤。
		if got := desensitizeText("金额 12345678901"); got != "金额 12345678901" {
			t.Fatalf("11 digits should stay (not a phone): %s", got)
		}
	})

	t.Run("带字母的长订单号", func(t *testing.T) {
		out := desensitizeText("订单号 A202612181234567890 已发货")
		if strings.Contains(out, "A20261218") {
			t.Fatalf("alnum order leaked: %s", out)
		}
		if !strings.Contains(out, "7890") {
			t.Fatalf("alnum order keep last4: %s", out)
		}
		// 普通英文单词不受影响。
		if got := desensitizeText("merchant: Supermarket"); got != "merchant: Supermarket" {
			t.Fatalf("plain English changed: %s", got)
		}
	})

	t.Run("地址保留到区县并遮住门牌", func(t *testing.T) {
		in := "收货地址：浙江省杭州市西湖区文三路478号院 3 幢 2 单元 501 室，电话 13812341234"
		out := desensitizeText(in)
		if !strings.Contains(out, "浙江省杭州市西湖区") {
			t.Fatalf("district should be kept: %s", out)
		}
		if strings.Contains(out, "文三路") || strings.Contains(out, "478") || strings.Contains(out, "501") {
			t.Fatalf("address detail leaked: %s", out)
		}
		if !strings.Contains(out, "***") {
			t.Fatalf("address should be masked: %s", out)
		}
		if !strings.Contains(out, "138****1234") {
			t.Fatalf("phone in address text should be masked too: %s", out)
		}
		// 街道/道路名作边界时保留到道路名。
		out2 := desensitizeText("地址 望京街道阜通东大街6号")
		if !strings.Contains(out2, "望京街道") || strings.Contains(out2, "6号") {
			t.Fatalf("street address masking: %s", out2)
		}
		out3 := desensitizeText("送到文三路478号")
		if !strings.Contains(out3, "文三路") || strings.Contains(out3, "478号") {
			t.Fatalf("road address masking: %s", out3)
		}
	})

	t.Run("人名与普通商户不处理", func(t *testing.T) {
		in := "商户：喜茶 多肉葡萄 备注：给小王带一杯，金额 23.50 元，时间 2026-12-18 19:42:00"
		if out := desensitizeText(in); out != in {
			t.Fatalf("normal text should not change:\n in=%s\nout=%s", in, out)
		}
	})
}
