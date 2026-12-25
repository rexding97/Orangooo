<p align="center"><img src="design/app_icon.svg" width="112" alt="橙团记账图标"></p>
<h1 align="center">橙团记账（Orangooo）</h1>
<p align="center"><b>付完款截张图，账就记好了。</b><br>给一家人用的安卓记账应用，个人和家庭免费，没有广告。</p>
<p align="center">
  <a href="https://orangooo.rexding.cn">官网和下载</a> ·
  <a href="https://github.com/rexding97/Orangooo/releases/latest">安装包</a> ·
  <a href="docs/how-it-works.md">它怎么工作</a> ·
  <a href="docs/self-hosting.md">自己搭服务器</a>
</p>

## 1. 截图就能记

一次选好几张截图，它一笔一笔分好，金额、商户、分类都填上，你点一下确认。金额拿不准时，它把原图里那几行裁出来给你看，你点过才能保存。

![三张付款截图各变成一笔填好分类的账单](docs/images/home-snap.png)

## 2. 和家人的手机直接同步

扫个码，就能共用一本账。账单和图片加密后直接传到对方手机，不经过服务器，也不用注册。总是没法同时在线的话，可以改用服务器同步，服务器能自己搭。

![橙子记了一笔，团子的手机上也有了](docs/images/home-share.png)

## 3. 跟助手说一声就行

App 里你能做的，助手都能做：查账、批量改、定期记账、换设置。有些你自己点不出来的它也行：配一套新颜色、给分类画图标、重排首页。要改账单，它先列给你看；删账本这类不能反悔的事，最后一步由你自己点。

![说一句“上周的打车都标成待报销”，助手列出 4 笔等确认](docs/images/home-talk.png)

## 还有这些

- **账单存在自己手机里**，没网也能记。可以每天自动加密备份到你的网盘（WebDAV），也能导出完整备份。
- **发给 AI 之前先遮住你是谁**：图片不发给 AI 模型，只发手机认出来的文字；人名、手机号、地址、单号先遮掉。规则遮挡可能有遗漏，见[隐私说明](docs/privacy.md)。
- **越用越懂你**：记住你常去的店怎么分类、备注写多细，随时能查看和删除。
- **以前的账能搬过来**：微信、支付宝、一木记账的文件直接导入，其他表格由 AI 整理，导错了整批撤销。
- 预算、存钱目标、退款、报销、周期记账、多本账本，都有。

## 开始用

