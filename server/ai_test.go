package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"
	"time"
)

type fakeOCR struct {
	mu        sync.Mutex
	results   map[string]OCRResult
	err       error
	delay     time.Duration
	calls     int
	active    int
	maxActive int
	paths     []string
}

func (f *fakeOCR) Recognize(ctx context.Context, imagePath string) (OCRResult, error) {
	data, _ := os.ReadFile(imagePath)
	f.mu.Lock()
	f.calls++
	f.active++
	if f.active > f.maxActive {
		f.maxActive = f.active
	}
	f.paths = append(f.paths, imagePath)
	delay := f.delay
	results := f.results
	err := f.err
	f.mu.Unlock()
	defer func() {
		f.mu.Lock()
		f.active--
		f.mu.Unlock()
	}()
	if delay > 0 {
		select {
		case <-time.After(delay):
		case <-ctx.Done():
			return OCRResult{}, ctx.Err()
		}
	}
	if err != nil {
		return OCRResult{}, err
	}
	if res, ok := results[string(data)]; ok {
		return res, nil
	}
	return OCRResult{Text: ""}, nil
}

type fakeChat struct {
	mu      sync.Mutex
	content string
	err     error
	fn      func(ctx context.Context, system, user string) (string, error)
	delay   time.Duration
	calls   int
	systems []string
	users   []string
}

func (f *fakeChat) Complete(ctx context.Context, systemPrompt, userPrompt string) (string, error) {
	f.mu.Lock()
	f.calls++
	f.systems = append(f.systems, systemPrompt)
	f.users = append(f.users, userPrompt)
	fn := f.fn
	delay := f.delay
	content := f.content
	err := f.err
	f.mu.Unlock()
	if fn != nil {
		return fn(ctx, systemPrompt, userPrompt)
	}
	if delay > 0 {
		select {
		case <-time.After(delay):
		case <-ctx.Done():
			return "", ctx.Err()
		}
	}
	return content, err
}

func (f *fakeChat) lastPrompts() (system, user string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if len(f.systems) == 0 {
		return "", ""
	}
	return f.systems[len(f.systems)-1], f.users[len(f.users)-1]
}

func newAIServer(t *testing.T, ai *AIService) (*Store, *httptest.Server, *safeBuffer) {
	t.Helper()
	st := newTestStore(t)
	buf := &safeBuffer{}
	srv := httptest.NewServer(newAPIHandlerWithAI(st, log.New(buf, "", 0), ai))
	t.Cleanup(srv.Close)
	return st, srv, buf
}

type testUploadFile struct {
	name string
	data []byte
}

func postAIRecognize(t *testing.T, client *http.Client, baseURL, token, contextJSON string, files []testUploadFile) (int, []byte) {
	t.Helper()
	return postAIImages(t, client, baseURL+"/v1/ai/recognize", token, contextJSON, files)
}

func postAIImages(t *testing.T, client *http.Client, url, token, contextJSON string, files []testUploadFile) (int, []byte) {
	t.Helper()
	var body bytes.Buffer
	mw := multipart.NewWriter(&body)
	if contextJSON != "" {
		if err := mw.WriteField("context", contextJSON); err != nil {
			t.Fatalf("write context field: %v", err)
		}
	}
	for i, f := range files {
		name := f.name
		if name == "" {
			name = fmt.Sprintf("img-%d.jpg", i)
		}
		w, err := mw.CreateFormFile("images", name)
		if err != nil {
			t.Fatalf("create form file: %v", err)
		}
		if _, err := w.Write(f.data); err != nil {
			t.Fatalf("write file: %v", err)
		}
	}
	if err := mw.Close(); err != nil {
		t.Fatalf("close multipart: %v", err)
	}
	req, err := http.NewRequest(http.MethodPost, url, &body)
	if err != nil {
		t.Fatalf("new request: %v", err)
	}
	req.Header.Set("Content-Type", mw.FormDataContentType())
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := client.Do(req)
	if err != nil {
		t.Fatalf("POST %s: %v", url, err)
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatalf("read response: %v", err)
	}
	return resp.StatusCode, data
}

func sampleAIContext() AIContext {
	return AIContext{
		Today:    "2026-12-19",
		Timezone: "Asia/Shanghai",
		Me:       "Demo",
		Members:  []string{"Demo", "小团"},
		ExpenseCategories: []AICategoryNode{
			{Name: "餐饮", Children: []string{"正餐", "奶茶"}},
		},
		IncomeCategories: []AICategoryNode{
			{Name: "工资", Children: []string{"月薪"}},
		},
		Tags: []AICategoryNode{
			{Name: "下午茶"},
			{Name: "旅行", Children: []string{"2026 日本"}},
		},
		Accounts: []AIAccountContext{
			{Name: "微信支付", Kind: "wechat"},
			{Name: "招行信用卡", Kind: "credit", Note: "尾号 1234"},
		},
		Hints: []AIHint{
			{Note: "喜茶 多肉葡萄", Category: "餐饮/奶茶", Tags: []string{"下午茶"}, Account: "微信支付"},
		},
	}
}

func mustJSON(t *testing.T, v any) string {
	t.Helper()
	b, err := json.Marshal(v)
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	return string(b)
}

