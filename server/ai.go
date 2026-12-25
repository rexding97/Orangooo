package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

const (
	maxAIImages             = 30
	maxAIImageBytes         = 8 * 1024 * 1024
	maxAIRequestBytes       = maxAIImages*maxAIImageBytes + 8*1024*1024
	aiRequestTimeout        = 90 * time.Second
	aiMaxConcurrentRequests = 2
	// 对外开放的服务同时处理几个，登录用户和试用各算各的。
	aiHostedConcurrentRequests = 8
	aiTrialConcurrentRequests  = 4
	aiOCRParallelism           = 4
	defaultDeepSeekBaseURL     = "https://api.deepseek.com"
	defaultDeepSeekModel       = "deepseek-chat"
)

type AIConfig struct {
	APIKey  string
	BaseURL string
	Model   string
	// Thinking 控制是否让模型先“思考”：空 = 不传参数（服务商默认），
	// "disabled"/"enabled" = 显式传 thinking.type。思考会明显增加耗时。
	Thinking string
}

// normalizeThinking 只接受 enabled/disabled，其余视为不设置。
func normalizeThinking(v string) string {
	switch strings.ToLower(strings.TrimSpace(v)) {
	case "disabled", "off", "false", "0":
		return "disabled"
	case "enabled", "on", "true", "1":
		return "enabled"
	}
	return ""
}

func (c AIConfig) Enabled() bool {
	return strings.TrimSpace(c.APIKey) != ""
}

func (c AIConfig) effectiveBaseURL() string {
	base := strings.TrimRight(strings.TrimSpace(c.BaseURL), "/")
	if base == "" {
		return defaultDeepSeekBaseURL
	}
	return base
}

func (c AIConfig) effectiveModel() string {
	m := strings.TrimSpace(c.Model)
	if m == "" {
		return defaultDeepSeekModel
	}
	return m
}

func expandHomePath(path string) string {
	trimmed := strings.TrimSpace(path)
	if trimmed == "~" || strings.HasPrefix(trimmed, "~/") {
		if home, err := os.UserHomeDir(); err == nil {
			if trimmed == "~" {
				return home
			}
			return filepath.Join(home, strings.TrimPrefix(trimmed, "~/"))
		}
	}
	return path
}

func defaultAIEnvPath() string {
	if v := strings.TrimSpace(os.Getenv("LEDGERD_AI_ENV")); v != "" {
		return v
	}
	return "ai.env"
}

// loadAIConfig 读取 KEY=VALUE 形式的 ai.env。文件不存在不算错误，只是 AI 未配置。
func loadAIConfig(path string) (AIConfig, error) {
	cfg := AIConfig{
		BaseURL: defaultDeepSeekBaseURL,
		Model:   defaultDeepSeekModel,
	}
	path = expandHomePath(path)
	if strings.TrimSpace(path) == "" {
		return cfg, nil
	}
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return cfg, nil
	}
	if err != nil {
		return cfg, err
	}
	text := strings.TrimPrefix(string(data), "\uFEFF")
	for _, line := range strings.Split(text, "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		idx := strings.IndexByte(line, '=')
		if idx <= 0 {
			continue
		}
		key := strings.TrimSpace(line[:idx])
		value := strings.TrimSpace(line[idx+1:])
		if len(value) >= 2 {
			if (value[0] == '"' && value[len(value)-1] == '"') || (value[0] == '\'' && value[len(value)-1] == '\'') {
				value = value[1 : len(value)-1]
			}
		}
		switch key {
		case "DEEPSEEK_API_KEY":
			cfg.APIKey = value
		case "DEEPSEEK_BASE_URL":
			if value != "" {
				cfg.BaseURL = value
			}
		case "DEEPSEEK_MODEL":
			if value != "" {
				cfg.Model = value
			}
		case "DEEPSEEK_THINKING":
			cfg.Thinking = normalizeThinking(value)
		}
	}
	cfg.BaseURL = cfg.effectiveBaseURL()
	cfg.Model = cfg.effectiveModel()
	return cfg, nil
}

