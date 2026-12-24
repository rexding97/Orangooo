package main

import (
	"bytes"
	"crypto/ed25519"
	"encoding/json"
	"flag"
	"maps"
	"os"
	"strings"
	"testing"
)

var update = flag.Bool("update", false, "重写 testdata/auth_vector.json")

// authVector 是给手机端对照的固定签名样例。
type authVector struct {
	Comment    string `json:"comment"`
	Seed       string `json:"seed"`
	PublicKey  string `json:"public_key"`
	DeviceID   string `json:"device_id"`
	Nonce      string `json:"nonce"`
	Purpose    string `json:"purpose"`
	Message    any    `json:"message"`
	SignedText string `json:"signed_text"`
	Sig        string `json:"sig"`
	Canonical  []struct {
		Input any    `json:"input"`
		Text  string `json:"text"`
	} `json:"canonical"`
}

func decodeNumber(t *testing.T, raw []byte, dst any) {
	t.Helper()
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	if err := dec.Decode(dst); err != nil {
		t.Fatal(err)
	}
}

func buildAuthVector(t *testing.T) authVector {
	t.Helper()
	seed := make([]byte, ed25519.SeedSize)
	nonce := make([]byte, 32)
	for i := range seed {
		seed[i], nonce[i] = byte(i), byte(0xff-i)
	}
	d := newDeviceFromSeed(seed)
	peers := []string{newDeviceFromSeed(bytes.Repeat([]byte{1}, 32)).id, newDeviceFromSeed(bytes.Repeat([]byte{2}, 32)).id}
	msg := map[string]any{
		"type": "auth", "device_id": d.id, "pubkey": b64(d.pub), "nonce": b64(nonce),
		"ts_ms": json.Number("1798000000000"), "watch": []any{peers[0], peers[1]},
	}
	input, err := signingInput("auth", msg)
	if err != nil {
		t.Fatal(err)
	}
	v := authVector{
		Comment: "固定测试向量，私钥只用于测试。二进制均为不带填充的 base64url；signed_text 是被签名的 UTF-8 文本。",
		Seed:    b64(seed), PublicKey: b64(d.pub), DeviceID: d.id, Nonce: b64(nonce), Purpose: "auth",
		Message: msg, SignedText: string(input), Sig: b64(ed25519.Sign(d.priv, input)),
	}
	for _, in := range []string{
		`{"b":1,"a":{"d":[true,false,null],"c":-5},"B":0}`,
		`{"t":"橙团 😀 <a>&'/ \" \\ \u0008\u000c\n\r\t\u0001\u001f\u007f\u2028"}`,
		`{"z":[],"y":{},"x":"","n":9007199254740993}`,
	} {
		var value any
		decodeNumber(t, []byte(in), &value)
		text, err := appendCanonical(nil, value)
		if err != nil {
			t.Fatal(err)
		}
		v.Canonical = append(v.Canonical, struct {
			Input any    `json:"input"`
			Text  string `json:"text"`
		}{value, string(text)})
	}
	return v
}