func TestValidateAIOutput(t *testing.T) {
	ctx := sampleAIContext()
	rawOCR := []string{"x", "yy", "zzz", "wwww", "vvvvv"}
	modelOutput := `{
	  "images":[
	    {"index":0,"kind":"payment"},
	    {"index":1,"kind":"product_photo"},
	    {"index":2,"kind":"weird_kind"},
	    {"index":99,"kind":"order"}
	  ],
	  "drafts":[
	    {"type":"expense","amount_cents":2350,"occurred_at":"2026-12-18T19:42:00+08:00","merchant":" 喜茶 ","note":"多肉葡萄","category":" 餐饮 / 奶茶 ","tags":["下午茶","不存在","下午茶"],"account":"微信支付","member":"Demo","image_indexes":[0,1,99,0,-1],"refund_of":0,"confidence":1.4,"reason":" 支付截图 "},
	    {"type":"expense","amount_cents":0,"image_indexes":[2]},
	    {"type":"bogus","amount_cents":100,"image_indexes":[2]},
	    {"type":"income","amount_cents":"5000","occurred_at":"not-a-date","merchant":"公司","note":null,"category":"不存在/分类","tags":["不存在"],"account":"不存在","member":"团长","image_indexes":[2,2,7],"refund_of":0,"confidence":-0.5,"reason":"工资"},
	    {"type":"refund","amount_cents":300,"occurred_at":null,"merchant":"喜茶","note":"","category":"餐饮","tags":[],"account":null,"member":null,"image_indexes":[3],"refund_of":1,"confidence":0.5,"reason":"退款"},
	    {"type":"refund","amount_cents":200,"image_indexes":[],"refund_of":0,"confidence":0.6,"reason":"退差价"}
	  ],
	  "unassigned_image_indexes":[9]
	}`

	images, drafts, unassigned, err := validateAIOutput(modelOutput, ctx, rawOCR)
	if err != nil {
		t.Fatalf("validateAIOutput: %v", err)
	}
	if len(images) != 5 {
		t.Fatalf("images len=%d, want 5", len(images))
	}
	wantKinds := []string{"payment", "product_photo", "other", "other", "other"}
	for i, want := range wantKinds {
		if images[i].Index != i || images[i].Kind != want || images[i].OCRChars != i+1 {
			t.Fatalf("images[%d]=%+v, want kind=%s chars=%d", i, images[i], want, i+1)
		}
	}
	if len(drafts) != 4 {
		t.Fatalf("drafts len=%d, want 4 (amount<=0 and bad type dropped): %+v", len(drafts), drafts)
	}

	d0 := drafts[0]
	if d0.Type != "expense" || d0.AmountCents != 2350 || d0.Merchant != "喜茶" ||
		d0.OccurredAt == nil || *d0.OccurredAt != "2026-12-18T19:42:00+08:00" ||
		d0.Category == nil || *d0.Category != "餐饮/奶茶" ||
		d0.Account == nil || *d0.Account != "微信支付" ||
		d0.Member == nil || *d0.Member != "Demo" || d0.RefundOf != nil ||
		d0.Confidence != 1 || d0.Reason != "支付截图" {
		t.Fatalf("draft[0]=%+v", d0)
	}
	if strings.Join(d0.Tags, ",") != "下午茶" {
		t.Fatalf("draft[0] tags=%v", d0.Tags)
	}
	if fmt.Sprint(d0.ImageIndexes) != "[0 1]" {
		t.Fatalf("draft[0] indexes=%v", d0.ImageIndexes)
	}

	// 非法名称全部置空；flexFloat 字符串金额可用；非法时间置 null；confidence 收敛到 0。
	d1 := drafts[1]
	if d1.Type != "income" || d1.AmountCents != 5000 || d1.OccurredAt != nil ||
		d1.Merchant != "公司" || d1.Note != "" ||
		d1.Category != nil || d1.Account != nil || d1.Member != nil ||
		d1.RefundOf != nil || d1.Confidence != 0 || d1.Tags == nil || len(d1.Tags) != 0 ||
		fmt.Sprint(d1.ImageIndexes) != "[2]" {
		t.Fatalf("draft[1]=%+v tagsNil=%v", d1, d1.Tags == nil)
	}

	// refund_of 指向被丢弃的草稿时重置为 null。
	d2 := drafts[2]
	if d2.Type != "refund" || d2.AmountCents != 300 || d2.RefundOf != nil || d2.Category == nil || *d2.Category != "餐饮" {
		t.Fatalf("draft[2]=%+v", d2)
	}
	// 没有丢弃原账单时，refund_of 正确映射到新下标。
	d3 := drafts[3]
	if d3.Type != "refund" || d3.AmountCents != 200 || d3.RefundOf == nil || *d3.RefundOf != 0 || d3.ImageIndexes == nil || len(d3.ImageIndexes) != 0 {
		t.Fatalf("draft[3]=%+v", d3)
	}

	// 没被任何 draft 使用的图片进 unassigned（不使用模型给的越界值）。
	if fmt.Sprint(unassigned) != "[4]" {
		t.Fatalf("unassigned=%v, want [4]", unassigned)
	}
}

