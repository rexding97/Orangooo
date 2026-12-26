package main

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestClosedRegistration(t *testing.T) {
	store, err := openStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	// 关闭注册不影响已经建好的账号登录。
	if _, _, err := store.AddUser("chengzi", "橙子", "home", "password-123"); err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewServer(newAPIHandlerWithPlan(store, nil, nil, nil, withClosedRegistration()))
	defer srv.Close()
	post := func(path, body string) int {
		res, err := http.Post(srv.URL+path, "application/json", strings.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		res.Body.Close()
		return res.StatusCode
	}
	if code := post("/v1/auth/register", `{"username":"tuanzi","password":"password-123","device_id":"d1"}`); code != http.StatusForbidden {
		t.Fatalf("register = %d, want 403", code)
	}
	if code := post("/v1/auth/login", `{"username":"chengzi","password":"password-123","device_id":"d1"}`); code != http.StatusOK {
		t.Fatalf("login = %d, want 200", code)
	}
}
