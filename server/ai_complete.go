package main

// AI 转发：提示词和结果检查都在 App 里，服务器只负责保管密钥、限流和转发。
// 其他 /v1/ai/* 接口是给 m48 及更早的 App 用的，不再加新功能。

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"
)

const (
	maxAICompleteBytes = 1 << 20
	// maxHostedAIBytes 是对外开放的服务一次最多收多少，试用也用这个数。
	maxHostedAIBytes = 192 << 10
)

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

// waitTurn 在公开的服务上等 who 自己的上一个 AI 请求做完；等不到时已经写好错误响应。
func (a *api) waitTurn(ctx context.Context, w http.ResponseWriter, who string) (func(), bool) {
	if a.plan == nil {
		return func() {}, true
	}
	leave, ok := a.aiGate.enter(ctx, who)
	if !ok {
		writeError(w, http.StatusGatewayTimeout, "timeout")
	}
	return leave, ok
}

// takeSlot 和所有人一起排队等一个名额；等不到时已经写好错误响应。
func takeSlot(ctx context.Context, w http.ResponseWriter, slots chan struct{}) (func(), bool) {
	select {
	case slots <- struct{}{}:
		return func() { <-slots }, true
	case <-ctx.Done():
		writeError(w, http.StatusGatewayTimeout, "timeout")
		return nil, false
	}
}

// acquireAI 先等自己的上一个请求，再等名额。排队和模型回答合计不超过 90 秒。
func (a *api) acquireAI(w http.ResponseWriter, r *http.Request, who string, slots chan struct{}) (context.Context, func(), bool) {
	ctx, cancel := context.WithTimeout(r.Context(), a.ai.timeout)
	leave, ok := a.waitTurn(ctx, w, who)
	if !ok {
		cancel()
		return nil, nil, false
	}
	free, ok := takeSlot(ctx, w, slots)
	if !ok {
		leave()
		cancel()
		return nil, nil, false
	}
	return ctx, func() { free(); leave(); cancel() }, true
}

func (a *api) aiReady(w http.ResponseWriter) bool {
	if a.ai == nil || !a.ai.ready() {
		writeError(w, http.StatusServiceUnavailable, "ai_not_configured")
		return false
	}
	return true
}

func aiUserKey(userID int64) string { return fmt.Sprintf("user:%d", userID) }

// handleAIComplete：POST /v1/ai/complete。日志只记账号名、长度和耗时，不记内容。
//
// 自己家里的服务器什么都转发。对外开放的（有等级文件）只转发 App 自带的提示词，并按额度记账，
// 否则注册一个账号就等于拿到一个免费大模型。
func (a *api) handleAIComplete(w http.ResponseWriter, r *http.Request) {
	start := time.Now()
	user := authFromRequest(r).User
	var req AICompleteRequest
	status := "bad_request"
	defer func() {
		a.logger.Printf("time=%s msg=ai_complete user=%s in=%d result=%s duration=%s",
			start.UTC().Format(time.RFC3339Nano), user.Username,
			len(req.System)+len(req.User), status, time.Since(start).Round(time.Millisecond))
	}()
	refuse := func(httpStatus int, code string) {
		status = code
		writeError(w, httpStatus, code)
	}
	limit := int64(maxAICompleteBytes)
	if a.plan != nil {
		limit = maxHostedAIBytes
	}
	if err := decodeJSONBody(w, r, &req, limit); err != nil {
		var tooLarge *http.MaxBytesError
		if a.plan != nil && errors.As(err, &tooLarge) {
			refuse(http.StatusRequestEntityTooLarge, "too_large")
			return
		}
		refuse(http.StatusBadRequest, "bad_request")
		return
	}
	if strings.TrimSpace(req.System) == "" || strings.TrimSpace(req.User) == "" {
		refuse(http.StatusBadRequest, "bad_request")
		return
	}
	if a.plan != nil && !trialPrompts[sha256Hex(req.System)] {
		refuse(http.StatusForbidden, "ai_unknown_app")
		return
	}
	if !a.aiReady(w) {
		status = "unavailable"
		return
	}
	ctx, release, ok := a.acquireAI(w, r, aiUserKey(user.ID), a.ai.requests)
	if !ok {
		status = "unavailable"
		return
	}
	defer release()
	// 轮到自己了再查额度：前一个请求用掉的已经记上了。
	limits := a.aiLimitsOf(user.ID)
	if !a.aiQuotaLeft(limits) {
		refuse(http.StatusTooManyRequests, "ai_quota_exceeded")
		return
	}
	meter := &tokenMeter{}
	defer func() { a.recordAIUsage(limits, meter.used.Load()) }()
	content, err := a.ai.chat.Complete(withTokenMeter(ctx, meter), req.System, req.User)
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
	if !a.aiReady(w) {
		return
	}
	waiting, stop := context.WithTimeout(r.Context(), a.ai.timeout)
	defer stop()
	leave, ok := a.waitTurn(waiting, w, aiUserKey(authFromRequest(r).User.ID))
	if !ok {
		return
	}
	defer leave()
	// 先收完图片再占名额，免得一个传得很慢的人把大家的名额占住。
	upload, status, code := parseAIUpload(w, r, false)
	if upload == nil {
		writeError(w, status, code)
		return
	}
	defer upload.cleanup()
	ctx, cancel := context.WithTimeout(r.Context(), a.ai.timeout)
	defer cancel()
	release, ok := takeSlot(ctx, w, a.ai.requests)
	if !ok {
		return
	}
	defer release()
	texts := a.ai.ocrAll(ctx, upload.paths)
	if r.Context().Err() != nil {
		return
	}
	writeJSON(w, http.StatusOK, AIOCRResponse{Texts: texts, ElapsedMS: time.Since(start).Milliseconds()})
}
