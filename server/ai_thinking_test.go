package main

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

func TestDeepseekThinkingParam(t *testing.T) {
	for _, tc := range []struct {
		cfg  string
		want any
	}{
		{"", nil},
		{"disabled", "disabled"},
		{"off", "disabled"},
		{"enabled", "enabled"},
		{"weird", nil},
	} {
		var got map[string]any
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			b, _ := io.ReadAll(r.Body)
			_ = json.Unmarshal(b, &got)
			_, _ = w.Write([]byte(`{"choices":[{"message":{"content":"{}"}}]}`))
		}))
		chat := newDeepSeekChat(AIConfig{APIKey: "k", BaseURL: srv.URL, Model: "m", Thinking: normalizeThinking(tc.cfg)})
		if _, err := chat.Complete(context.Background(), "s", "u"); err != nil {
			t.Fatal(err)
		}
		srv.Close()
		th, has := got["thinking"].(map[string]any)
		if tc.want == nil {
			if _, present := got["thinking"]; present {
				t.Fatalf("%q: thinking should be omitted, got %v", tc.cfg, got["thinking"])
			}
			continue
		}
		if !has || th["type"] != tc.want {
			t.Fatalf("%q: want thinking.type=%v, got %v", tc.cfg, tc.want, got["thinking"])
		}
	}
}

func TestLoadAIConfigThinking(t *testing.T) {
	p := filepath.Join(t.TempDir(), "ai.env")
	if err := os.WriteFile(p, []byte("DEEPSEEK_API_KEY=k\nDEEPSEEK_THINKING=disabled\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg, err := loadAIConfig(p)
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Thinking != "disabled" {
		t.Fatalf("thinking = %q", cfg.Thinking)
	}
}
