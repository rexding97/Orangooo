// signald 是设备直连用的发现服务：告诉两台手机对方是否在线，并转发建立直连所需的信息。
// 没有数据库，不保存、不记录任何消息内容。
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"
)

var version = "0.1.0"

type options struct {
	addr, stunAddr string
	cfg            config
}

func envOr(getenv func(string) string, key, fallback string) string {
	if v := strings.TrimSpace(getenv(key)); v != "" {
		return v
	}
	return fallback
}

// parseOptions 读取命令行和环境变量，命令行优先。访问口令只能用环境变量，免得出现在进程列表里。
func parseOptions(args []string, getenv func(string) string, output io.Writer) (options, error) {
	o := options{cfg: defaultConfig()}
	fs := flag.NewFlagSet("signald", flag.ContinueOnError)
	fs.SetOutput(output)
	fs.StringVar(&o.addr, "addr", envOr(getenv, "SIGNALD_ADDR", "127.0.0.1:50011"), "HTTP/WebSocket 监听地址（SIGNALD_ADDR）")
	fs.StringVar(&o.stunAddr, "stun-addr", envOr(getenv, "SIGNALD_STUN_ADDR", ":50012"), "STUN 的 UDP 监听地址（SIGNALD_STUN_ADDR）")
	proxies := fs.String("trusted-proxies", envOr(getenv, "SIGNALD_TRUSTED_PROXIES", ""), "可信反向代理的 IP 或网段，逗号分隔（SIGNALD_TRUSTED_PROXIES）")
	if err := fs.Parse(args); err != nil {
		return o, err
	}
	if fs.NArg() > 0 {
		return o, errors.New("不支持的参数")
	}
	o.cfg.AccessKey = strings.TrimSpace(getenv("SIGNALD_ACCESS_KEY"))
	for item := range strings.SplitSeq(*proxies, ",") {
		if item = strings.TrimSpace(item); item == "" {
			continue
		}
		prefix, err := netip.ParsePrefix(item)
		if err != nil {
			ip, ipErr := netip.ParseAddr(item)
			if ipErr != nil {
				return o, fmt.Errorf("可信代理格式不对：%q", item)
			}
			prefix = netip.PrefixFrom(ip, ip.BitLen())
		}
		o.cfg.TrustedProxies = append(o.cfg.TrustedProxies, prefix.Masked())
	}
	return o, nil
}

func run(ctx context.Context, o options, logger *log.Logger) error {
	udpAddr, err := net.ResolveUDPAddr("udp", o.stunAddr)
	if err != nil {
		return err
	}
	udp, err := net.ListenUDP("udp", udpAddr)
	if err != nil {
		return err
	}
	defer udp.Close()
	ln, err := net.Listen("tcp", o.addr)
	if err != nil {
		return err
	}
	o.cfg.StunPort = udp.LocalAddr().(*net.UDPAddr).Port
	s := newServer(o.cfg, logger)
	srv := &http.Server{
		Handler:           s.handler(),
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       time.Minute,
		MaxHeaderBytes:    16 << 10,
		ErrorLog:          log.New(io.Discard, "", 0), // 标准库的错误日志带来源地址
	}
	errCh := make(chan error, 2)
	go func() { errCh <- srv.Serve(ln) }()
	go func() { errCh <- serveSTUN(udp, time.Now) }()
	logger.Printf("msg=started version=%s addr=%s stun=%s access_key=%t",
		version, ln.Addr(), udp.LocalAddr(), o.cfg.AccessKey != "")
	select {
	case err := <-errCh:
		_ = srv.Close()
		return err
	case <-ctx.Done():
	}
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	done := make(chan struct{})
	go func() { s.hub.closeAll(); close(done) }()
	err = srv.Shutdown(shutdownCtx)
	select {
	case <-done:
	case <-shutdownCtx.Done():
	}
	logger.Print("msg=stopped")
	return err
}

func main() {
	o, err := parseOptions(os.Args[1:], os.Getenv, os.Stderr)
	if errors.Is(err, flag.ErrHelp) {
		return
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "signald:", err)
		os.Exit(2)
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	if err := run(ctx, o, log.New(os.Stderr, "", log.LstdFlags|log.LUTC)); err != nil {
		fmt.Fprintln(os.Stderr, "signald:", err)
		os.Exit(1)
	}
}