func TestNormalizeAITitle(t *testing.T) {
	cases := []struct {
		name     string
		rawTitle string
		merchant string
		note     string
		want     string
	}{
		{name: "正常标题去首尾空白", rawTitle: "  生椰拿铁  ", merchant: "瑞幸咖啡（滨江龙湖店）", note: "生椰拿铁，少冰", want: "生椰拿铁"},
		{name: "超长截到12个字", rawTitle: "今天中午在楼下吃了很好吃的一碗牛肉面", merchant: "", note: "", want: "今天中午在楼下吃了很好吃"},
		{name: "为空退回备注第一短语", rawTitle: "", merchant: "喜茶", note: "多肉葡萄，少冰", want: "多肉葡萄"},
		{name: "纯空白标题也走备注", rawTitle: "   ", merchant: "喜茶", note: "多肉葡萄", want: "多肉葡萄"},
		{name: "备注没有标点截12个字", rawTitle: "", merchant: "", note: "今天中午在楼下吃了很好吃的一碗牛肉面", want: "今天中午在楼下吃了很好吃"},
		{name: "备注开头是标点取下一个短语", rawTitle: "", merchant: "", note: "，生椰拿铁，少冰", want: "生椰拿铁"},
		{name: "备注为空置空", rawTitle: "", merchant: "喜茶", note: "   ", want: ""},
		{name: "和商户相同退回备注", rawTitle: "喜茶", merchant: "喜茶", note: "多肉葡萄 ×1", want: "多肉葡萄 ×1"},
		{name: "和带分店名的商户相同退回备注", rawTitle: "瑞幸咖啡（滨江龙湖店）", merchant: "瑞幸咖啡（滨江龙湖店）", note: "生椰拿铁，少冰", want: "生椰拿铁"},
		{name: "包含商户主体退回备注", rawTitle: "瑞幸咖啡生椰拿铁", merchant: "瑞幸咖啡（滨江龙湖店）", note: "生椰拿铁", want: "生椰拿铁"},
		{name: "包含带括号商户全名退回备注", rawTitle: "瑞幸咖啡（滨江龙湖店）拿铁", merchant: "瑞幸咖啡（滨江龙湖店）", note: "拿铁", want: "拿铁"},
		{name: "英文分店名大小写不敏感", rawTitle: "LUCKIN COFFEE Latte", merchant: "Luckin Coffee (Binjiang)", note: "Latte", want: "Latte"},
		{name: "包含商户主体但备注为空置空", rawTitle: "喜茶多肉葡萄", merchant: "喜茶", note: "", want: ""},
		{name: "与商户无关的标题保留", rawTitle: "打车回家", merchant: "滴滴出行", note: "周五晚高峰", want: "打车回家"},
		{name: "商户为空保留标题", rawTitle: "12 月房租", merchant: "", note: "", want: "12 月房租"},
		{name: "超长含商户主体先判商户再退回备注", rawTitle: "喜茶喜茶喜茶喜茶喜茶喜茶多肉葡萄", merchant: "喜茶", note: "多肉葡萄", want: "多肉葡萄"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := normalizeAITitle(tc.rawTitle, tc.merchant, tc.note)
			if got != tc.want {
				t.Fatalf("normalizeAITitle(%q, %q, %q) = %q, want %q", tc.rawTitle, tc.merchant, tc.note, got, tc.want)
			}
		})
	}
}

func TestAIPromptsIncludeTitleGuidance(t *testing.T) {
	for _, want := range []string{
		"title 是概括",
		"2–12 个字",
		"生椰拿铁",
		"瑞幸咖啡（滨江龙湖店）",
		"不能是商户名或店名",
		"也不能带金额",
		"hints 里的 title",
	} {
		if !strings.Contains(aiSystemPrompt, want) {
			t.Fatalf("system prompt missing %q", want)
		}
	}

	ctx := sampleAIContext()
	ctx.Hints = []AIHint{
		{Note: "瑞幸 生椰拿铁", Title: "生椰拿铁", Merchant: "瑞幸咖啡", Category: "餐饮/咖啡", Tags: []string{"工作日"}, Account: "招行信用卡"},
		{Note: "没有标题的老账单", Category: "餐饮", Tags: []string{}, Account: "微信支付"},
	}
	user := buildAIUserPrompt(ctx, []string{"瑞幸咖啡 生椰拿铁 实付 9.9"})
	for _, want := range []string{
		`"title": "多肉葡萄"`,
		"hints（以前记过的相似账单，供模仿）",
		`"title":"生椰拿铁"`,
		`"note":"瑞幸 生椰拿铁"`,
	} {
		if !strings.Contains(user, want) {
			t.Fatalf("user prompt missing %q:\n%s", want, user)
		}
	}
	if strings.Contains(user, `"note":"没有标题的老账单","title"`) {
		t.Fatalf("hint without title should omit title field: %s", user)
	}
}

func TestValidateAIOutputTitles(t *testing.T) {
	ctx := sampleAIContext()
	rawOCR := []string{"a", "b", "c", "d"}
	modelOutput := `{
	  "images":[
	    {"index":0,"kind":"payment"},
	    {"index":1,"kind":"payment"},
	    {"index":2,"kind":"payment"},
	    {"index":3,"kind":"payment"}
	  ],
	  "drafts":[
	    {"type":"expense","amount_cents":990,"merchant":"瑞幸咖啡（滨江龙湖店）","title":"瑞幸咖啡（滨江龙湖店）","note":"生椰拿铁，少冰","image_indexes":[0]},
	    {"type":"expense","amount_cents":1200,"merchant":"瑞幸咖啡（滨江龙湖店）","title":"  自制抹茶拿铁  ","note":"抹茶","image_indexes":[1]},
	    {"type":"expense","amount_cents":300,"merchant":"滴滴出行","note":"打车回家。晚高峰加价","image_indexes":[2]},
	    {"type":"expense","amount_cents":100,"merchant":"便利店","title":"很长的标题一二三四五六七八九十十一十二十三","note":"","image_indexes":[3]},
	    {"type":"expense","amount_cents":50,"merchant":"便利店","title":"便利店","note":"","image_indexes":[]}
	  ],
	  "unassigned_image_indexes":[]
	}`
	_, drafts, _, err := validateAIOutput(modelOutput, ctx, rawOCR)
	if err != nil {
		t.Fatalf("validateAIOutput: %v", err)
	}
	wantTitles := []string{"生椰拿铁", "自制抹茶拿铁", "打车回家", "很长的标题一二三四五六七", ""}
	if len(drafts) != len(wantTitles) {
		t.Fatalf("drafts len=%d, want %d: %+v", len(drafts), len(wantTitles), drafts)
	}
	for i, want := range wantTitles {
		if drafts[i].Title != want {
			t.Fatalf("draft[%d].Title = %q, want %q (draft=%+v)", i, drafts[i].Title, want, drafts[i])
		}
	}
	body, err := json.Marshal(drafts)
	if err != nil {
		t.Fatalf("marshal drafts: %v", err)
	}
	for _, want := range []string{`"title":"生椰拿铁"`, `"title":""`} {
		if !strings.Contains(string(body), want) {
			t.Fatalf("response JSON missing %q: %s", want, body)
		}
	}
}