// resolveOCRBin 找到与 ledgerd 同目录安装的 ledger-ocr；可用 LEDGER_OCR_BIN 覆盖。
func resolveOCRBin() string {
	if v := strings.TrimSpace(os.Getenv("LEDGER_OCR_BIN")); v != "" {
		return v
	}
	if exe, err := os.Executable(); err == nil {
		candidate := filepath.Join(filepath.Dir(exe), "ledger-ocr")
		if _, err := os.Stat(candidate); err == nil {
			return candidate
		}
	}
	// Optional legacy server-side OCR binary: put ledger-ocr next to ledgerd or in PATH.
	return "ledger-ocr"
}

type OCRLine struct {
	Text       string             `json:"text"`
	Confidence float64            `json:"confidence,omitempty"`
	Box        map[string]float64 `json:"box,omitempty"`
}

type OCRResult struct {
	Text  string    `json:"text"`
	Lines []OCRLine `json:"lines"`
}

// OCRRunner 抽象 OCR 实现，测试里用假实现。
type OCRRunner interface {
	Recognize(ctx context.Context, imagePath string) (OCRResult, error)
}

// ChatClient 抽象云端模型调用，测试里用假实现。
type ChatClient interface {
	Complete(ctx context.Context, systemPrompt, userPrompt string) (string, error)
}

type execOCR struct {
	bin string
}

func (o execOCR) Recognize(ctx context.Context, imagePath string) (OCRResult, error) {
	bin := strings.TrimSpace(o.bin)
	if bin == "" {
		return OCRResult{}, errors.New("ocr binary not configured")
	}
	cmd := exec.CommandContext(ctx, bin, imagePath)
	cmd.WaitDelay = 2 * time.Second
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		msg := strings.TrimSpace(stderr.String())
		if len(msg) > 200 {
			msg = msg[:200]
		}
		return OCRResult{}, fmt.Errorf("ocr failed: %w (%s)", err, msg)
	}
	var results []OCRResult
	if err := json.Unmarshal(out, &results); err != nil {
		return OCRResult{}, fmt.Errorf("ocr decode output: %w", err)
	}
	if len(results) == 0 {
		return OCRResult{}, errors.New("ocr returned no results")
	}
	return results[0], nil
}

type deepseekMessage struct {
	Role    string `json:"role"`
	Content string `json:"content"`
}

type deepseekResponseFormat struct {
	Type string `json:"type"`
}

type deepseekChatRequest struct {
	Model          string                 `json:"model"`
	Messages       []deepseekMessage      `json:"messages"`
	ResponseFormat deepseekResponseFormat `json:"response_format"`
	Temperature    float64                `json:"temperature"`
	Stream         bool                   `json:"stream"`
	Thinking       *deepseekThinking      `json:"thinking,omitempty"`
}

type deepseekThinking struct {
	Type string `json:"type"`
}

type deepseekChat struct {
	baseURL  string
	apiKey   string
	model    string
	thinking string
	client   *http.Client
}

func newDeepSeekChat(cfg AIConfig) *deepseekChat {
	return &deepseekChat{
		baseURL:  cfg.effectiveBaseURL(),
		apiKey:   strings.TrimSpace(cfg.APIKey),
		model:    cfg.effectiveModel(),
		thinking: normalizeThinking(cfg.Thinking),
		client:   &http.Client{Timeout: aiRequestTimeout},
	}
}

