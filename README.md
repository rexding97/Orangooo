# 橙团记账（Orangooo）

一个本地优先的家庭共享记账应用：Android 客户端（Flutter）+ 可自托管的 Go 服务端。数据默认保存在手机本地 SQLite；需要多设备同步时，可以让手机之间直接连接，也可以连接你自己的服务器；AI 识别在手机本地 OCR，可走家庭服务器 AI 或自己的 OpenAI 兼容渠道。

> 项目目标：让每个家庭都能把自己的账本数据握在自己手里。**不需要注册任何官方账号，也不需要把数据交给第三方服务器。**

## 功能概览

- **本地优先**：账单/分类/标签/账户/预算等保存在手机本地 SQLite，离线可用。
- **同步方式按账本选**：
  - **仅本机**：默认方式，不联网同步。
  - **设备直连**：扫码加入，手机之间直接传，账单和图片不经过任何服务器。双方要同时在线；打不通直连时就不同步，不会改走中转。
  - **服务器同步**：连接自托管的 `ledgerd`，不要求双方同时在线。
- **多本账本**：一台手机可以有多本账，各自选同步方式，切换时互不影响。
- **手机端备份与迁移**：可导出完整备份（含图片），备份可以恢复成一本新账本，也可以覆盖当前账本；也可以填一个 WebDAV 地址，让手机每天自动加密备份过去。
- **图记**：选截图，或从相册、其他 App 分享进来 → 本地 OCR → AI 提取草稿 → 人工确认后保存；支持优惠、退款、批量分组。存好后可以把相册里的原图移到回收站（安卓 11+，系统会再确认）。
- **越用越懂你**：备注详细程度三档可选；可以自己写要求、说一句话教它（设置里或直接跟助手说），确认账单时勾选要不要记住这家店；每天自动总结你改过的地方。所有记忆都能查看、删除，也能一键关掉。
- **账本助手**：你在 App 里能做的，跟它说一声也能做：查账、改单、批量改分类和标签、退款、报销、预算、存钱目标、物品、账本和 App 设置。能随手改回来的直接做并可撤销；改账单和重要设置先确认；删账本、恢复备份、注销账号只带你到页面，由你点最后一步。
- **账单导入**（助手里点回形针，或「我的 › 导入账单」）：微信、支付宝、一木记账有现成的处理方法；其他格式由 AI 现写一小段程序，在手机的隔离环境里分步处理、核对，预览确认后才入账，可整批撤销。支持 CSV、新旧 Excel、JSON 和带密码的压缩包。
- **AI 渠道可选**：家庭服务器 AI（DeepSeek 兼容）或用户自己的 OpenAI 兼容渠道（API Key 只存本机）。
- **截屏记账（Android 11+，默认关闭）**：用户主动开启后，只在指定支付/购物应用里用页面文字 + 本机 OCR 兜底检测账单页，弹出悬浮截屏按钮；不伪装成系统服务。

## 它是怎么工作的

![整体结构：手机保存账本；自己的服务器负责同步和转发 AI 请求，可选；AI 模型只收到文字](docs/images/overview.png)

账单先存在手机上，没有网络也能记。在家人的手机之间同步有两种办法：手机直接互传，或者通过自己的服务器；服务器还可以保管 AI 密钥并转发请求。截图在手机上识别成文字，脱敏后才发给 AI 模型；AI 只生成草稿，你确认后才入账。

图记、截屏记账、助手、文件导入和同步的流程图与说明，见[工作流程图解](docs/how-it-works.md)。

## 目录结构

```text
app/                 Flutter Android 客户端（本地 SQLite / 同步 / AI / UI）
server/              Go 自托管服务端（ledgerd）
signald/             Go 发现服务（可选，设备直连跨网络时用来找到对方，不经手账单）
docs/                架构、自托管、同步协议、隐私等文档
tools/               构建脚本
docker-compose.yml   服务端一键启动
```

## 快速开始：用 Docker 启动服务端

要求：Docker Desktop / Docker Engine + Docker Compose。

```bash
git clone <your-repo-url>
cd ledger-app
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

更多细节（HTTPS、公网访问、备份恢复、Linux systemd、不用 Docker 手动构建）见 [docs/self-hosting.md](docs/self-hosting.md)。

## 配置 App

1. 构建并安装 Android 客户端（见下）。
2. 打开「我的 › 账号」，填写你的服务器地址（例如 `https://ledger.example.com`），登录刚创建的用户。登录不会上传或改动任何一本账。
3. 选择哪本账要同步：在「我的 › 我的账本」新建一本「服务器同步」的账本，或者点进现有账本，在「同步方式」里改成服务器同步。
4. 需要 AI 时进入「我的 › AI 渠道」，对所有账本生效：
   - **服务器的 AI**：服务端配置了 `DEEPSEEK_API_KEY` 时可用；
   - **免费试用**：没登录时，带了作者服务器的安装包可以先试用几次；
   - **自己的 AI**：填写 OpenAI 兼容 Base URL、API Key、模型；API Key 只存在手机本机。
5. 如要使用截屏记账：进入「我的 › 截屏记账」，阅读说明后主动打开「启用截屏记账」，再到系统无障碍设置开启「橙团记账 · 截屏记账」。默认是**文字优先、本机 OCR 兜底**；也可以打开「仅用本地 OCR」不读取页面节点。

### 不用服务器：设备直连

1. 在「我的 › 我的账本 › 新建账本」里选「设备直连」；已有的账本，点进去在「同步方式」里改。
2. 在「我的 › 设备」里点「添加设备」出二维码，另一台手机扫码，核对两边的 6 位校验码后同意。
3. 在同一个 Wi-Fi 里到这里就能用。想在不同网络之间也能同步，需要在「我的 › 设备直连设置」里填一个发现服务地址；它只帮两台手机互相找到对方，搭建方法见 [signald/README.md](signald/README.md)。

## 构建 Android 客户端

要求：Flutter 3.50+ / Dart 3.14+、Android SDK、JDK 17。

```bash
cd app
flutter pub get
flutter analyze
flutter test
flutter build apk --release
```

产物通常在 `app/build/app/outputs/flutter-apk/app-release.apk`（以实际构建输出为准）。发布前请配置你自己的签名（见 [docs/development.md](docs/development.md)），不要提交 keystore。

## 手动构建/运行服务端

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

## 服务端配置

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