func TestValidateAIOutputFencedAndGarbage(t *testing.T) {
	ctx := sampleAIContext()
	fenced := "```json\n{\"images\":[],\"drafts\":[],\"unassigned_image_indexes\":[]}\n```"
	images, drafts, unassigned, err := validateAIOutput(fenced, ctx, []string{"a", "b"})
	if err != nil {
		t.Fatalf("fenced json: %v", err)
	}
	if len(images) != 2 || images[0].Kind != "other" || len(drafts) != 0 || fmt.Sprint(unassigned) != "[0 1]" {
		t.Fatalf("unexpected: images=%+v drafts=%+v unassigned=%v", images, drafts, unassigned)
	}
	if _, _, _, err := validateAIOutput("抱歉，我无法识别", ctx, []string{"a"}); err == nil {
		t.Fatalf("garbage output should be rejected")
	}
}

func TestAIRecognizeHappyPathDesensitizesAndLogsSafely(t *testing.T) {
	const rawText0 = "微信支付 商户 喜茶 实付 23.50 元 电话 13812341234 银行卡 6222021234567890123 收货地址：浙江省杭州市西湖区文三路478号"
	const rawText1 = "喜茶 多肉葡萄 晒图"
	ocr := &fakeOCR{results: map[string]OCRResult{
		"img-zero": {Text: rawText0},
		"img-one":  {Text: rawText1},
	}}
	chat := &fakeChat{content: `{
	  "images":[{"index":0,"kind":"payment"},{"index":1,"kind":"product_photo"}],
	  "drafts":[{
	    "type":"expense","amount_cents":2350,"occurred_at":"2026-12-18T19:42:00+08:00",
	    "merchant":"喜茶","title":"多肉葡萄","note":"多肉葡萄","category":"餐饮/奶茶","tags":["下午茶"],
	    "account":"微信支付","member":"Demo","image_indexes":[0,1],"refund_of":null,
	    "confidence":0.9,"reason":"支付截图"
	  }],
	  "unassigned_image_indexes":[]
	}`}
	cfg := AIConfig{APIKey: "sk-test-secret", BaseURL: "https://example.invalid", Model: "deepseek-chat"}
	ai := newAIService(cfg, ocr, chat)
	st, srv, logs := newAIServer(t, ai)
	client := srv.Client()
	mustAddUser(t, st, "mia", "Demo", "home", "pw")
	sess := loginViaHTTP(t, client, srv.URL, "mia", "pw", "phone-test", "手机")

	status, body := postAIRecognize(t, client, srv.URL, sess.Token, mustJSON(t, sampleAIContext()), []testUploadFile{
		{name: "a.jpg", data: []byte("img-zero")},
		{name: "b.jpg", data: []byte("img-one")},
	})
	if status != http.StatusOK {
		t.Fatalf("status=%d body=%s", status, body)
	}
	var resp AIRecognizeResponse
	if err := json.Unmarshal(body, &resp); err != nil {
		t.Fatalf("decode response: %v body=%s", err, body)
	}
	if resp.Model != "deepseek-chat" || resp.ElapsedMS < 0 || len(resp.Images) != 2 || len(resp.Drafts) != 1 {
		t.Fatalf("unexpected response: %+v", resp)
	}
	if resp.Images[0].Kind != "payment" || resp.Images[1].Kind != "product_photo" ||
		resp.Images[0].OCRChars != characterCount(rawText0) ||
		resp.Images[1].OCRChars != characterCount(rawText1) {
		t.Fatalf("images=%+v", resp.Images)
	}
	d := resp.Drafts[0]
	if d.Merchant != "喜茶" || d.Title != "多肉葡萄" || d.Category == nil || *d.Category != "餐饮/奶茶" || d.Account == nil || *d.Account != "微信支付" ||
		fmt.Sprint(d.ImageIndexes) != "[0 1]" || len(resp.UnassignedImageIndexes) != 0 {
		t.Fatalf("draft=%+v unassigned=%v", d, resp.UnassignedImageIndexes)
	}
	if !strings.Contains(string(body), `"title":"多肉葡萄"`) {
		t.Fatalf("response body missing title: %s", body)
	}

	systemPrompt, userPrompt := chat.lastPrompts()
	if !strings.Contains(systemPrompt, "只输出一个 JSON 对象") {
		t.Fatalf("system prompt missing instructions: %.80s", systemPrompt)
	}
	for _, want := range []string{
		"2026-12-19", "Asia/Shanghai", "Demo", "小团", "餐饮", "奶茶", "下午茶",
		"微信支付", "招行信用卡", "喜茶 多肉葡萄", "138****1234", "西湖区***",
	} {
		if !strings.Contains(userPrompt, want) {
			t.Fatalf("user prompt missing %q", want)
		}
	}
	for _, leaked := range []string{"13812341234", "6222021234567890123", "文三路478号"} {
		if strings.Contains(userPrompt, leaked) {
			t.Fatalf("user prompt leaked raw sensitive text %q", leaked)
		}
	}
	if !strings.Contains(userPrompt, "img") && !strings.Contains(userPrompt, "image 0") {
		t.Fatalf("user prompt should include per-image OCR section")
	}
	if !strings.Contains(userPrompt, rawText1) {
		t.Fatalf("non-sensitive OCR text missing from prompt")
	}

	logText := logs.String()
	for _, secret := range []string{"sk-test-secret", "13812341234", "6222021234567890123", rawText0, rawText1} {
		if strings.Contains(logText, secret) {
			t.Fatalf("log leaked %q: %s", secret, logText)
		}
	}
	if !strings.Contains(logText, "msg=ai_recognize") || !strings.Contains(logText, "images=2") ||
		!strings.Contains(logText, "drafts=1") {
		t.Fatalf("ai log line missing counts: %s", logText)
	}

	// 临时文件处理完必须删除。
	ocr.mu.Lock()
	paths := append([]string(nil), ocr.paths...)
	ocr.mu.Unlock()
	if len(paths) != 2 {
		t.Fatalf("ocr calls=%d, want 2", len(paths))
	}
	for _, p := range paths {
		if _, err := os.Stat(p); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("temp image not removed: %s err=%v", p, err)
		}
	}
}

