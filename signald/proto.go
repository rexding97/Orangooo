package main

import (
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"regexp"
	"slices"
	"strconv"
)

// 数值上限。改动会影响手机端，须与协议文档一致。
const (
	maxMessageBytes = 8 << 10
	// 超过 maxMessageBytes 但不超过它的消息会收到 too_large；再大就直接断开。
	maxFrameBytes  = 64 << 10
	maxWatch       = 64
	maxInviteTTLMs = 600_000
	maxRequestID   = 64
	maxTokenChars  = 128
)

const (
	errPeerOffline   = "peer_offline"
	errRateLimited   = "rate_limited"
	errTooLarge      = "too_large"
	errInviteExpired = "invite_expired"
	errBadRequest    = "bad_request"
)

var errInvalid = errors.New("invalid message")

// clientMessage 是认证之后客户端可以发的所有消息。
type clientMessage struct {
	Type      string          `json:"type"`
	ID        string          `json:"id"`
	To        string          `json:"to"`
	Token     string          `json:"token"`
	TokenHash string          `json:"token_hash"`
	TTLMs     int64           `json:"ttl_ms"`
	Watch     []string        `json:"watch"`
	Body      json.RawMessage `json:"body"`
}

type challengeMessage struct {
	Type  string `json:"type"`
	Nonce string `json:"nonce"`
}

type readyMessage struct {
	Type         string   `json:"type"`
	ServerTimeMs int64    `json:"server_time_ms"`
	StunPort     int      `json:"stun_port"`
	Online       []string `json:"online"`
}

type presenceMessage struct {
	Type     string `json:"type"`
	DeviceID string `json:"device_id"`
	Online   bool   `json:"online"`
}

type forwardMessage struct {
	Type      string          `json:"type"`
	From      string          `json:"from"`
	TokenHash string          `json:"token_hash,omitempty"`
	Body      json.RawMessage `json:"body"`
}

type resultMessage struct {
	Type  string `json:"type"`
	ID    string `json:"id"`
	OK    bool   `json:"ok"`
	Error string `json:"error,omitempty"`
}

func encode(v any) []byte {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		panic("encode outgoing message") // 只编码本程序自己的类型和已校验过的 JSON
	}
	return bytes.TrimRight(buf.Bytes(), "\n")
}

func b64(b []byte) string { return base64.RawURLEncoding.EncodeToString(b) }

// decodeB64 只接受唯一写法：标准库默认会放过换行和多余的尾部比特，
// 那样同一个编号会有多种字符串形式。
func decodeB64(s string) ([]byte, bool) {
	b, err := base64.RawURLEncoding.DecodeString(s)
	return b, err == nil && b64(b) == s
}

// isHash 判断是否为 32 字节摘要的文本形式（设备编号、口令摘要都是）。
func isHash(s string) bool {
	if len(s) != 43 {
		return false
	}
	b, ok := decodeB64(s)
	return ok && len(b) == sha256.Size
}

func hashText(b []byte) string {
	sum := sha256.Sum256(b)
	return b64(sum[:])
}

// signingInput 返回某用途下的签名内容：前缀 + 去掉顶层 sig 的规范 JSON。
func signingInput(purpose string, fields map[string]any) ([]byte, error) {
	unsigned := make(map[string]any, len(fields))
	for k, v := range fields {
		if k != "sig" {
			unsigned[k] = v
		}
	}
	return appendCanonical([]byte("mikanoo/"+purpose+"/v1\n"), unsigned)
}

var canonicalInt = regexp.MustCompile(`^(0|-?[1-9][0-9]*)$`)

