package main

import (
	"regexp"
	"strings"
	"unicode/utf8"
)

// 注：这些规则是启发式脱敏，用于保护发给云端模型前的 OCR 文本，
// 不追求完整还原所有格式。

var (
	idCardCandidateRe = regexp.MustCompile(`[0-9]{17}[0-9Xx]`)
	phoneCandidateRe  = regexp.MustCompile(`\+?86[ -]?1[3-9][0-9]{9}|1[3-9][0-9]{9}`)
	// 12 位及以上连续数字，允许数字间有空格或连字符（银行卡、订单号等）。
	longDigitsRe = regexp.MustCompile(`\b[0-9]([ -]?[0-9]){11,}\b`)
	// 含字母的长串（例如 A202612181234567890 这类订单号）。
	longTokenRe = regexp.MustCompile(`\b[0-9A-Za-z]{12,}\b`)

	// 地址：保留到「区/县」，后面的门牌号等打码。
	addressDistrictRe = regexp.MustCompile(`[\p{Han}]{1,12}(区|县)[^，。；;,\n]{1,60}?(号|室|栋|单元|楼|座)[^，。；;,\n]{0,30}`)
	addressStreetRe   = regexp.MustCompile(`[\p{Han}]{1,12}(街道|镇)[^，。；;,\n]{1,60}?(号|室|栋|单元|楼|座)[^，。；;,\n]{0,30}`)
	addressRoadRe     = regexp.MustCompile(`([\p{Han}]{1,8}(路|街|大道|巷))[0-9A-Za-z#\-—\s]{1,10}(号|室|栋|单元|楼|座)[^，。；;,\n]{0,30}`)
)

// desensitizeText 对一段 OCR 文本做脱敏，供发送给 DeepSeek 使用。
func desensitizeText(text string) string {
	out := maskIDCards(text)
	out = maskPhones(out)
	out = maskLongDigits(out)
	out = maskLongToken(out)
	out = maskAddresses(out)
	return out
}

func isASCIIDigitByte(b byte) bool { return b >= '0' && b <= '9' }

func isASCIIAlnumByte(b byte) bool {
	return (b >= '0' && b <= '9') || (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z')
}

// maskIDCards 保留身份证号后 4 位，其余字符替换为 *。
func maskIDCards(text string) string {
	matches := idCardCandidateRe.FindAllStringIndex(text, -1)
	if len(matches) == 0 {
		return text
	}
	var b strings.Builder
	last := 0
	for _, m := range matches {
		start, end := m[0], m[1]
		if start > 0 && isASCIIAlnumByte(text[start-1]) {
			continue
		}
		if end < len(text) && isASCIIAlnumByte(text[end]) {
			continue
		}
		b.WriteString(text[last:start])
		b.WriteString(maskKeepLast4(text[start:end]))
		last = end
	}
	b.WriteString(text[last:])
	return b.String()
}

func maskKeepLast4(s string) string {
	runes := []rune(s)
	if len(runes) <= 4 {
		return s
	}
	var b strings.Builder
	for i, r := range runes {
		if i < len(runes)-4 {
			b.WriteByte('*')
		} else {
			b.WriteRune(r)
		}
	}
	return b.String()
}

func maskPhones(text string) string {
	matches := phoneCandidateRe.FindAllStringIndex(text, -1)
	if len(matches) == 0 {
		return text
	}
	var b strings.Builder
	last := 0
	for _, m := range matches {
		start, end := m[0], m[1]
		if start > 0 && isASCIIDigitByte(text[start-1]) {
			continue
		}
		if end < len(text) && isASCIIDigitByte(text[end]) {
			continue
		}
		raw := text[start:end]
		digits := digitsOnly(raw)
		if len(digits) < 11 {
			continue
		}
		phone11 := digits[len(digits)-11:]
		masked := phone11[:3] + "****" + phone11[7:]
		b.WriteString(text[last:start])
		b.WriteString(masked)
		last = end
	}
	b.WriteString(text[last:])
	return b.String()
}

func digitsOnly(s string) string {
	var b strings.Builder
	for _, r := range s {
		if r >= '0' && r <= '9' {
			b.WriteRune(r)
		}
	}
	return b.String()
}

// maskLongDigits 保留 12 位以上数字串的后 4 位，其余数字换成 *，保留原有分隔符。
func maskLongDigits(text string) string {
	return longDigitsRe.ReplaceAllStringFunc(text, func(match string) string {
		if len(digitsOnly(match)) < 12 {
			return match
		}
		runes := []rune(match)
		digitTotal := 0
		for _, r := range runes {
			if r >= '0' && r <= '9' {
				digitTotal++
			}
		}
		if digitTotal < 12 {
			return match
		}
		var b strings.Builder
		seenDigits := 0
		for _, r := range runes {
			if r >= '0' && r <= '9' {
				seenDigits++
				if seenDigits <= digitTotal-4 {
					b.WriteByte('*')
				} else {
					b.WriteRune(r)
				}
			} else {
				b.WriteRune(r)
			}
		}
		return b.String()
	})
}

// maskLongToken 处理带字母的长订单号（含数字的 12 位以上英文数字串），保留后 4 位。
func maskLongToken(text string) string {
	return longTokenRe.ReplaceAllStringFunc(text, func(match string) string {
		hasDigit := false
		for _, r := range match {
			if r >= '0' && r <= '9' {
				hasDigit = true
				break
			}
		}
		if !hasDigit {
			return match
		}
		runes := []rune(match)
		if len(runes) <= 4 {
			return match
		}
		var b strings.Builder
		for i, r := range runes {
			if i < len(runes)-4 {
				b.WriteByte('*')
			} else {
				b.WriteRune(r)
			}
		}
		return b.String()
	})
}

// maskAddresses 保留到区/县（或街道/镇、道路名），后面的门牌号等替换为 ***。
func maskAddresses(text string) string {
	out := text
	for _, re := range []*regexp.Regexp{addressDistrictRe, addressStreetRe, addressRoadRe} {
		out = maskAddressWithRe(out, re)
	}
	return out
}

func maskAddressWithRe(text string, re *regexp.Regexp) string {
	return re.ReplaceAllStringFunc(text, func(match string) string {
		// 找到最后一个「区/县/街道/镇/道路名」边界，保留它及之前的内容。
		sub := re.FindStringSubmatchIndex(match)
		if len(sub) < 4 {
			return match
		}
		// 每个地址正则的第一个捕获组就是要保留的边界（区/县、街道/镇、道路名）。
		cutBytes := sub[3]
		return match[:cutBytes] + "***"
	})
}

// characterCount 与 strings.Count 不同：按 Unicode 码点计数（ocr_chars 用）。
func characterCount(s string) int { return utf8.RuneCountInString(s) }