func TestAIRecognizeNotConfiguredAndAuth(t *testing.T) {
	st := newTestStore(t)
	buf := &safeBuffer{}
	// nil AI → 503 ai_not_configured；其它接口不受影响。
	srv := httptest.NewServer(newAPIHandlerWithAI(st, log.New(buf, "", 0), nil))
	t.Cleanup(srv.Close)
	client := srv.Client()
	mustAddUser(t, st, "mia", "Demo", "home", "pw")
	sess := loginViaHTTP(t, client, srv.URL, "mia", "pw", "phone-test", "手机")

	status, body := postAIRecognize(t, client, srv.URL, sess.Token, mustJSON(t, sampleAIContext()), []testUploadFile{{data: []byte("x")}})
	if status != http.StatusServiceUnavailable || !strings.Contains(string(body), `"ai_not_configured"`) {
		t.Fatalf("not configured: status=%d body=%s", status, body)
	}
	if status, _, _ := doRequest(t, client, http.MethodGet, srv.URL+"/healthz", "", nil); status != http.StatusOK {
		t.Fatalf("healthz should still work, got %d", status)
	}
	if status, _, _ := doRequest(t, client, http.MethodGet, srv.URL+"/v1/sync/pull?since=0", sess.Token, nil); status != http.StatusOK {
		t.Fatalf("sync pull should still work, got %d", status)
	}
	if status, _, _ := doRequest(t, client, http.MethodPost, srv.URL+"/v1/ai/recognize", "", []byte("{}")); status != http.StatusUnauthorized {
		t.Fatalf("missing token should be 401, got %d", status)
	}

	// 配置对象存在但没有 key 也是 503。
	ai := newAIService(AIConfig{}, &fakeOCR{}, &fakeChat{})
	srv2 := httptest.NewServer(newAPIHandlerWithAI(st, log.New(&safeBuffer{}, "", 0), ai))
	t.Cleanup(srv2.Close)
	status, body = postAIRecognize(t, srv2.Client(), srv2.URL, sess.Token, mustJSON(t, sampleAIContext()), []testUploadFile{{data: []byte("x")}})
	if status != http.StatusServiceUnavailable || !strings.Contains(string(body), `"ai_not_configured"`) {
		t.Fatalf("empty key should be 503: status=%d body=%s", status, body)
	}
}

func TestAIRecognizeRequestValidation(t *testing.T) {
	ocr := &fakeOCR{}
	chat := &fakeChat{content: `{"images":[],"drafts":[]}`}
	ai := newAIService(AIConfig{APIKey: "sk-test", Model: "deepseek-chat"}, ocr, chat)
	st, srv, logs := newAIServer(t, ai)
	client := srv.Client()
	mustAddUser(t, st, "mia", "Demo", "home", "pw")
	sess := loginViaHTTP(t, client, srv.URL, "mia", "pw", "phone-test", "手机")
	ctxJSON := mustJSON(t, sampleAIContext())

	// 鉴权失败优先于参数校验。
	if status, _, _ := doRequest(t, client, http.MethodPost, srv.URL+"/v1/ai/recognize", "", []byte("not multipart")); status != http.StatusUnauthorized {
		t.Fatalf("missing token: status=%d", status)
	}
	// 缺 context / context 非 JSON / 缺图片。
	status, body := postAIRecognize(t, client, srv.URL, sess.Token, "", []testUploadFile{{data: []byte("a")}})
	if status != http.StatusBadRequest {
		t.Fatalf("missing context: status=%d body=%s", status, body)
	}
	status, body = postAIRecognize(t, client, srv.URL, sess.Token, "{bad", []testUploadFile{{data: []byte("a")}})
	if status != http.StatusBadRequest {
		t.Fatalf("bad context: status=%d body=%s", status, body)
	}
	status, body = postAIRecognize(t, client, srv.URL, sess.Token, ctxJSON, nil)
	if status != http.StatusBadRequest {
		t.Fatalf("no images: status=%d body=%s", status, body)
	}
	// 超过 30 张。
	files := make([]testUploadFile, 31)
	for i := range files {
		files[i] = testUploadFile{data: []byte(fmt.Sprintf("img-%d", i))}
	}
	status, body = postAIRecognize(t, client, srv.URL, sess.Token, ctxJSON, files)
	if status != http.StatusBadRequest {
		t.Fatalf("31 images: status=%d body=%s", status, body)
	}
	// 单张超过 8MB → 413。
	big := make([]byte, maxAIImageBytes+1)
	status, body = postAIRecognize(t, client, srv.URL, sess.Token, ctxJSON, []testUploadFile{{data: big}})
	if status != http.StatusRequestEntityTooLarge {
		t.Fatalf("oversize image: status=%d body=%s", status, body)
	}
	// 非 multipart 请求体 → 400。
	status, _, body = doRequest(t, client, http.MethodPost, srv.URL+"/v1/ai/recognize", sess.Token, []byte("plain text"))
	if status != http.StatusBadRequest {
		t.Fatalf("non-multipart: status=%d body=%s", status, body)
	}
	if chat.calls != 0 {
		t.Fatalf("LLM must not be called for invalid requests, calls=%d", chat.calls)
	}
	_ = logs
}

