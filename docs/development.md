# 开发与贡献

## 环境要求

- Flutter 3.50+ / Dart 3.14+
- Go 1.26+
- Android SDK + JDK 17（构建 Android）
- SQLite 由 Go 纯驱动 `modernc.org/sqlite` 提供，不需要 cgo

## 运行测试

```bash
# Go
cd server && go test ./...

# Flutter
cd app
flutter pub get
flutter analyze
flutter test
```

界面测试要用中文字体：macOS 自带；Debian / Ubuntu 先运行 `sudo apt-get install fonts-wqy-microhei`。

## Android 构建注意

- 发布构建请配置自己的 keystore；`key.properties`、`*.jks`、`*.keystore` 已被 `.gitignore` 忽略，**不要提交**。
- 主 Manifest 不允许明文 HTTP；本地开发调试可用 debug 构建（`android/app/src/debug/AndroidManifest.xml` 允许 localhost/局域网 http）。
- 截屏记账默认关闭；改动 `AutoBillAccessibilityService` 时请保持：
  - 自己的无障碍服务类名，不伪装成系统服务；
  - OCR 模式不读取页面节点，文字优先模式也以 OCR 兜底；
  - 不上传原始屏幕内容到日志或服务器；
  - `SystemShots` 只查新图片的名字和文件夹来认截图；非支付类应用里截的，本机认字不像账单就立即删掉副本。

### 给安装包带默认的发现服务和同步服务

源码里不预置任何服务地址。想让自己打的包装好就能跨网络直连，把 `app/dart_defines.example.json` 复制成 `app/dart_defines.local.json`（已被 git 忽略），填上发现服务的地址和访问口令（`DEFAULT_SIGNAL_URL`、`DEFAULT_SIGNAL_KEY`），构建时带上：

```bash
flutter build apk --release --dart-define-from-file=dart_defines.local.json
```

`tools/build_apk.sh` 发现这个文件会自动带上。用户没在「设备直连设置」里填过地址时用这个默认值；填过或停用过，就一直按用户的来。

同一个文件里的 `DEFAULT_SERVER_URL` 是随安装包提供的同步服务：填了以后，账号页默认登录、注册到这台服务器，不显示地址，用户仍然可以改用自己的。对外开放的服务器要配等级和额度，见[自托管](self-hosting.md)。

这些服务在界面上写作「作者的」，会说明由作者自费提供、主要供试用，并带上「关于」页里的联系和捐赠入口。自己改版发布时，请把 `app/assets/about/` 里的二维码换成自己的。

注意：口令打进安装包后，拿到安装包的人都能把它取出来，只能挡住随手扫描，不能当成秘密。发现服务不经手账单和图片，滥用靠它自己的限流来挡。

## 服务端开发

```bash
cd server
go run . --data ./tmp-data serve --addr 127.0.0.1:50009
```

数据库迁移在 `server/store.go` 的 `initSchema`；新增迁移请追加版本并写测试。

## 提交规范

1. 先开 Issue 描述问题/需求（小改动可以直接 PR）。
2. 一个 PR 只做一件事；说明改动原因、测试方式和兼容性影响。
3. 涉及协议/数据库 schema 的改动必须同时更新 `docs/` 并补充迁移/兼容测试。
4. 不要提交个人配置、真实账本、密钥、域名、服务器路径。

更多协作约定见 [CONTRIBUTING.md](../CONTRIBUTING.md)、[SECURITY.md](../SECURITY.md)。

## 文档插图

`docs/images/` 里的流程图由 `tools/docs_diagrams/build.py` 生成。改完文字或位置后运行 `python3 tools/docs_diagrams/build.py`（需要 macOS 自带的圆体和 Chrome）。
