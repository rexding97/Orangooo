# signald：设备直连的发现服务

两台手机要直接传账本，先得找到对方。`signald` 只做三件事：告诉互相关注的设备对方是否在线、
转发建立直连所需的信息、通过 STUN 告诉手机它的公网地址。

- **不经手账单和图片**，密文也不经手；没有中转（TURN）功能，直连不成就是不成。
- **没有数据库**，状态只在内存里，重启即清空。日志只有启动、停止和内部错误标记，
  不含消息内容、口令、IP 和设备编号。
- 运行中它能看到：设备编号、来源 IP、在线时间、谁和谁互相关注、连接地址。看不到账本名、成员名和账单。
- 它停了不影响记账，同一 Wi-Fi 下仍可同步，只是不同网络的手机找不到对方。

## 运行

```bash
go build -o signald .
SIGNALD_ACCESS_KEY='自己定一个长口令' SIGNALD_TRUSTED_PROXIES=127.0.0.1,::1 ./signald
curl http://127.0.0.1:50011/healthz
```

| 环境变量 | 命令行 | 默认 | 说明 |
|---|---|---|---|
| `SIGNALD_ADDR` | `--addr` | `127.0.0.1:50011` | HTTP / WebSocket |
| `SIGNALD_STUN_ADDR` | `--stun-addr` | `:50012` | STUN，UDP，同时支持 IPv4 和 IPv6 |
| `SIGNALD_ACCESS_KEY` | 无 | 空（不检查） | 访问口令，公网部署建议设置 |
| `SIGNALD_TRUSTED_PROXIES` | `--trusted-proxies` | 空 | 可信反向代理的 IP 或网段，逗号分隔 |

- 公网使用必须在前面加 HTTPS 反向代理，否则口令和设备编号会明文传输。
- 用了反向代理就要设置 `SIGNALD_TRUSTED_PROXIES`，否则所有手机会被当成同一个来源，很快达到连接上限。
  没列入的来源发来的 `X-Forwarded-For` 会被忽略。
- STUN 走 UDP，不经过反向代理，需在防火墙单独放行。手机会用“服务域名 + `ready` 里的端口”访问它，
  所以域名要直接解析到这台机器，不能只指向 CDN，对外端口也要与监听端口一致。

反向代理示例（Caddy，自动支持 WebSocket）：

```caddyfile
signal.example.com {
    reverse_proxy 127.0.0.1:50011
}
```

用 Nginx 时，`proxy_read_timeout` 要大于 10 分钟，并转发 `Upgrade`、`Connection` 和 `X-Forwarded-For`。

### Docker

```bash
docker build -t orangooo-signald .
docker run -d --name signald --restart unless-stopped --network host \
  -e SIGNALD_ACCESS_KEY='自己定一个长口令' -e SIGNALD_TRUSTED_PROXIES=127.0.0.1,::1 orangooo-signald
```

请在 Linux 上使用 `--network host`：端口映射可能改写来源地址，STUN 就会报出错误的公网地址。

## 限制

| 项目 | 数值 |
|---|---|
| 单条消息 | 8 KiB；超过 64 KiB 直接断开 |
| 每设备每分钟消息（含 ping） | 60，重连不清零 |
| 每来源同时连接 / 每分钟新建 | 20 / 60（IPv6 按 /64 计） |
| 全部连接 | 2000 |
| 关注列表 | 64 |
| 每设备同时有效的邀请 | 8，最长 10 分钟，每个邀请最多 8 台设备敲门 |
| 未认证 / 没有消息 | 5 秒 / 10 分钟后断开 |
| STUN | 每来源每秒 20 次，总计每秒 2000 次 |

关闭码：`4401` 认证失败、口令不对或认证超时；`4409` 同一设备有了新连接；`1008` 持续超限或收不动；
`1009` 消息过大；`1001` 闲置或停机。连接数超限时握手返回 HTTP 429。

## 开发

```bash
go vet ./... && go test -race ./...
```

`testdata/auth_vector.json` 是给手机端对照的固定签名样例。测试发现它变了，说明签名格式变了，
已发布的手机端会连不上；确属有意修改时才用 `go test -run TestAuthVectorFile . -update` 重写。