func TestAIRecognizeLLMFailureReturnsOCRText(t *testing.T) {
	ocr := &fakeOCR{results: map[string]OCRResult{"raw-image": {Text: "某商户 实付 10.00 元"}}}
	chat := &fakeChat{err: errors.New("upstream down")}
	ai := newAIService(AIConfig{APIKey: "sk-test", Model: "deepseek-chat"}, ocr, chat)
	st, srv, logs := newAIServer(t, ai)
	client := srv.Client()
	mustAddUser(t, st, "mia", "Demo", "home", "pw")
	sess := loginViaHTTP(t, client, srv.URL, "mia", "pw", "phone-test", "手机")

	status, body := postAIRecognize(t, client, srv.URL, sess.Token, mustJSON(t, sampleAIContext()), []testUploadFile{{data: []byte("raw-image")}})
	if status != http.StatusBadGateway {
		t.Fatalf("status=%d body=%s", status, body)
	}
	var errResp AIErrorResponse
	if err := json.Unmarshal(body, &errResp); err != nil {
		t.Fatalf("decode 502: %v body=%s", err, body)
	}
	if errResp.Error != "llm_failed" || len(errResp.Images) != 1 || errResp.Images[0].OCRText != "某商户 实付 10.00 元" ||
		errResp.Images[0].OCRChars != characterCount("某商户 实付 10.00 元") || errResp.ElapsedMS < 0 {
		t.Fatalf("unexpected 502 body: %+v", errResp)
	}
	if strings.Contains(logs.String(), "某商户") || strings.Contains(logs.String(), "sk-test") {
		t.Fatalf("logs leaked data: %s", logs.String())
	}

	// 模型返回无效 JSON 也是 502，并带 OCR 文本。
	chat.err = nil
	chat.content = "not a json response"
	status, body = postAIRecognize(t, client, srv.URL, sess.Token, mustJSON(t, sampleAIContext()), []testUploadFile{{data: []byte("raw-image")}})
	if status != http.StatusBadGateway {
		t.Fatalf("invalid model output: status=%d body=%s", status, body)
	}
	var errResp2 AIErrorResponse
	if err := json.Unmarshal(body, &errResp2); err != nil || len(errResp2.Images) != 1 || errResp2.Images[0].OCRText != "某商户 实付 10.00 元" {
		t.Fatalf("invalid output 502 body=%s err=%v", body, err)
	}
}

func TestAIRecognizeOCRParallelismAndTimeout(t *testing.T) {
	ocr := &fakeOCR{delay: 50 * time.Millisecond}
	chat := &fakeChat{content: `{"images":[],"drafts":[]}`}
	ai := newAIService(AIConfig{APIKey: "sk-test", Model: "deepseek-chat"}, ocr, chat)
	st, srv, _ := newAIServer(t, ai)
	client := srv.Client()
	mustAddUser(t, st, "mia", "Demo", "home", "pw")
	sess := loginViaHTTP(t, client, srv.URL, "mia", "pw", "phone-test", "手机")
	files := make([]testUploadFile, 6)
	for i := range files {
		files[i] = testUploadFile{data: []byte(fmt.Sprintf("parallel-%d", i))}
	}
	status, body := postAIRecognize(t, client, srv.URL, sess.Token, mustJSON(t, sampleAIContext()), files)
	if status != http.StatusOK {
		t.Fatalf("parallel OCR: status=%d body=%s", status, body)
	}
	ocr.mu.Lock()
	calls, maxActive := ocr.calls, ocr.maxActive
	ocr.mu.Unlock()
	if calls != 6 || maxActive > aiOCRParallelism || maxActive < 2 {
		t.Fatalf("OCR calls=%d maxActive=%d (want >1 and <=%d)", calls, maxActive, aiOCRParallelism)
	}

	// 整体超时：假模型一直等 context，超时后返回 502 并带回 OCR 文本。
	ocr2 := &fakeOCR{results: map[string]OCRResult{"slow-image": {Text: "慢图文本"}}}
	chat2 := &fakeChat{fn: func(ctx context.Context, system, user string) (string, error) {
		<-ctx.Done()
		return "", ctx.Err()
	}}
	ai2 := newAIService(AIConfig{APIKey: "sk-test", Model: "deepseek-chat"}, ocr2, chat2)
	ai2.timeout = 120 * time.Millisecond
	st2, srv2, _ := newAIServer(t, ai2)
	client2 := srv2.Client()
	mustAddUser(t, st2, "mia", "Demo", "home", "pw")
	sess2 := loginViaHTTP(t, client2, srv2.URL, "mia", "pw", "phone-test", "手机")
	status, body = postAIRecognize(t, client2, srv2.URL, sess2.Token, mustJSON(t, sampleAIContext()), []testUploadFile{{data: []byte("slow-image")}})
	if status != http.StatusBadGateway {
		t.Fatalf("timeout: status=%d body=%s", status, body)
	}
	var errResp AIErrorResponse
	if err := json.Unmarshal(body, &errResp); err != nil || len(errResp.Images) != 1 || errResp.Images[0].OCRText != "慢图文本" {
		t.Fatalf("timeout body=%s err=%v", body, err)
	}
}