// appendCanonical 写出规范 JSON。不用 encoding/json，是因为它会转义 < > & 和 U+2028，
// 与手机端 Dart 的 jsonEncode 不一致，签名会对不上。
func appendCanonical(dst []byte, v any) ([]byte, error) {
	switch v := v.(type) {
	case nil:
		return append(dst, "null"...), nil
	case bool:
		return strconv.AppendBool(dst, v), nil
	case json.Number:
		if !canonicalInt.MatchString(v.String()) {
			return nil, errInvalid
		}
		return append(dst, v...), nil
	case string:
		return appendCanonicalString(dst, v), nil
	case []any:
		dst = append(dst, '[')
		for i, item := range v {
			if i > 0 {
				dst = append(dst, ',')
			}
			var err error
			if dst, err = appendCanonical(dst, item); err != nil {
				return nil, err
			}
		}
		return append(dst, ']'), nil
	case map[string]any:
		keys := make([]string, 0, len(v))
		for k := range v {
			keys = append(keys, k)
		}
		slices.Sort(keys)
		dst = append(dst, '{')
		for i, k := range keys {
			if i > 0 {
				dst = append(dst, ',')
			}
			dst = append(appendCanonicalString(dst, k), ':')
			var err error
			if dst, err = appendCanonical(dst, v[k]); err != nil {
				return nil, err
			}
		}
		return append(dst, '}'), nil
	}
	return nil, errInvalid
}

func appendCanonicalString(dst []byte, s string) []byte {
	const hex = "0123456789abcdef"
	dst = append(dst, '"')
	for i := 0; i < len(s); i++ {
		switch c := s[i]; {
		case c == '"' || c == '\\':
			dst = append(dst, '\\', c)
		case c == '\b':
			dst = append(dst, `\b`...)
		case c == '\f':
			dst = append(dst, `\f`...)
		case c == '\n':
			dst = append(dst, `\n`...)
		case c == '\r':
			dst = append(dst, `\r`...)
		case c == '\t':
			dst = append(dst, `\t`...)
		case c < 0x20:
			dst = append(dst, '\\', 'u', '0', '0', hex[c>>4], hex[c&15])
		default:
			dst = append(dst, c)
		}
	}
	return append(dst, '"')
}

// verifyAuth 校验认证消息，返回设备编号和关注列表。
// 字段从参与验签的同一份内容里取，避免“验的是一份、用的是另一份”。
func verifyAuth(raw []byte, nonce string) (deviceID string, watch map[string]struct{}, err error) {
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	var fields map[string]any
	if dec.Decode(&fields) != nil {
		return "", nil, errInvalid
	}
	if _, err := dec.Token(); err != io.EOF {
		return "", nil, errInvalid
	}
	text := func(key string) string { s, _ := fields[key].(string); return s }
	if text("type") != "auth" || text("nonce") != nonce {
		return "", nil, errInvalid
	}
	if _, ok := fields["ts_ms"].(json.Number); !ok {
		return "", nil, errInvalid
	}
	pub, okPub := decodeB64(text("pubkey"))
	sig, okSig := decodeB64(text("sig"))
	if !okPub || !okSig || len(pub) != ed25519.PublicKeySize || len(sig) != ed25519.SignatureSize {
		return "", nil, errInvalid
	}
	deviceID = text("device_id")
	if deviceID != hashText(pub) {
		return "", nil, errInvalid
	}
	input, err := signingInput("auth", fields)
	if err != nil || !ed25519.Verify(pub, input, sig) {
		return "", nil, errInvalid
	}
	items, ok := fields["watch"].([]any)
	if !ok {
		return "", nil, errInvalid
	}
	ids := make([]string, len(items))
	for i, item := range items {
		if ids[i], ok = item.(string); !ok {
			return "", nil, errInvalid
		}
	}
	watch, ok = watchSet(deviceID, ids)
	if !ok {
		return "", nil, errInvalid
	}
	return deviceID, watch, nil
}

// watchSet 校验关注列表并去重；关注自己没有意义，忽略。
func watchSet(self string, ids []string) (map[string]struct{}, bool) {
	if len(ids) > maxWatch {
		return nil, false
	}
	set := make(map[string]struct{}, len(ids))
	for _, id := range ids {
		if !isHash(id) {
			return nil, false
		}
		if id != self {
			set[id] = struct{}{}
		}
	}
	return set, true
}