func (c *deepseekChat) Complete(ctx context.Context, systemPrompt, userPrompt string) (string, error) {
	payload := deepseekChatRequest{
		Model: c.model,
		Messages: []deepseekMessage{
			{Role: "system", Content: systemPrompt},
			{Role: "user", Content: userPrompt},
		},
		ResponseFormat: deepseekResponseFormat{Type: "json_object"},
		Temperature:    0.2,
		Stream:         false,
	}
	if c.thinking != "" {
		payload.Thinking = &deepseekThinking{Type: c.thinking}
	}
	body, err := json.Marshal(payload)
	if err != nil {
		return "", err
	}
	url := strings.TrimRight(c.baseURL, "/") + "/chat/completions"
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(body))
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")
	req.Header.Set("Authorization", "Bearer "+c.apiKey)

	// 问到一半人走了或等超时了，模型那边照样收费，但用量报不回来：按发出去的内容粗算。
	// 不算的话，每次都赶在回答之前断开就能一直白用。
	interrupted := func() {
		if ctx.Err() != nil {
			addTokens(ctx, int64(len(body))/3)
		}
	}
	resp, err := c.client.Do(req)
	if err != nil {
		interrupted()
		return "", err
	}
	defer resp.Body.Close()
	respBody, err := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if err != nil {
		interrupted()
		return "", err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return "", fmt.Errorf("deepseek status %d", resp.StatusCode)
	}
	var parsed struct {
		Choices []struct {
			Message struct {
				Content string `json:"content"`
			} `json:"message"`
		} `json:"choices"`
		Usage struct {
			TotalTokens int64 `json:"total_tokens"`
		} `json:"usage"`
		Error *struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	if err := json.Unmarshal(respBody, &parsed); err != nil {
		return "", fmt.Errorf("decode deepseek response: %w", err)
	}
	// 模型没报用量时按字节粗算，免得额度形同虚设。
	used := parsed.Usage.TotalTokens
	if used <= 0 {
		used = int64(len(body)+len(respBody)) / 3
	}
	addTokens(ctx, used)
	if parsed.Error != nil && parsed.Error.Message != "" {
		return "", errors.New("deepseek returned an error")
	}
	if len(parsed.Choices) == 0 {
		return "", errors.New("deepseek returned no choices")
	}
	content := parsed.Choices[0].Message.Content
	if strings.TrimSpace(content) == "" {
		return "", errors.New("deepseek returned empty content")
	}
	return content, nil
}

type AIService struct {
	cfg      AIConfig
	ocr      OCRRunner
	chat     ChatClient
	requests chan struct{}
	ocrSlots chan struct{}
	timeout  time.Duration
}

func newAIService(cfg AIConfig, ocr OCRRunner, chat ChatClient) *AIService {
	return &AIService{
		cfg:      cfg,
		ocr:      ocr,
		chat:     chat,
		requests: make(chan struct{}, aiMaxConcurrentRequests),
		ocrSlots: make(chan struct{}, aiOCRParallelism),
		timeout:  aiRequestTimeout,
	}
}

// ocrAll 逐张 OCR，并行度最多 4；失败的那张留空。
func (s *AIService) ocrAll(ctx context.Context, paths []string) []string {
	texts := make([]string, len(paths))
	var wg sync.WaitGroup
	for i := range paths {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			select {
			case s.ocrSlots <- struct{}{}:
				defer func() { <-s.ocrSlots }()
			case <-ctx.Done():
				return
			}
			if res, err := s.ocr.Recognize(ctx, paths[i]); err == nil {
				texts[i] = res.Text
			}
		}(i)
	}
	wg.Wait()
	return texts
}

func (s *AIService) ready() bool {
	return s != nil && s.cfg.Enabled() && s.ocr != nil && s.chat != nil
}

func (s *AIService) modelName() string {
	if s == nil {
		return ""
	}
	return s.cfg.effectiveModel()
}

type aiUpload struct {
	context AIContext
	paths   []string
}

func (u *aiUpload) cleanup() {
	if u == nil {
		return
	}
	for _, p := range u.paths {
		if p != "" {
			_ = os.Remove(p)
		}
	}
}

