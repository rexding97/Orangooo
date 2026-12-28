# 自托管指南

本指南按步骤说明如何在自己的电脑、NAS 或 VPS 上运行 `ledgerd`。目标是：**数据在自己手里，服务端可以随时备份和迁移。**

## 方式 A：Docker Compose（推荐）

### 1. 准备

- 安装 Docker Engine / Docker Desktop，包含 `docker compose`
- 克隆仓库并进入根目录

```bash
git clone <your-repo-url>
cd ledger-app
```

### 2. 配置（可选）

```bash
cp .env.example .env
```

需要服务端 AI 时填写 `DEEPSEEK_API_KEY`；不需要可以留空。基础记账/同步不依赖 AI。

> 自己的 AI Key 也可以只配置在手机端的「我的 › AI 渠道 › 自己的 AI」里，不经过服务端。

### 3. 启动

```bash
docker compose up -d --build
docker compose ps
curl http://127.0.0.1:50009/healthz
```

健康响应应包含 `{"ok":true,...}`。

### 4. 创建用户和账本

`user add` 会创建一个账号和一个独立账本：

```bash
docker compose exec -u ledger ledgerd ledgerd user add \
  --username alice --display 我 --ledger home --data /data
```

按提示输入密码；也可以使用 stdin 传密码（适合脚本）：

```bash
printf '%s\n' "$PASSWORD" | docker compose exec -T -u ledger ledgerd \
  ledgerd user add --username alice --display 我 --ledger home --data /data --password-stdin
```

创建第二个共享同一账本的用户：再次执行 `user add`，但使用**同一个 `--ledger home`**；或者用 App 里的「生成邀请码」让另一台设备加入。

### 5. 手机连接

先在手机能访问的地址上提供服务端（见下一节 HTTPS）。App 里打开：

「我的 › 账号」→ 服务器地址填写 `https://你的域名` → 用户名密码登录。然后在「我的 › 我的账本」新建服务器同步的账本，或把现有账本改成服务器同步。

### 6. 公网 / HTTPS

服务端默认只监听 `127.0.0.1:50009`，不要直接把无 TLS 的 50009 暴露到公网。任选一种反代方式：

- Caddy（自动 HTTPS）：
  ```caddyfile
  ledger.example.com {
      reverse_proxy 127.0.0.1:50009
  }
  ```
- Nginx / Lucky / Traefik：把 `https://ledger.example.com` 反代到 `http://127.0.0.1:50009`，确保 HTTPS 证书有效。
- 局域网自用也必须使用 HTTPS，或者仅在开发调试时使用；release 版 Android 客户端默认禁止明文 HTTP。

## 方式 B：手动构建与运行

```bash
cd server
go test ./...
go build -o ledgerd .
./ledgerd --data ./data user add --username alice --display 我 --ledger home
./ledgerd --data ./data serve --addr 127.0.0.1:50009
```

> macOS 提示：如果 `--data` 指向外置盘（`/Volumes/<盘名>/...`），ledgerd 会先确认该盘已挂载；盘没插上时直接拒绝启动，避免在内置盘上悄悄新建一个空账本。

可选 AI 配置：在 `server/` 目录创建 `ai.env`（参考 `server/ai.env.example`），或设置环境变量 `DEEPSEEK_API_KEY`、`DEEPSEEK_BASE_URL`、`DEEPSEEK_MODEL`。

## 方式 C：Linux systemd（手动部署示例）

```ini
# /etc/systemd/system/ledgerd.service
[Unit]
Description=Orangooo sync server
After=network.target

[Service]
User=ledger
WorkingDirectory=/opt/ledger
ExecStart=/opt/ledger/ledgerd --data /var/lib/ledger serve --addr 127.0.0.1:50009
Restart=on-failure
Environment=LEDGERD_AI_ENV=/etc/ledger/ai.env

[Install]
WantedBy=multi-user.target
```

请将 `/var/lib/ledger` 设为只有运行用户可读写，并配合反向代理 HTTPS。

## 账号与设备管理

```bash
ledgerd --data ./data user list
ledgerd --data ./data user passwd --username alice
ledgerd --data ./data user rename --username alice --display 新名字
ledgerd --data ./data token list --username alice
ledgerd --data ./data token revoke <id>
ledgerd --data ./data user delete --username alice --confirm alice   # 注销，不能恢复
```

- 改密码、看登录的设备、注销，用户自己在 App 的「我的 › 账号 › 密码和设备」里就能做；忘了密码要由你用 `user passwd` 重设。
- 用户在 App 里从服务器删除独享账本后，数据保留 14 天再自动清除。期间误删，可先备份，再停服清空该账本在 `ledgers` 表的 `deleted_at`，去掉名称里的「#已删除」后缀，并补回 `ledger_members` 里的成员关系。没有现成的恢复命令。
- 注销会永久删除只有这个人用的账本和图片，共用的账本留给其他成员。你自己做的服务器备份里仍有旧数据，要等备份轮换掉才会消失。

- 一个账号默认属于一个当前账本；App 内可以创建/切换账本，或生成邀请码邀请另一半加入。
- 登录 token 每个设备一个，可单独吊销；重新登录同一 `device_id` 会轮换 token。
- 邀请码默认 7 天有效；请只发给可信任的人；发现泄露后让对方退出并在服务端吊销 token。
- 不带等级文件时，任何能访问到服务器的人都可以注册。账号建齐以后，启动时加 `--closed-registration`（或环境变量 `LEDGERD_CLOSED_REGISTRATION=1`）关掉注册；之后要加人用 `ledgerd user add`。
- 登录、注册、邀请码接口有基础内存限流（重启服务后重置）；如果部署在反向代理后，请确保代理正确传递客户端 IP（`X-Forwarded-For`）。