func TestDeepSeekChatClient(t *testing.T) {
	var gotPath, gotAuth string
	var gotReq deepseekChatRequest
	mock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotPath = r.URL.Path
		gotAuth = r.Header.Get("Authorization")
		if r.Method != http.MethodPost || r.Header.Get("Content-Type") != "application/json" {
			t.Errorf("unexpected method/header: %s %s", r.Method, r.Header.Get("Content-Type"))
		}
		if err := json.NewDecoder(r.Body).Decode(&gotReq); err != nil {
			t.Errorf("decode request: %v", err)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"choices":[{"message":{"role":"assistant","content":"{\"ok\":true}"}}]}`)
	}))
	t.Cleanup(mock.Close)

	client := &deepseekChat{baseURL: mock.URL + "/", apiKey: "sk-secret", model: "deepseek-chat", client: mock.Client()}
	content, err := client.Complete(context.Background(), "sys prompt", "user prompt")
	if err != nil {
		t.Fatalf("Complete: %v", err)
	}
	if content != `{"ok":true}` {
		t.Fatalf("content=%q", content)
	}
	if gotPath != "/chat/completions" || gotAuth != "Bearer sk-secret" {
		t.Fatalf("path=%q auth=%q", gotPath, gotAuth)
	}
	if gotReq.Model != "deepseek-chat" || gotReq.ResponseFormat.Type != "json_object" || gotReq.Stream ||
		len(gotReq.Messages) != 2 || gotReq.Messages[0].Role != "system" ||
		gotReq.Messages[0].Content != "sys prompt" || gotReq.Messages[1].Role != "user" ||
		gotReq.Messages[1].Content != "user prompt" {
		t.Fatalf("unexpected chat request: %+v", gotReq)
	}

	// 非 2xx 返回错误。
	errMock := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "boom", http.StatusInternalServerError)
	}))
	t.Cleanup(errMock.Close)
	bad := &deepseekChat{baseURL: errMock.URL, apiKey: "k", model: "m", client: errMock.Client()}
	if _, err := bad.Complete(context.Background(), "s", "u"); err == nil {
		t.Fatalf("expected error on non-2xx response")
	}
}

func TestLoadAIConfig(t *testing.T) {
	cfg, err := loadAIConfig("/definitely/not/exist/ai.env")
	if err != nil || cfg.Enabled() || cfg.BaseURL != defaultDeepSeekBaseURL || cfg.Model != defaultDeepSeekModel {
		t.Fatalf("missing file config: %+v err=%v", cfg, err)
	}
	dir := t.TempDir()
	path := dir + "/ai.env"
	content := "# comment\nDEEPSEEK_API_KEY=\"sk-abc\"\nDEEPSEEK_BASE_URL='https://api.deepseek.com/v1/'\nDEEPSEEK_MODEL=deepseek-v4.1-flash\n"
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg, err = loadAIConfig(path)
	if err != nil {
		t.Fatalf("loadAIConfig: %v", err)
	}
	if !cfg.Enabled() || cfg.APIKey != "sk-abc" || cfg.BaseURL != "https://api.deepseek.com/v1" || cfg.Model != "deepseek-v4.1-flash" {
		t.Fatalf("parsed config: %+v", cfg)
	}

	empty := dir + "/empty.env"
	if err := os.WriteFile(empty, []byte("# no key here\nDEEPSEEK_MODEL=x\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg, err = loadAIConfig(empty)
	if err != nil || cfg.Enabled() || cfg.Model != "x" || cfg.BaseURL != defaultDeepSeekBaseURL {
		t.Fatalf("empty key config: %+v err=%v", cfg, err)
	}
}

func TestAIPromptModesAndDetailedNote(t *testing.T) {
	for _, want := range []string{"note（备注）要尽量详细", "大标题", "小标题", "用完整的版本替换被截断的版本", "不要把截断版和完整版都写上"} {
		if !strings.Contains(aiSystemPrompt, want) {
			t.Fatalf("system prompt missing %q", want)
		}
	}
	ctx := sampleAIContext()
	batch := buildAIUserPrompt(ctx, []string{"a", "b"})
	if !strings.Contains(batch, "【本次是批量导入】") || strings.Contains(batch, "【本次是单笔记账】") {
		t.Fatalf("default mode should be batch:\n%s", batch)
	}
	ctx.Mode = "auto"
	auto := buildAIUserPrompt(ctx, []string{"a", "b"})
	if !strings.Contains(auto, "【本次自动判断笔数】") || !strings.Contains(auto, "拿不准就合并成 1 条") || strings.Contains(auto, "【本次是批量导入】") {
		t.Fatalf("auto prompt:\n%s", auto)
	}
	ctx.Mode = "single"
	single := buildAIUserPrompt(ctx, []string{"a", "b"})
	for _, want := range []string{"【本次是单笔记账】", "这 2 张图片全部属于同一笔交易", "drafts 只能输出 1 条"} {
		if !strings.Contains(single, want) {
			t.Fatalf("single prompt missing %q:\n%s", want, single)
		}
	}
}

func TestValidateAIOutputSingleModeCollapses(t *testing.T) {
	ctx := sampleAIContext()
	ctx.Mode = "single"
	rawOCR := []string{"a", "b", "c", "d"}
	modelOutput := `{
	  "images":[{"index":0,"kind":"order"},{"index":1,"kind":"payment"},{"index":2,"kind":"order"},{"index":3,"kind":"product_photo"}],
	  "drafts":[
	    {"type":"refund","amount_cents":100,"note":"退差价","image_indexes":[3]},
	    {"type":"expense","amount_cents":5990,"merchant":"淘宝","title":"冬季加厚卫衣","note":"冬季加厚连帽卫衣 女款宽松\n颜色：燕麦色 尺码：M ×1","tags":["下午茶"],"image_indexes":[1,0]},
	    {"type":"expense","amount_cents":5990,"merchant":"淘宝","note":"颜色：燕麦色 尺码：M ×1\n运费险 已赠送","tags":["下午茶"],"image_indexes":[2]}
	  ],
	  "unassigned_image_indexes":[]
	}`
	_, drafts, unassigned, err := validateAIOutput(modelOutput, ctx, rawOCR)
	if err != nil {
		t.Fatalf("validateAIOutput: %v", err)
	}
	if len(drafts) != 1 {
		t.Fatalf("single mode drafts len=%d, want 1: %+v", len(drafts), drafts)
	}
	d := drafts[0]
	if d.Type != "expense" || d.AmountCents != 5990 || d.Title != "冬季加厚卫衣" || d.RefundOf != nil {
		t.Fatalf("primary draft wrong: %+v", d)
	}
	if fmt.Sprint(d.ImageIndexes) != "[1 0 3 2]" {
		t.Fatalf("images = %v, want [1 0 3 2]", d.ImageIndexes)
	}
	wantNote := "冬季加厚连帽卫衣 女款宽松\n颜色：燕麦色 尺码：M ×1\n退差价\n运费险 已赠送"
	if d.Note != wantNote {
		t.Fatalf("note = %q, want %q", d.Note, wantNote)
	}
	if len(d.Tags) != 1 || len(unassigned) != 0 {
		t.Fatalf("tags=%v unassigned=%v", d.Tags, unassigned)
	}

	// 只有一条且有未归类图片：全部并入这一条。
	out2 := `{"images":[],"drafts":[{"type":"expense","amount_cents":100,"image_indexes":[2]}],"unassigned_image_indexes":[0]}`
	_, drafts2, unassigned2, err := validateAIOutput(out2, ctx, []string{"a", "b", "c"})
	if err != nil {
		t.Fatal(err)
	}
	if fmt.Sprint(drafts2[0].ImageIndexes) != "[2 0 1]" || len(unassigned2) != 0 {
		t.Fatalf("got %v / %v", drafts2[0].ImageIndexes, unassigned2)
	}
}

func TestValidateAIOutputDiscount(t *testing.T) {
	ctx := sampleAIContext()
	rawOCR := []string{"a", "b", "c", "d", "e"}
	modelOutput := `{
	  "images":[],
	  "drafts":[
	    {"type":"expense","amount_cents":25341,"original_amount_cents":59900,"discount_cents":34559,"image_indexes":[0]},
	    {"type":"expense","amount_cents":25341,"original_amount_cents":59900,"discount_cents":0,"image_indexes":[1]},
	    {"type":"expense","amount_cents":10000,"discount_cents":2000,"image_indexes":[2]},
	    {"type":"expense","amount_cents":5000,"original_amount_cents":1000,"discount_cents":9999,"image_indexes":[3]},
	    {"type":"income","amount_cents":50000,"original_amount_cents":60000,"discount_cents":10000,"image_indexes":[4]}
	  ],
	  "unassigned_image_indexes":[]
	}`
	_, drafts, _, err := validateAIOutput(modelOutput, ctx, rawOCR)
	if err != nil {
		t.Fatal(err)
	}
	if len(drafts) != 5 {
		t.Fatalf("drafts=%d want 5", len(drafts))
	}
	want := []struct{ orig, disc int64 }{
		{59900, 34559}, // 原价 + 优惠正常保留
		{59900, 34559}, // 只给原价：自动算优惠
		{12000, 2000},  // 只给优惠：自动算原价
		{0, 0},         // 原价 <= 实付且字段矛盾：视为无优惠
		{0, 0},         // 收入不记优惠
	}
	for i, w := range want {
		d := drafts[i]
		if d.OriginalAmountCents != w.orig || d.DiscountCents != w.disc {
			t.Fatalf("draft[%d] orig=%d disc=%d, want %d/%d", i, d.OriginalAmountCents, d.DiscountCents, w.orig, w.disc)
		}
		if d.OriginalAmountCents > 0 && d.OriginalAmountCents != d.AmountCents+d.DiscountCents {
			t.Fatalf("draft[%d] invariant broken: %+v", i, d)
		}
	}
	// 提示词里要有优惠识别规则和字段示例。
	prompt := aiSystemPrompt + buildAIUserPrompt(ctx, rawOCR)
	for _, wantText := range []string{"original_amount_cents", "discount_cents", "优惠前原价", "优惠金额"} {
		if !strings.Contains(prompt, wantText) {
			t.Fatalf("prompt missing %q", wantText)
		}
	}
}

// 客户端认识 refunded_cents 时，提示词才换成「退款直接填进原来那笔」；老客户端保持原样。
func TestInlineRefundPrompt(t *testing.T) {
	ctx := sampleAIContext()
	if old := buildAIUserPrompt(ctx, []string{"x"}); strings.Contains(old, "refunded_cents") {
		t.Fatal("老客户端的提示词不应出现 refunded_cents")
	}
	ctx.InlineRefund = true
	if got := buildAIUserPrompt(ctx, []string{"x"}); !strings.Contains(got, `"refunded_cents": 0,`) || !strings.Contains(got, "退款怎么填") {
		t.Fatal("提示词缺少退款说明或示例字段")
	}
}

func TestValidateAIOutputRefunded(t *testing.T) {
	out := `{"images":[],"drafts":[
	  {"type":"expense","amount_cents":8800,"refunded_cents":3000,"refunded_at":"2026-12-19T09:00:00+08:00","image_indexes":[0]},
	  {"type":"expense","amount_cents":1000,"refunded_cents":"9999","image_indexes":[1]},
	  {"type":"expense","amount_cents":1000,"refunded_cents":-5,"refunded_at":"2026-12-19T09:00:00+08:00","image_indexes":[2]},
	  {"type":"income","amount_cents":1000,"refunded_cents":500,"image_indexes":[3]}
	]}`
	_, drafts, _, err := validateAIOutput(out, sampleAIContext(), []string{"a", "b", "c", "d"})
	if err != nil {
		t.Fatal(err)
	}
	for i, want := range []int64{3000, 1000, 0, 0} {
		if drafts[i].RefundedCents != want {
			t.Errorf("drafts[%d].RefundedCents=%d, want %d", i, drafts[i].RefundedCents, want)
		}
		if (drafts[i].RefundedAt != nil) != (i == 0) {
			t.Errorf("drafts[%d].RefundedAt=%v", i, drafts[i].RefundedAt)
		}
	}
}

func TestCollapseKeepsRefund(t *testing.T) {
	at := "2026-12-19T09:00:00+08:00"
	got, _ := collapseToSingleDraft([]AIDraft{
		{Type: "expense", AmountCents: 8800, ImageIndexes: []int{0}},
		{Type: "refund", AmountCents: 3000, OccurredAt: &at, ImageIndexes: []int{1}},
	}, nil)
	if len(got) != 1 || got[0].AmountCents != 8800 || got[0].RefundedCents != 3000 || got[0].RefundedAt == nil || *got[0].RefundedAt != at {
		t.Fatalf("退款应并进唯一的一笔: %+v", got)
	}
}
