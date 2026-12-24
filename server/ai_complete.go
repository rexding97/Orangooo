package main

// AI 转发：提示词和结果检查都在 App 里，服务器只负责保管密钥、限流和转发。
// 其他 /v1/ai/* 接口是给 m48 及更早的 App 用的，不再加新功能。

import (
	"context"
	"fmt"
	"net/http"
	"strings"
	"time"
)

const maxAICompleteBytes = 1 << 20

type AICompleteRequest struct {
	System string `json:"system"`
	User   string `json:"user"`
}

type AICompleteResponse struct {
	Content   string `json:"content"`
	Model     string `json:"model"`
	ElapsedMS int64  `json:"elapsed_ms"`
}

type AIOCRResponse struct {
	// Texts 和上传的图片一一对应，认不出文字的是空字符串。
	Texts     []string `json:"texts"`
	ElapsedMS int64    `json:"elapsed_ms"`
}

// acquireAI 排队等一个 AI 名额；拿不到时已经写好错误响应。
func (a *api) acquireAI(w http.ResponseWriter, r *http.Request) (context.Context, func(), bool) {
	if a.ai == nil || !a.ai.ready() {
		writeError(w, http.StatusServiceUnavailable, "ai_not_configured")
		return nil, nil, false
	}
	ctx, cancel := context.WithTimeout(r.Context(), a.ai.timeout)
	select {
	case a.ai.requests <- struct{}{}:
		return ctx, func() { <-a.ai.requests; cancel() }, true
	case <-ctx.Done():
		cancel()
		writeError(w, http.StatusGatewayTimeout, "timeout")
		return nil, nil, false
	}
}

// handleAIComplete：POST /v1/ai/complete。日志只记长度和耗时，不记内容。
func (a *api) handleAIComplete(w http.ResponseWriter, r *http.Request) {
	start := time.Now()
	var req AICompleteRequest
	status := "bad_request"
	defer func() {
		a.logger.Printf("time=%s msg=ai_complete user=%s in=%d result=%s duration=%s",
			start.UTC().Format(time.RFC3339Nano), authFromRequest(r).User.Username,
			len(req.System)+len(req.User), status, time.Since(start).Round(time.Millisecond))
	}()
	if err := decodeJSONBody(w, r, &req, maxAICompleteBytes); err != nil ||
		strings.TrimSpace(req.System) == "" || strings.TrimSpace(req.User) == "" {
		writeError(w, http.StatusBadRequest, "bad_request")
		return
	}
	ctx, release, ok := a.acquireAI(w, r)
	if !ok {
		status = "unavailable"
		return
	}
	defer release()
	content, err := a.ai.chat.Complete(ctx, req.System, req.User)
	if err != nil {
		status = "llm_failed"
		if r.Context().Err() == nil {
			writeError(w, http.StatusBadGateway, status)
		}
		return
	}
	status = fmt.Sprintf("ok out=%d", len(content))
	writeJSON(w, http.StatusOK, AICompleteResponse{
		Content:   content,
		Model:     a.ai.modelName(),
		ElapsedMS: time.Since(start).Milliseconds(),
	})
}

// handleAIOCR：POST /v1/ai/ocr（multipart images）。只认字，不经过模型；图片用完即删。
func (a *api) handleAIOCR(w http.ResponseWriter, r *http.Request) {
	start := time.Now()
	ctx, release, ok := a.acquireAI(w, r)
	if !ok {
		return
	}
	defer release()
	upload, status, code := parseAIUpload(w, r, false)
	if upload == nil {
		writeError(w, status, code)
		return
	}
	defer upload.cleanup()
	texts := a.ai.ocrAll(ctx, upload.paths)
	if r.Context().Err() != nil {
		return
	}
	writeJSON(w, http.StatusOK, AIOCRResponse{Texts: texts, ElapsedMS: time.Since(start).Milliseconds()})
}