## 对外开放：用户等级和额度

只给自己和家人用的服务器不用管这一节，默认没有任何上限。

想让不认识的人也能注册，就要限制每个人能用多少，否则 AI 费用和硬盘都不可控。把 `server/plan.example.json` 复制一份改好，启动时带上：

```bash
ledgerd --data ./data serve --plan ./plan.json     # 或设置 LEDGERD_PLAN_FILE
```

| 字段 | 说明 |
|---|---|
| `notice` | App 登录页和账号页显示的一段说明，比如这个服务由谁出钱维持 |
| `donate_url` | 「支持这台服务器」按钮打开的网址，必须是 `https://`，留空不显示按钮 |
| `default_tier` | 新注册和没设置过等级的用户所在的等级 |
| `require_invite` | `true` 表示注册必须填邀请码，默认 `false` |
| `trial` | 让没有账号的手机免费试用几次 AI，见下；不写就不开放 |
| `tiers.<等级>.name` | 给用户看的等级名 |
| `tiers.<等级>.ai_tokens_per_day` | 每天的 AI 额度（按模型返回的 token 数算），`0` 不限 |
| `tiers.<等级>.ai_shared` | `true` 表示这个等级的所有人合用一份额度，`false` 表示每人一份 |
| `tiers.<等级>.ai_tokens_per_day_total` | 每人一份时，这个等级所有人加起来每天的上限，也就是你每天最多为他们花多少，`0` 不限 |
| `tiers.<等级>.storage_mb` | 每人名下账本的图片空间，`0` 不限 |

- AI 额度按北京时间每天 0 点清零。自己的额度或合计上限有一个用完，请求就直接被拒绝，不会再调用模型；已经在跑的请求会做完，所以可能超出一点。
- 问到一半断开的请求，模型照样收费，所以也按发出去的内容粗算用量。
- 带了等级文件后，AI 只转发 App 自带的提示词（`server/trial_prompts.txt` 里登记的指纹，管理员也一样），一次最多 192 KB，每人同时只处理一个、最多排 4 个。v0.6.0 及更早的 App 登录这样的服务器用不了 AI，更新 App 就行。App 改了提示词的新版本，要服务器先更新。
- 图片空间算在账本主人名下：家人往你的账本里传图，占的是你的空间。空间满了以后新图片传不上去，账单照常同步，图片留在手机上，腾出空间后自动补传。
- 改一个用户的等级：`ledgerd --data ./data user tier --username alice --tier supporter`，马上生效，不用重启。`user list` 能看到每个人的等级。
- 改了等级文件要重启服务。文件写错了服务不会启动。
- 带了等级文件后，同一个来源一小时最多注册 10 个账号。
- 想控制谁能注册，把 `require_invite` 设为 `true`，然后发邀请码：

  ```bash
  ledgerd --data ./data invite add --uses 5 --days 30 --note 给同事      # 能注册 5 个账号，30 天内有效
  ledgerd --data ./data invite add --tier supporter                    # 只能用一次，注册后直接是 supporter 等级
  ledgerd --data ./data invite list                                    # 看每个邀请码用了几次
  ledgerd --data ./data invite revoke ABCDE23456                       # 作废，已注册的账号不受影响
  ```

  邀请码不分大小写。这是注册用的邀请码，和 App 里「邀请家人」加入账本的邀请码不是一回事；已经有账号的人登录不需要它。
- 想让没有账号的人先试用 AI，加上 `trial`：

  ```json
  "trial": { "requests": 30, "tokens_per_day": 1000000, "new_devices_per_ip": 5 }
  ```

  `requests` 是每部手机一共能用几次，用完不恢复；`tokens_per_day` 是所有试用手机每天合用的 AI 额度，也就是你每天最多花多少；`new_devices_per_ip` 是同一个网络一天最多有几部新手机开始试用。

  这个接口不用登录，所以同样只转发 App 自带的提示词。试用有单独的名额，人再多也不会挤占登录用户。只有打包时把你的服务器设成默认地址的安装包，才会用到你的试用。
- 开放注册意味着别人的账单和图片存在你的服务器上，请先想清楚备份、安全和法律上的责任。

## 升级服务端

1. 先做备份：见 [备份与恢复](backup-restore.md)；
2. 拉取新代码/新镜像；
3. `docker compose up -d --build` 或替换二进制并重启；
4. 再次检查 `/healthz` 和日志；
5. 服务端启动时会自动执行数据库迁移（`schema_migrations` 表记录版本）。

## 常见问题

- **手机登录提示网络错误**：确认域名 HTTPS 证书有效、反代到 `127.0.0.1:50009`、手机能访问该域名；release 客户端不允许 `http://`。
- **AI 返回 `ai_not_configured`**：服务端没配置 `DEEPSEEK_API_KEY`；可以配置服务端，或在手机「我的 › AI 渠道」使用自己的 AI。
- **图片上传后另一台设备看不到**：先检查两台设备是否属于同一个账本；服务端 blob 按账本隔离。同步完成后再检查网络。
- **需要服务端 OCR 吗**：新客户端在手机本地 OCR，一般不需要；`server/ocr/main.swift` 是 macOS 可选组件，供当前服务器渠道整批无文字时的 `/v1/ai/ocr` 和旧版 `/v1/ai/recognize` 使用，可用 `LEDGER_OCR_BIN` 指定。