func TestAuthVectorFile(t *testing.T) {
	const path = "testdata/auth_vector.json"
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	enc.SetIndent("", "  ")
	if err := enc.Encode(buildAuthVector(t)); err != nil {
		t.Fatal(err)
	}
	if *update {
		if err := os.WriteFile(path, buf.Bytes(), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	got, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, buf.Bytes()) {
		t.Fatal("签名格式变了，手机端会对不上；确属有意修改才用 -update 重写")
	}
	// 只用文件内容走一遍真正的验证路径。
	var v authVector
	decodeNumber(t, got, &v)
	msg := v.Message.(map[string]any)
	msg["sig"] = v.Sig
	id, watch, err := verifyAuth(encode(msg), v.Nonce)
	if err != nil || id != v.DeviceID || len(watch) != 2 {
		t.Fatalf("id=%s watch=%v err=%v", id, watch, err)
	}
}

func TestCanonicalText(t *testing.T) {
	var v any
	decodeNumber(t, []byte(`{ "b" : 1, "a" : "<\u0001\u2028中" , "sig":"x"}`), &v)
	got, err := signingInput("auth", v.(map[string]any))
	if want := "mikanoo/auth/v1\n{\"a\":\"<\\u0001\u2028中\",\"b\":1}"; err != nil || string(got) != want {
		t.Fatalf("got %q err=%v", got, err)
	}
	for _, bad := range []string{"1.0", "1e3", "-0", "0.5"} {
		if _, err := appendCanonical(nil, json.Number(bad)); err == nil {
			t.Errorf("%s 应被拒绝", bad)
		}
	}
}

func TestVerifyAuthRejects(t *testing.T) {
	d, other := newDevice(t), newDevice(t)
	const nonce = "the-nonce"
	base := d.authFields(nonce, other.id)
	sign := func(edit func(m map[string]any)) []byte {
		m := maps.Clone(base)
		if edit != nil {
			edit(m)
		}
		return d.sign(t, m)
	}
	if _, _, err := verifyAuth(sign(nil), nonce); err != nil {
		t.Fatalf("正常消息被拒: %v", err)
	}
	tooMany := make([]any, maxWatch+1)
	for i := range tooMany {
		tooMany[i] = hashText([]byte{byte(i)})
	}
	tamper := func(edit func(m map[string]any)) []byte {
		var m map[string]any
		decodeNumber(t, sign(nil), &m)
		edit(m)
		return encode(m)
	}
	cases := map[string][]byte{
		"旧 nonce":    sign(func(m map[string]any) { m["nonce"] = "old" }),
		"类型不对":       sign(func(m map[string]any) { m["type"] = "hello" }),
		"冒用别人编号":     sign(func(m map[string]any) { m["device_id"] = other.id }),
		"别人的公钥":      sign(func(m map[string]any) { m["device_id"], m["pubkey"] = other.id, b64(other.pub) }),
		"公钥长度不对":     sign(func(m map[string]any) { m["pubkey"] = b64(d.pub[:31]) }),
		"关注太多":       sign(func(m map[string]any) { m["watch"] = tooMany }),
		"关注编号不合法":    sign(func(m map[string]any) { m["watch"] = []any{"x"} }),
		"缺关注":        sign(func(m map[string]any) { delete(m, "watch") }),
		"缺时间":        sign(func(m map[string]any) { delete(m, "ts_ms") }),
		"时间是小数":      tamper(func(m map[string]any) { m["ts_ms"] = json.Number("1.5") }),
		"签名后改关注":     tamper(func(m map[string]any) { m["watch"] = []any{} }),
		"签名后加字段":     tamper(func(m map[string]any) { m["extra"] = "1" }),
		"没有签名":       tamper(func(m map[string]any) { delete(m, "sig") }),
		"签名后带多余内容":   append(sign(nil), []byte(" {}")...),
		"不是对象":       []byte(`[]`),
		"不是 JSON":    []byte(`hi`),
		"base64 带换行": []byte(strings.Replace(string(sign(nil)), `"sig":"`, `"sig":"\n`, 1)),
	}
	for name, raw := range cases {
		if _, _, err := verifyAuth(raw, nonce); err == nil {
			t.Errorf("%s：应被拒绝", name)
		}
	}
	// 不认识的字段只要在签名范围内就放行，便于以后加字段。
	if _, _, err := verifyAuth(sign(func(m map[string]any) { m["future"] = "x" }), nonce); err != nil {
		t.Fatalf("已签名的新字段不应被拒: %v", err)
	}
}

func TestDecodeB64OnlyAcceptsCanonicalForm(t *testing.T) {
	for _, bad := range []string{"QQ==", "QR", "Q\nQ", "+/+/"} {
		if _, ok := decodeB64(bad); ok {
			t.Errorf("%q 应被拒绝", bad)
		}
	}
	if b, ok := decodeB64("QQ"); !ok || string(b) != "A" {
		t.Fatal("正常写法被拒")
	}
}