// parseAIUpload 解析 multipart 请求并把图片写到系统临时目录（处理完由调用方删除）。
// 失败时返回 nil 和对应的 HTTP 状态码及错误码。
func parseAIUpload(w http.ResponseWriter, r *http.Request, needContext bool) (*aiUpload, int, string) {
	r.Body = http.MaxBytesReader(w, r.Body, maxAIRequestBytes)
	if err := r.ParseMultipartForm(16 << 20); err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) || strings.Contains(err.Error(), "request body too large") {
			return nil, http.StatusRequestEntityTooLarge, "too_large"
		}
		return nil, http.StatusBadRequest, "bad_request"
	}
	if r.MultipartForm != nil {
		defer r.MultipartForm.RemoveAll()
	}

	var aiCtx AIContext
	if needContext {
		rawContext := strings.TrimSpace(r.FormValue("context"))
		if err := json.Unmarshal([]byte(rawContext), &aiCtx); err != nil {
			return nil, http.StatusBadRequest, "bad_request"
		}
	}

	files := r.MultipartForm.File["images"]
	if len(files) == 0 || len(files) > maxAIImages {
		return nil, http.StatusBadRequest, "bad_request"
	}

	upload := &aiUpload{context: aiCtx, paths: make([]string, 0, len(files))}
	ok := false
	defer func() {
		if !ok {
			upload.cleanup()
		}
	}()

	for _, fh := range files {
		if fh == nil {
			return nil, http.StatusBadRequest, "bad_request"
		}
		if fh.Size > maxAIImageBytes {
			return nil, http.StatusRequestEntityTooLarge, "too_large"
		}
		file, err := fh.Open()
		if err != nil {
			return nil, http.StatusBadRequest, "bad_request"
		}
		data, readErr := io.ReadAll(io.LimitReader(file, maxAIImageBytes+1))
		_ = file.Close()
		if readErr != nil {
			return nil, http.StatusBadRequest, "bad_request"
		}
		if int64(len(data)) > maxAIImageBytes {
			return nil, http.StatusRequestEntityTooLarge, "too_large"
		}
		tmp, err := os.CreateTemp("", "ledgerd-ai-*.img")
		if err != nil {
			return nil, http.StatusInternalServerError, "internal_error"
		}
		path := tmp.Name()
		upload.paths = append(upload.paths, path)
		if _, err := tmp.Write(data); err != nil {
			_ = tmp.Close()
			return nil, http.StatusInternalServerError, "internal_error"
		}
		if err := tmp.Close(); err != nil {
			return nil, http.StatusInternalServerError, "internal_error"
		}
	}
	ok = true
	return upload, 0, ""
}

func writeAIErrorWithOCR(w http.ResponseWriter, rawOCR []string, start time.Time) {
	writeJSON(w, http.StatusBadGateway, AIErrorResponse{
		Error:     "llm_failed",
		Images:    buildAIErrorImages(rawOCR),
		ElapsedMS: time.Since(start).Milliseconds(),
	})
}

func (a *api) handleAIRecognize(w http.ResponseWriter, r *http.Request) {
	start := time.Now()
	auth := authFromRequest(r)
	imageCount, draftCount := 0, 0
	defer func() {
		a.logger.Printf("time=%s msg=ai_recognize user=%s images=%d drafts=%d duration=%s",
			start.UTC().Format(time.RFC3339Nano), auth.User.Username, imageCount, draftCount,
			time.Since(start).Round(time.Millisecond))
	}()

	if a.ai == nil || !a.ai.ready() {
		writeError(w, http.StatusServiceUnavailable, "ai_not_configured")
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), a.ai.timeout)
	defer cancel()

	// 同一时间最多 2 个识别请求；第 3 个排队等待，整体超时 90 秒。
	select {
	case a.ai.requests <- struct{}{}:
		defer func() { <-a.ai.requests }()
	case <-ctx.Done():
		writeError(w, http.StatusGatewayTimeout, "timeout")
		return
	}

	upload, status, code := parseAIUpload(w, r, true)
	if upload == nil {
		writeError(w, status, code)
		return
	}
	defer upload.cleanup()
	imageCount = len(upload.paths)

	rawTexts := a.ai.ocrAll(ctx, upload.paths)
	if r.Context().Err() != nil {
		return
	}
	if ctx.Err() != nil {
		writeAIErrorWithOCR(w, rawTexts, start)
		return
	}

	// 发给云端模型前先脱敏。
	masked := make([]string, len(rawTexts))
	for i := range rawTexts {
		masked[i] = desensitizeText(rawTexts[i])
	}
	userPrompt := buildAIUserPrompt(upload.context, masked)
	content, err := a.ai.chat.Complete(ctx, aiSystemPrompt, userPrompt)
	if err != nil {
		if r.Context().Err() != nil {
			return
		}
		writeAIErrorWithOCR(w, rawTexts, start)
		return
	}
	images, drafts, unassigned, err := validateAIOutput(content, upload.context, rawTexts)
	if err != nil {
		writeAIErrorWithOCR(w, rawTexts, start)
		return
	}
	imageCount = len(images)
	draftCount = len(drafts)
	writeJSON(w, http.StatusOK, AIRecognizeResponse{
		Images:                 images,
		Drafts:                 drafts,
		UnassignedImageIndexes: unassigned,
		Model:                  a.ai.modelName(),
		ElapsedMS:              time.Since(start).Milliseconds(),
	})
}

