# 开发与贡献

## 环境要求

- Flutter 3.50+ / Dart ^3.14.3
- Go 1.26+
- Android SDK + JDK 17（构建 Android）
- SQLite 由 Go 纯驱动 `modernc.org/sqlite` 提供，不需要 cgo

## 只读检查客户端账本副本

[检查工具](../tools/check_ledger.py)使用 Python 3.9+ 标准库。仅使用已关闭、已合并 WAL 的独立客户端 v14 SQLite 副本。不要直接指向运行中的账本、服务端数据库或备份 ZIP，也不要手动删除日志文件。可选的原图目录必须与副本来自同一账本、同一时间。

```bash
python3 tools/check_ledger.py /path/to/copy.sqlite --originals /path/to/media/originals
python3 -B tools/test_check_ledger.py
```

工具只输出完整性、外键和有效退款、存钱流水、账单标签的失效引用计数。传入原图目录时，另统计标准分片路径下未被附件摘要引用的文件数和字节数，保留软删记录的引用。文件还可能被草稿或同步任务使用，不能据此判断可删除。退出码 0 表示已检查的数据库约束未发现异常，1 表示需核对，2 表示无法检查。未引用文件单独报告，不改变退出码。

## 运行测试

[故障模拟与性能测试](../app/scenarios/README.md)独立运行，覆盖断网、备份中断、并发记账和大账本。

以下每个命令块都从仓库根目录开始执行。

```bash
# 同步服务和设备直连发现服务
(cd server && go test ./...)
(cd signald && go test ./...)

# Flutter 客户端
(cd app && flutter pub get && flutter analyze && flutter test)
```

界面测试要用中文字体：macOS 自带；Debian / Ubuntu 先运行 `sudo apt-get install fonts-wqy-microhei`。

同一工作目录的 Flutter 测试和 Android 构建建议串行执行，避免原生资源重新生成时测试进程找不到 SQLite 动态库。

## Android 启动计时

在 `app/` 下执行 `flutter build apk --profile --target-platform android-arm64 --no-pub --dart-define=LEDGER_STARTUP_TIMING=true`。仅在显式启用的 profile 包中打印阶段名和从 Dart 启动流程开始的累计微秒数。安装在测试设备后用 `adb logcat -s flutter:I` 查看 `ledger_startup`。

按 prefs、node、account、ledger、adopt、svg、frame 顺序记录偏好、直连设置、账号、账本初始化、旧账号接管、图标预加载和首帧回调。相邻值相减得到阶段耗时。首帧回调不包含 Android 进程启动时间，也不能据此判断用户何时可以操作。首次安装与后续启动分开记录。

## Android 构建注意

v0.7.0 起正式应用 ID 为 `cn.rexding.orangooo`，调试包和性能测试包分别追加 `.debug` 和 `.profile`。Kotlin 命名空间保留 `cn.rexding.tuantuan`。启动默认图标用 `adb shell am start -n cn.rexding.orangooo/cn.rexding.tuantuan.MainActivity`。迁移接收动作只在正式构建登记，测试时请使用隔离设备和虚构账本。

Release 需要仓库外的 PKCS12 签名文件，别名 `orangooo`，私钥和证书库使用同一口令。将单行口令放在仅自己可读的文件中。环境变量只传文件的绝对路径。不要把密钥或口令放进 Dart 配置、仓库或日志。缺少正式配置时构建会失败，普通开发可用 `flutter run`。

```bash
# 在 app/ 执行，替换为自己的路径
export ORANGOOO_SIGNING_STORE=/path/to/release.p12
export ORANGOOO_SIGNING_PASSWORD_FILE=/path/to/release.pass
flutter build apk --release
```

官方证书 SHA-256 为 `69a11f1c32f3cc74e58c59ac1b9d6828cffdf717a217859eb258acd7c41c3b7c`。在仓库根目录执行 `sh tools/verify_release_apk.sh 文件名 版本名 实际版本号` 校验官方 APK 的证书、应用 ID、versionName、versionCode 和调试标志。分架构打包时，以输出 APK 中的 versionCode 为准。自行分发的构建请使用自己的应用 ID、签名和更新渠道，勿与官方包混用。

#### 同机交接验收包

具备原版签名环境和新版正式签名的维护者，设置 `ANDROID_HOME` 和上述签名路径、完成 Flutter 依赖准备后，准备好 `app/dart_defines.local.json`（内置服务地址），可在根目录执行 `sh tools/build_handoff_pair.sh <过渡包编号> <过渡包文件名> <新版版本名> <新版编号> <新版文件名>`。该脚本只在本地构建并校验两份 arm64 APK，不发布或修改更新源。

| 用途 | 应用 ID | 版本及实际 versionCode |
| --- | --- | --- |
| 覆盖 v0.6.8，提供本机快照 | `cn.rexding.tuantuan` | 0.6.9 · 4000 加编号 |
| 接收快照并登记账本 | `cn.rexding.orangooo` | 参数指定的版本 · 4000 加编号 |

时光照片的识别组件不在本仓库。打包时可用 `ORANGOOO_VISION_DIR` 指向含 `kotlin/`、`assets/vision/` 和 `test/` 的目录，实现 `LocalVision.kt` 里的 `PhotoAnalyzerFactory`，类名为 `OfficialPhotoAnalyzers`。不设时照常编译，时光只显示原照片。

旧包构建单独启用 `ORANGOOO_LEGACY_BRIDGE=1`，使用与 v0.6.8 一致的原证书。普通 release 仍要求新版正式签名。两端还要核对交接能力，仅包名匹配无法交接。后续发布包的实际版本号须高于同应用 ID 的候选包。按[跨包故障模拟](../app/scenarios/README.md#android-跨包迁移)在隔离设备验收。
- 主 Manifest 不允许明文 HTTP；本地开发调试可用 debug 构建（`android/app/src/debug/AndroidManifest.xml` 允许 localhost/局域网 http）。
- 截屏记账默认关闭；改动 `AutoBillAccessibilityService` 时请保持：
  - 自己的无障碍服务类名，不伪装成系统服务；
  - OCR 模式不读取页面节点，文字优先模式也以 OCR 兜底；
  - 不上传原始屏幕内容到日志或服务器；
  - `SystemShots` 只查新图片的名字和文件夹来认截图；非支付类应用里截的，本机认字不像账单就立即删掉副本。

### 给安装包带默认的发现服务和同步服务

源码里不预置任何服务地址。想让自己打的包装好就能跨网络直连，把 `app/dart_defines.example.json` 复制成 `app/dart_defines.local.json`（已被 git 忽略），填上发现服务的地址和访问口令（`DEFAULT_SIGNAL_URL`、`DEFAULT_SIGNAL_KEY`），构建时带上：

```bash
cd app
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

提交前请阅读[贡献指南](../CONTRIBUTING.md)。涉及协议或数据库结构的改动，请同步更新对应的[接口和架构文档](README.md#开发与接口)，并补充迁移和兼容性测试。

## 文档检查

在仓库根目录执行 `python3 tools/check_docs.py` 和 `git diff --check`。脚本检查 Markdown 行内链接、HTML 的 href 和 src、本仓库常用的标题锚点，以及链接目标是否在可分发范围内。检查包含未忽略的新文件，提交前仍需核对 `git status --short`，确保新文档和图片一起提交。外部网址和文档中的命令需单独核对。

## 文档插图

`docs/images/` 里的流程图由 `tools/docs_diagrams/build.py` 生成。改完文字或位置后运行 `python3 tools/docs_diagrams/build.py`（需要 macOS 自带的圆体和 Chrome）。
