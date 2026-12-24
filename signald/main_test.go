package main

import (
	"context"
	"io"
	"log"
	"strings"
	"testing"
	"time"
)

func env(m map[string]string) func(string) string { return func(k string) string { return m[k] } }

func TestParseOptions(t *testing.T) {
	o, err := parseOptions(nil, env(nil), io.Discard)
	if err != nil || o.addr != "127.0.0.1:50011" || o.stunAddr != ":50012" || o.cfg.AccessKey != "" || o.cfg.TrustedProxies != nil {
		t.Fatalf("%+v err=%v", o, err)
	}
	vars := env(map[string]string{
		"SIGNALD_ADDR": "127.0.0.1:1", "SIGNALD_STUN_ADDR": ":2", "SIGNALD_ACCESS_KEY": " k ",
		"SIGNALD_TRUSTED_PROXIES": "127.0.0.1, 10.1.2.3/8 ,::1",
	})
	o, err = parseOptions([]string{"--addr", "127.0.0.1:3"}, vars, io.Discard)
	if err != nil || o.addr != "127.0.0.1:3" || o.stunAddr != ":2" || o.cfg.AccessKey != "k" || len(o.cfg.TrustedProxies) != 3 ||
		o.cfg.TrustedProxies[1].String() != "10.0.0.0/8" {
		t.Fatalf("%+v err=%v", o, err)
	}
	for _, args := range [][]string{{"--trusted-proxies", "nope"}, {"serve"}, {"--nope"}} {
		if _, err := parseOptions(args, env(nil), io.Discard); err == nil {
			t.Errorf("%v 应报错", args)
		}
	}
}

// 启动后能正常停机，启动日志不带口令。
func TestRunStartsAndStops(t *testing.T) {
	logs := &syncBuffer{}
	cfg := defaultConfig()
	cfg.AccessKey = "secret-key"
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() {
		done <- run(ctx, options{addr: "127.0.0.1:0", stunAddr: "127.0.0.1:0", cfg: cfg}, log.New(logs, "", 0))
	}()
	for deadline := time.Now().Add(waitLimit); !strings.Contains(logs.String(), "msg=started"); time.Sleep(time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("没有启动")
		}
	}
	cancel()
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if got := logs.String(); !strings.Contains(got, "msg=stopped") || strings.Contains(got, "secret-key") {
		t.Fatalf("log=%q", got)
	}
}

func TestShutdownClosesClients(t *testing.T) {
	h := newHarness(t, nil)
	c, _ := h.login(newDevice(t))
	go h.s.hub.closeAll()
	c.expectClose(closeGoingAway, "shutdown")
}