type AIRecognizeTextRequest struct {
	Context AIContext `json:"context"`
	Texts   []string  `json:"texts"`
}

// handleAIRecognizeText 接收手机本地 OCR 出来的文字（图片不出手机），
// 只把脱敏后的文本发给模型。第一步只支持本地 OCR 可用的客户端。
func (a *api) handleAIRecognizeText(w http.ResponseWriter, r *http.Request) {
	start := time.Now()
	auth := authFromRequest(r)
	imageCount, draftCount := 0, 0
	defer func() {
		a.logger.Printf("time=%s msg=ai_recognize_text user=%s images=%d drafts=%d duration=%s",
			start.UTC().Format(time.RFC3339Nano), auth.User.Username, imageCount, draftCount,
			time.Since(start).Round(time.Millisecond))
	}()
	if a.ai == nil || !a.ai.ready() {
		writeError(w, http.StatusServiceUnavailable, "ai_not_configured")
		return
	}
	var req AIRecognizeTextRequest
	if err := decodeJSONBody(w, r, &req, maxChatRequestBytes); err != nil {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	if len(req.Texts) == 0 || len(req.Texts) > maxAIImages {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	rawTexts := make([]string, len(req.Texts))
	masked := make([]string, len(req.Texts))
	for i, t := range req.Texts {
		t = truncateRunes(strings.TrimSpace(t), 20000)
		rawTexts[i] = t
		masked[i] = desensitizeText(t)
	}
	imageCount = len(rawTexts)

	ctx, cancel := context.WithTimeout(r.Context(), a.ai.timeout)
	defer cancel()
	select {
	case a.ai.requests <- struct{}{}:
		defer func() { <-a.ai.requests }()
	case <-ctx.Done():
		writeError(w, http.StatusGatewayTimeout, "timeout")
		return
	}

	// 单笔模式：客户端应传 mode=single；统一走同一套 prompt。
	userPrompt := buildAIUserPrompt(req.Context, masked)
	content, err := a.ai.chat.Complete(ctx, aiSystemPrompt, userPrompt)
	if err != nil {
		if r.Context().Err() != nil {
			return
		}
		writeAIErrorWithOCR(w, rawTexts, start)
		return
	}
	images, drafts, unassigned, err := validateAIOutput(content, req.Context, rawTexts)
	if err != nil {
		writeAIErrorWithOCR(w, rawTexts, start)
		return
	}
	imageCount = len(images)
	draftCount = len(drafts)
	writeJSON(w, http.StatusOK, AIRecognizeResponse{
		Images:                 images,
		Drafts:                 drafts,
		UnassignedImageIndexes: unassigned,
		Model:                  a.ai.modelName(),
		ElapsedMS:              time.Since(start).Milliseconds(),
	})
}