从[官网](https://orangooo.rexding.cn)下载安装包，需要 Android 7.0 及以上的 64 位手机。每部手机可以免费体验 200 次 AI，不用注册，也不用填密钥。

- 识别一次截图算 1 次；问助手一句，它调用几次 AI 就算几次，一般 2～3 次。
- 用完不会恢复。可以填自己的 AI 密钥（兼容 OpenAI 接口），或者登录服务器账号接着用。
- 手动记账、统计和同步不用 AI，不限次数。

<details>
<summary>在付款页面上直接截图（Android 11 及以上）</summary>

进入「我的 › 截屏记账」，阅读说明后主动打开「启用截屏记账」，再到系统无障碍设置开启「橙团记账 · 截屏记账」。默认是**文字优先、本机 OCR 兜底**；也可以打开「仅用本地 OCR」不读取页面节点。

</details>

<details>
<summary>和家人的手机直连</summary>

1. 在「我的 › 我的账本 › 新建账本」里选「设备直连」；已有的账本，点进去在「同步方式」里改。
2. 在「我的 › 设备」里点「添加设备」出二维码，另一台手机扫码，核对两边的 6 位校验码后同意。
3. 在同一个 Wi-Fi 里到这里就能用。想在不同网络之间也能同步，需要在「我的 › 设备直连设置」里填一个发现服务地址；它只帮两台手机互相找到对方，搭建方法见 [signald/README.md](signald/README.md)。

</details>

<details>
<summary>连自己的服务器</summary>

1. 打开「我的 › 账号」，填写你的服务器地址（例如 `https://ledger.example.com`），登录刚创建的用户。登录不会上传或改动任何一本账。
2. 选择哪本账要同步：在「我的 › 我的账本」新建一本「服务器同步」的账本，或者点进现有账本，在「同步方式」里改成服务器同步。
3. 需要 AI 时进入「我的 › AI 渠道」，对所有账本生效：
   - **服务器的 AI**：服务端配置了 `DEEPSEEK_API_KEY` 时可用；
   - **免费体验**：没登录时，带了作者服务器的安装包，每部手机可以免费体验 200 次 AI，不用注册，也不用填密钥；
   - **自己的 AI**：填写 OpenAI 兼容 Base URL、API Key、模型；API Key 只存在手机本机。

</details>

## 自己搭服务器

服务器是可选的，用来在家人不同时在线时同步，也可以替全家保管 AI 密钥。

要求：Docker Desktop / Docker Engine + Docker Compose。

```bash
git clone https://github.com/rexding97/Orangooo.git
cd Orangooo
cp .env.example .env       # 可选：填写 DEEPSEEK_API_KEY 等服务端 AI 配置
docker compose up -d --build
```

服务端默认只监听 `127.0.0.1:50009`。检查健康状态：

```bash
curl http://127.0.0.1:50009/healthz
```

创建第一个用户（首次运行）：

```bash
docker compose exec -u ledger ledgerd ledgerd user add \
  --username alice --display 我 --ledger home --data /data
# 按提示输入密码（不会回显；也可通过 --password-stdin 传入）
```

HTTPS、公网访问、备份恢复、Linux systemd 和不用 Docker 的装法，见[自托管指南](docs/self-hosting.md)。

<details>
<summary>服务端配置项</summary>

| 配置 | 说明 | 默认 |
|---|---|---|
| `--data` / `LEDGERD_DATA` | 数据目录 | `./data` |
| `--addr` / `LEDGERD_ADDR` | 监听地址 | `127.0.0.1:50009` |
| `--ai-env` / `LEDGERD_AI_ENV` | AI 配置文件 | `ai.env` |
| `--plan` / `LEDGERD_PLAN_FILE` | 用户等级和额度，对外开放注册时才需要，见[自托管](docs/self-hosting.md) | 空 = 不限 |
| `DEEPSEEK_API_KEY` | 服务端 AI Key（也可写在 `ai.env`） | 空 = AI 关闭 |
| `DEEPSEEK_BASE_URL` | OpenAI 兼容 Chat Completions Base URL | `https://api.deepseek.com` |
| `DEEPSEEK_MODEL` | 模型名 | `deepseek-chat` |
| `DEEPSEEK_THINKING` | `disabled` / `enabled`，是否让模型先思考（思考更慢） | 不传（服务商默认） |

说明：服务端不配置 AI 时，同步、账本、预算等所有基础功能照常工作；AI 接口返回 `503 ai_not_configured`。旧版服务端 OCR（`server/ocr/main.swift`）是 macOS 可选的兼容组件；新客户端已经使用手机端本地 OCR，自托管 Linux 环境不需要它。

</details>

## 从源码构建

```text
app/                 Flutter Android 客户端（本地 SQLite / 同步 / AI / UI）
server/              Go 自托管服务端（ledgerd）
signald/             Go 发现服务（可选，设备直连跨网络时用来找到对方，不经手账单）
docs/                架构、自托管、同步协议、隐私等文档
tools/               构建脚本
docker-compose.yml   服务端一键启动
```

<details>
<summary>构建安卓应用</summary>

要求：Flutter 3.50+ / Dart 3.14+、Android SDK、JDK 17。

```bash
cd app
flutter pub get
flutter analyze
flutter test
flutter build apk --release
```

产物通常在 `app/build/app/outputs/flutter-apk/app-release.apk`（以实际构建输出为准）。发布前请配置你自己的签名（见 [docs/development.md](docs/development.md)），不要提交 keystore。

</details>

<details>
<summary>构建和运行服务端</summary>

```bash
cd server
go test ./...
go build -o ledgerd .
./ledgerd --data ./data serve --addr 127.0.0.1:50009
```

首次使用在另一个终端创建用户：

```bash
./ledgerd --data ./data user add --username alice --display 我 --ledger home
```

数据目录结构：

```text
data/
  ledger.db          SQLite 数据库（用户、账本、同步记录等）
  blobs/<前两位>/<sha256>          原图/文件内容
  blobs/<前两位>/<sha256>.thumb    缩略图
```

</details>

## 文档

- [工作流程图解](docs/how-it-works.md)：用流程图看懂每个功能
- [自托管指南](docs/self-hosting.md)：Docker、手动部署、HTTPS、账号管理、常见问题
- [备份与恢复](docs/backup-restore.md)：备份文件、恢复步骤、校验
- [架构与数据模型](docs/architecture.md)：客户端/服务端/同步/AI 数据流
- [同步协议 v1](docs/sync-protocol.md)
- [AI 导入接口](docs/ai-import.md)
- [账号、多账本与共享](docs/accounts-ledger.md)
- [隐私与数据边界](docs/privacy.md)
- [已知限制](docs/known-limitations.md)
- [开发与贡献指南](docs/development.md)
- [更新记录](CHANGELOG.md)

## 许可

源码公开，个人和家庭免费使用，商用需要作者授权。

整个仓库（客户端、服务端 `server/`、发现服务 `signald/`、文档）自 v0.4.0 起按 [PolyForm Noncommercial License 1.0.0](LICENSE) 提供；v0.3.1 及更早的版本仍按它们发布时的许可。

- **可以**：自己和家人使用；自己搭服务器给家人、朋友用（不收费）；阅读、修改源码用于学习和研究；公益、教育、科研机构使用。
- **不可以**：把本项目或改过的版本作为商品、付费服务出售或运营；放进商业产品里；在公司等营利性组织里使用。
- **商用**：需要另外取得作者的书面授权，请通过 App「关于」页里的联系方式联系作者。
- 转发本项目的任何部分时，要附上 [LICENSE](LICENSE) 和 [NOTICE](NOTICE)。

上面几条是方便理解的说明，有出入时以 LICENSE 的英文原文为准。按通行定义，这份许可不属于「开源许可」。
- 品牌名「橙团记账」、Logo 与 `design/icons/` 下的自绘图标版权归项目作者所有；仓库不附带第三方分类图标包，详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

## 安全与隐私提示

- 请通过 HTTPS 暴露服务端；不要直接暴露 `127.0.0.1` 之外的无 TLS 端口到公网。
- 备份文件包含完整账本与图片，请妥善保管；恢复前先验证备份。
- AI 渠道会发送识别所需的脱敏文字/上下文，请先阅读 [docs/privacy.md](docs/privacy.md)。
- 截屏记账需要无障碍权限，默认关闭；它只在你明确打开后工作，具体见设置页和隐私说明。
