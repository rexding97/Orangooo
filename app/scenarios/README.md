# 故障模拟与性能测试

在 `app/` 下执行。首次运行先执行 `flutter pub get`。需允许测试在本机回环地址启动临时 HTTP 服务。使用内存数据库、临时目录、模拟同步服务、模拟 WebDAV 和仓库演示图片，不连接生产环境。

```bash
dart analyze scenarios
flutter test --no-pub --concurrency=1 --reporter expanded scenarios
```

2026-12-27 前二十轮治理后，上海时区原 148 项全部通过，纽约时区的 29 项也通过。多台设备离线后合并超额时，明细都保留并标出「待核对」：账单按 0 元计入，存钱余额照实为负。G01 和 Y12 直连两处的判据按这条规则改过。各轮小节里“当前存在失败项”指当轮审查时的状态。

这组测试独立于默认的 `flutter test`。已知问题保留正确行为的断言，缺陷存在时命令会返回非零值。可用编号定位单个场景，例如 `flutter test --no-pub scenarios/sync_test.dart --plain-name A02`。

| 文件 | 场景与检查目标 |
| --- | --- |
| [review_extended_test.dart](review_extended_test.dart) | Y11–Y14、Y16–Y19 检查进度截断、三端退款、失效账户撤销、升级失败重开、切账、日期范围、拆分选择与累计写入。分别在 Asia/Shanghai 和 America/New_York 进程运行。 |
| [backup_test.dart](backup_test.dart) | S01 只删除最新快照后仍能恢复全部账单。S02 上传时移除附件不破坏快照。S04 远端原图截断且本机无副本时报告缺失。 |
| [sync_test.dart](sync_test.dart) | S03 配额不足并断网后补传原图。A02 两台设备离线退款合并后核对两端月支出。 |
| [accounting_test.dart](accounting_test.dart) | S05 跨日查重。A01 并发退款。A03 助手撤销时保留后续修改。A04 并发补齐闰年月末期次、删除后重跑。A05 退款与报销争用余额。 |
| [restart_test.dart](restart_test.dart) | L01 打开失败后继续切换账本并重开。S06 回放旧草稿，分别测试默认选择和手动重新勾选。 |
| [scale_test.dart](scale_test.dart) | P01 单图打开与索引查询对照。P02 单笔待推送记录生成与清理。只输出中位数，无固定耗时门槛。 |

## Android 跨包迁移

### 同机交接与恢复

在 app 目录运行以下检查。服务端演练只在本机启动临时 ledgerd，使用虚构数据。直连用例使用回环网络和模拟的设备存储及发现服务。

```sh
flutter test --no-pub --concurrency=1 test/handoff_snapshot_test.dart test/handoff_registration_test.dart test/sync_handoff_test.dart test/handoff_rescue_test.dart
flutter test --no-pub --concurrency=1 test/p2p/e2e_test.dart --plain-name 同机交接
LEDGER_HANDOFF_E2E=1 flutter test --no-pub test/sync_e2e_real_server_test.dart --plain-name 本地交接演练
(cd android && ./gradlew :app:testDebugUnitTest --offline)
(cd ../server && go test -race -count=1 ./...)
```

| 路径 | 核对项目 |
| --- | --- |
| [原生交接记录](../android/app/src/test/kotlin/cn/rexding/tuantuan/HandoffJournalTest.kt)与[登记](../test/handoff_registration_test.dart) | 取消与提交竞争、传输截断、第二本磁盘不足、同编号、回执丢失再启动。只登记一次，保留归档和原偏好。核验标记为 0 或仍有待核验标记时，冷启动也不可解锁。 |
| [快照](../test/handoff_snapshot_test.dart) | 对照软删除、自增高水位、队列、旧草稿路径、历史助手操作及图片。替换目标内容但保留总额仍须检出。缺少唯一原图时阻止接管，远端引用待核对。 |
| [服务器核对](../test/sync_handoff_test.dart)与[写入保护](../../server/handoff_test.go) | 拒绝账号、账本、成员和进度不一致。同一条两边都改时较新的生效，本机落败内容进入冲突记录。重复预算和周期账单只留一条。服务器代号变化须确认后从头核对。真实本地服务中旧端离线退 234 分、另记带图 567 分，对端新增 333 分。两边结果应为 766、567、333 分，退款一笔，队列清空，原图可读。 |
| [旧版副本](../test/handoff_rescue_test.dart) | 移交后逐本导出，含归档账本。恢复成新账本后支出为 12.34 元，原图可读。取消或写入失败时清理临时文件，交接状态和旧账本不变。 |
| [直连重配](../test/p2p/e2e_test.dart) | 校验原成员、新副本身份、双方离线账单及后续互传，服务器账务请求为零。 |

在隔离设备用 v0.6.8 记虚构支出 12.34 元。关 Wi-Fi、开飞行模式，按[迁移说明](../../docs/backup-restore.md#从旧版导入)安装两包并准备交接。验证预览、旧端取消、新端刷新、重新准备和强停。确认接管后重启两端，新端仍只有一笔、旧端只能显示移交状态。另在真机验证带图多账本、空间边界和实际配对。数据库测试无法覆盖 Android 跨应用调用和系统回收。

### 旧格式和风险对照

在 app 目录运行 `flutter test --no-pub --concurrency=1 scenarios/migration_handoff_test.dart`。这组[交接实验](migration_handoff_test.dart)用临时 SQLite 库和模拟服务区分本机复制、登录和重新同步。H01、H06 走旧格式迁移文件。H02 至 H05 只模拟同构单账本的数据复制，跨包验收另见上节。

| 场景 | 检查结果的含义 |
| --- | --- |
| H01、H06 | 本地原图齐全时无取图请求。移除一张图后，对比服务器断网和直连对端离线、在线。旧文件导入后核对账本编号、退款、删除记录和同步进度。 |
| H02 | 复制后断网重启，检查退款净额与待发删除。登录其他账号不得上传，登录原账号后验证增量拉取、对端新成员、原图按需下载。 |
| H03、H04 | 风险对照。模拟服务端从备份恢复，观察首次推送与从零拉取的先后。再用同刻修改验证换设备编号可能改变冲突结果。这两项通过表示复现了原路径的风险，新路径另跑上节核对测试。 |
| H05 | 模拟旧端推送已落库但回执丢失。换设备重试后核对服务端序号、删除、退款条数、净额和队列。 |

在 app 目录运行 `flutter test --no-pub --concurrency=1 test/legacy_import_test.dart test/ledger_migration_test.dart test/migration_page_test.dart test/app_news_test.dart`。检查[迁移文件导入](../test/legacy_import_test.dart)中第二本写入失败后的清理与重试、重启后重复提交、重名、归档、退款净额和附件内容，以及文件被替换和错误来源。

另用隔离 Android 设备安装旧版和两份相同新证书、版本号递增的正式构建。用虚构账单按[从旧版导入](../../docs/backup-restore.md#从旧版导入)分别测试新版未启动和已打开时的交接，确认导入前不改变当前账本。重开并核对金额、原图和归档，再覆盖升级新包。缺签名配置、错误包名、错误版本号和旧证书均应阻止正式包通过校验。测试时不要卸载实际用户的旧包。

## 隐私、注销与备份保留

从仓库根目录运行。全部使用虚构文字、临时库和测试目录，无需模型密钥或线上账号。

```sh
(cd app && flutter test --no-pub --concurrency=1 test/privacy_prompt_test.dart test/privacy_mask_test.dart test/account_security_page_test.dart)
(cd server && go test -race -count=1 -run '^Test(PrivacyRetention|BlobDeletion|BackupCommand)' .)
python3 -B tools/test_rotate_ledger_backups.py
```

| 用例 | 故障与通过条件 |
| --- | --- |
| [模型最终输入](../test/privacy_prompt_test.dart) | 给个人号码和姓名插入换行、全角空格或分组。检查明文不会传给模型，商品编号、相邻金额、行号保留，标签不跨图生效。 |
| [注销任务](../../server/privacy_retention_test.go) | 让任务登记失败，检查账号和原图仍在。阻塞文件删除，再模拟重启、重新上传、其他账本引用、跨版本恢复。独享残图不进入新备份，恢复后不从旧目录带回，共用图片保留。只读目录测试可能因管理员权限跳过，非空目录故障仍会执行。 |
| [备份命令](../../server/restore_test.go) | 用相对路径备份到同级目录，拒绝本目录、上下级目录及指向其中的链接。 |
| [轮换](../../tools/test_rotate_ledger_backups.py) | 模拟连续失败、损坏或过期的副本、空原图、迁移记录缺失、切换和删除中断。校验失败保留原入口，成功后才清理到期快照和上次未删完的目录。 |

## 备份、恢复和旧客户端重连

从仓库根目录依次执行。需要 Go 工具链，竞态检测需要支持 cgo。最后一条命令临时构建本地 ledgerd，只运行恢复用例，使用随机回环端口和虚构账号。

```sh
(cd server && go vet ./... && go test -race -count=1 ./...)
(cd app && flutter test --no-pub --concurrency=1 test/ledger_backup_test.dart test/cloud_backup_test.dart test/thumbnail_upgrade_test.dart test/assistant_pending_test.dart test/agent_undo_test.dart test/save_atomic_test.dart)
(cd app && LEDGER_RESTORE_E2E=1 flutter test --no-pub test/sync_e2e_real_server_test.dart --plain-name 本地恢复演练)
```

| 用例 | 注入故障与通过条件 |
| --- | --- |
| [服务端快照](../../server/restore_test.go) | 将备份源指向缺库目录、零字节库或无关库，检查不会创建空备份。复用备份目录、删除图片、破坏库结构、让代号更新或最后一次切换失败。检查原账号、代号、原图、新旧缩略图和 SQLite 辅助文件。模拟 v8 迁移后源库仍是 v8。有未完成标记时禁止创建空库。 |
| [本机 HTTP](../test/sync_e2e_real_server_test.dart) | 备份后退 300 分、另记带图车票。停服恢复，两个旧客户端重连，再用空客户端验证净额 700、1201 分，三端代号更新、待推送归零且两份原图摘要匹配。 |
| [模拟网盘](../test/cloud_backup_test.dart) | 损坏或移除单本信息，仍能找到健康账本和历史快照。删除目标后，检查导出和备份中的独占图与共享图。 |
| [缩略图升级](../test/thumbnail_upgrade_test.dart) | 上传前截断一张缩略图，检查服务器原文件、其他图上传和待办，修复后重试。 |
| [草稿](../test/assistant_pending_test.dart) · [撤销](../test/agent_undo_test.dart) · [转账](../test/save_atomic_test.dart) | 确认前改变可记集合、合并不适用的退款、旧日志撤销同修订号后写内容、编辑与复制转账。检查保存范围、原记录、报表和导出类型。 |

## 编辑、确认与撤销时的数据一致性

在 app 目录依次运行。每条命令结束后再启动下一条，避免多个 Flutter 进程同时更新本机构建目录。

```sh
flutter test --no-pub --concurrency=1 test/save_atomic_test.dart test/bill_ux_test.dart test/agent_undo_test.dart test/assistant_parity_test.dart test/batch_edit_test.dart test/attachment_order_test.dart test/assistant_bill_set_test.dart test/ledger_scope_widget_test.dart test/ledger_read_only_test.dart test/ledger_manager_test.dart
flutter test --no-pub --concurrency=1 scenarios/shared_data_test.dart scenarios/agent_consistency_test.dart scenarios/operations_test.dart scenarios/collection_switch_test.dart scenarios/capture_undo_test.dart scenarios/continuity_test.dart scenarios/kill_test.dart
```

| 故障入口 | 注入时机与判据 |
| --- | --- |
| [编辑页与首页](../test/save_atomic_test.dart) | 输入后补货，或只改变原行、标签、图片。检查原行、库存流水、关联行和待同步队列，冲突时保留输入。删除确认前加退款，10 元账单仍有 7 元净额。再测恢复后重新删除，旧撤销应失效。 |
| [账单详情](../test/bill_ux_test.dart) | 备注弹窗与退款删除弹窗打开后改动数据库，确认旧输入和新数据都在。正常保存、删除、图片撤销作对照。 |
| [助手确认与撤销](../test/agent_undo_test.dart) | 保持修订号不变，修改备注、报销或退款。预览后新增退款或图片。批量撤销只恢复未冲突的账单。把删除清单传给编号与修订号相同的另一内存库，确认拒绝恢复。 |
| [双端同步](shared_data_test.dart) | A 预览删除，B 新增 300 分退款并同步，A 确认应被拒。再次同步，两端均保留原账单和退款。 |

直接写入测试库用于控制修订号，双端场景使用独立数据库和模拟同步服务。进程中断场景只终止由测试启动的子进程。

## 中断与恢复

在 app 目录执行。强杀场景只终止测试创建的子进程。SQLite 空间限制仅作用于临时库。

```sh
flutter test --no-pub --reporter expanded --concurrency=1 scenarios/capture_fault_test.dart scenarios/capture_undo_test.dart scenarios/sync_test.dart scenarios/backup_test.dart scenarios/recovery_test.dart scenarios/restart_test.dart scenarios/resume_test.dart scenarios/kill_test.dart
flutter test --no-pub --reporter expanded test/idempotent_entry_test.dart test/media_integrity_test.dart test/read_failure_test.dart test/draft_unsaved_test.dart test/thumbnail_upgrade_test.dart test/ai_pending_review_test.dart test/image_repair_test.dart test/sync_v7_test.dart
```

| 检查入口 | 注入与复核 |
| --- | --- |
| [进程中断](kill_test.dart)、[空间不足](recovery_test.dart) | 在指定事务阶段终止测试子进程并重开磁盘账本，检查退款、批量操作和升级。用 SQLite 页数上限模拟写满，验证账单、同步队列一起回滚并可再次写入。 |
| [草稿图片](../test/idempotent_entry_test.dart)、[核对表单](../test/read_failure_test.dart) | 并发追加不同图片，核对编号和重启后的文件内容。第二张图缺失时核对旧图和清单，检查重试。构造未完成复制目录及半截临时清单，验证重启只读已提交版本。 |
| [缩略图检查](../test/media_integrity_test.dart) | 模拟空文件、截断的 PNG 和大于 64 KiB 的 JPEG 尾标记缺失，核对补图结果和原图摘要。 |
| [升级与上传](../test/thumbnail_upgrade_test.dart) | 在图片更新后阻断待上传清单写入，解除故障后重新运行升级，核对模拟服务端收到 720 像素宽图片。上传时再加入第二张图，检查下一轮可续传。 |

## 写入失败与重试

[保存与回滚测试](../test/save_atomic_test.dart)纳入默认 Flutter 测试。使用独立内存库、虚构账单和演示图片。在 app 目录定向运行以下检查。

```sh
flutter test --no-pub test/save_atomic_test.dart test/budget_savings_test.dart test/over_review_test.dart test/ai_config_actions_test.dart test/read_failure_test.dart scenarios/shared_data_test.dart scenarios/accounting_test.dart scenarios/operations_test.dart scenarios/collection_switch_test.dart
```

| 注入条件 | 验收结果 |
| --- | --- |
| 同一目标余额 100 元，两次并发取 60 元 | 只成功一笔，剩 40 元，版本只增加一次。弹窗打开后余额变化时可按新限额修改再提交。 |
| [G01 两台设备离线取款](shared_data_test.dart) | 各端本地余额都够用时允许分别取款。合并后保留全部流水，实际余额为负时提示核对。[透支回归](../test/over_review_test.dart)另检查界面、助手和纠正流程。 |
| SQLite 触发器中止附件插入、目标更新、流水插入或软删除 | 失败后核对旧记录、输入与附件。移除触发器后直接重试，核对金额、记录数和关联对象。 |
| 保存物品时延迟账本读取 | 连点保存与返回只写一次。事务开始前卸载旧页面并换用另一套容器，延迟结束后两库都没有新增物品。 |
| 账单提交后来源通知或原图处理回调抛错 | 账单仅一笔，页面退出，提示已保存及后续处理异常。 |

## 界面读取失败专项

[界面读取回归](../test/experience_review_test.dart)已纳入默认 Flutter 测试。可在 app 目录执行 `flutter test --no-pub test/experience_review_test.dart`。UX01、UX05 检查切月、快速返回、慢查询和上期对比，UX02–04 检查存钱、周期及物品列表。每项都有正常与故障对照，验证读取失败时的提示和重试结果。另测周期规则从成功到失败再恢复的连续变化。

| 回归入口 | 故障注入与验收 |
| --- | --- |
| [跨页面故障回归](../test/read_failure_test.dart) | 模拟列表、详情和汇总读取失败，重试成功后才显示空状态。延迟年度预算，确认月度结果已隐藏。 |
| [编辑与记账](../test/read_failure_test.dart) | 让原记录连续读取失败，确认无法提交空表单。分别中断四类选项，另在输入标题后中断标签流，确认重试后标题保留。 |
| [首页](../test/home_ux_test.dart) | 月账单失败时隐藏汇总并允许重试。切月等待时标明上次结果。预算读取失败时不显示「没设预算」，标签流中断和重试后保持原筛选金额。 |
| [账户与标签范围](../test/collection_switch_test.dart) | 在账户页延迟新范围账单，检查更新提示、隐藏支出和旧卡片不可点击。更换账户后立即清除旧卡片。 |

在 `app` 目录复跑两轮界面检查。

```sh
flutter test --no-pub test/experience_review_test.dart test/read_failure_test.dart test/home_ux_test.dart test/collection_switch_test.dart
```

## 第四轮新增场景

| 文件 | 场景与检查目标 |
| --- | --- |
| [operations_test.dart](operations_test.dart) | F01–F05 检查导入并发、跨日查重、事务回滚、附件失败及选择保持。B01–B03 验证撤销、批量回滚和大 ID 列表。C01–C02 核对账户迁移和恢复引用。I01 检查并发补货。P10 测量导入预览。 |
| [shared_data_test.dart](shared_data_test.dart) | I02 两端同时补货后核对流水、数量和成本。G01 核对两端离线取款合并后余额照实为负、流水都在，并能查出透支的目标和金额。 |
| [upgrade_test.dart](upgrade_test.dart) | M01 在临时库中模拟旧版缺少预算唯一索引，分别测试一条和两条同周期预算。仅复现该项升级条件。 |

## 解释结果

- S06 通过重建 Provider 容器和回放提交前的文件模拟中断，数据库保留。真机进程终止和文件系统行为需要另测。
- A02、Y12 除了支出不为负，还核对每台设备都查得出超额的准确金额，不能仅把负值显示成零。
- P10 包含工作区打开、脚本和查重，用 `flutter test --no-pub scenarios/operations_test.dart --plain-name P10` 单独运行。P01 和 P02 的性能比较请单独运行 `flutter test --no-pub --reporter expanded scenarios/scale_test.dart`。保持机器、模式、数据规模一致。指标不含网络耗时，点查询仅用作对照。
- 修复时在相同场景先复现再验证。将稳定通过的正确性用例纳入默认回归，更新本页和对应审查记录。避免跳过失败断言或把错误结果设为预期。

## 网盘中断与恢复

在 app 目录运行 `flutter test --no-pub test/cloud_backup_test.dart scenarios/backup_test.dart`。模拟快照截断、上传时快照消失、同秒改名失败后直传中断、取回原图后限速、旧版进度及网盘不返回文件大小。检查成功时间、旧快照、临时文件、重试上传次数及恢复金额。

macOS 自带 Apache 和 DAV 模块时，在仓库根目录执行 `python3 tools/test_webdav_local.py`。[本机脚本](../../tools/test_webdav_local.py)仅监听 127.0.0.1 的临时端口，使用独立空目录和虚构账单，覆盖跨日两次备份、旧版五笔与新版六笔分别恢复、最新一份的十二个图片文件核对。退出时关闭子进程并清理目录。这里没有测试公网、TLS、第三方网盘配额或真实账号。

在 app 目录执行 `flutter test --no-pub test/cloud_backup_page_test.dart test/cloud_backup_test.dart test/ledger_backup_test.dart test/restore_as_new_test.dart`。分别设置 `TZ=Asia/Shanghai` 和 `TZ=America/New_York` 复核本地时间。重点检查以下情形。

- 取消选择、最新快照截断和改选旧版。验证新账本笔数、原账本未变、临时 ZIP 清理与恢复后切换失败的提示。
- 等长损坏的本地原图、图标、空缩略图、网盘文件损坏，以及第二张原图下载返回 503。核对恢复字节及 GET 次数。
- ZIP 编码器在摘要校验后重新读取临时原图失败，或临时原图已被系统清理。检查半成品、缺图计数与重试。

## Android 资源与启动

P09 在 `app/android/` 执行 `./gradlew :app:testDebugUnitTest --tests "*ScreenshotBufferTest"`。模拟复制成功、返回空和抛出异常，验证缓冲区只关闭一次。JVM 测试不覆盖系统截图或真实位图峰值。P11 见[启动计时](../../docs/development.md#android-启动计时)。

## 缩略图与查重

在 app 目录运行 `flutter test --no-pub --concurrency=1 --reporter expanded scenarios/lookup_test.dart`。耗时用于同机比较，断言核对数据和查询次数。

- [P05](lookup_test.dart) 计时前生成一张完整的 720 × 720 PNG 并写入 1000 份，记录首次扫描及随后五次的中位数。删除其中三份，核对缺失路径，写回后再查应为空。未经过远端传输和图片解码。
- [P06](lookup_test.dart) 给同一分类和成员生成 1000 条同金额候选，核对时间顺序、名称、119 条强匹配以及最多三次查询。该次数只适用于这组数据。

## 第五轮新增场景

| 文件 | 检查与边界 |
|---|---|
| [capture_fault_test.dart](capture_fault_test.dart) | D01 正常暂存和阻止创建草稿目录后重建控制器。J01 模拟超时、连续重试、取消及迟到成功。J02 模拟两个提交交叠，检查取消旧任务时发给平台的提示。未经过原生快捷开关。 |
| [recovery_test.dart](recovery_test.dart) | S07 模拟三端离线新增、推送中断与乱序重连。D02 用 SQLite 页数上限触发写满并解除限制。P04 预热后计时五次，报告月列表中位数和一次存钱表通知后的额外发射次数。 |
| [families_test.go](../../server/families_test.go) | P07 在 server 目录运行下方命令。每个账本独立循环，每次推送十条再拉取，核对 UUID、数量和序号。ms/p95 是单次推拉的第 95 百分位延迟，pairs/s 为总吞吐，waits/pair 为平均连接等待次数。 |

```bash
go test -run '^$' -bench BenchmarkFamilies -benchtime=20x -count=2
LEDGER_HTTP_LOAD=1 go test -v -parallel 32 -run '^TestFamiliesHTTP$' -count=2
```

D01 目录受阻和 J02 保留正确行为断言。D02 使用内存库，不占满宿主机磁盘。第一条命令只测存储层。第二条在本机回环 HTTP 上分别并发运行 1、8、32 个家庭，每户 20 次推拉，交替使用单页和分页，核对每条记录与末页游标。计时排除建户、登录和初始拉取。wait_ms/pair 为数据库连接池累计等待时间除以推拉对数，包含分页请求。另用 `go test -run TestPushMixedBatchRollbackAndRetry` 注入游标写入失败，验证同批重复、过期和更新记录整体回滚与重试。两者均不含公网或手机渲染。

## 服务重开与重复推送

在 server 目录运行 `go test -count=1 -run '^TestFamilyRestartReplay$'`。每户最后一批推送已提交，客户端保留发送前的游标，关闭并重开同一目录的服务后重发。按 UUID、金额、设备、连续序号和游标核对增量与全量拉取。连续序号断言仅适用于这组全新增数据。默认 2 户、2 次重开。扩大到 32 户、8 次重开、每户 1000 批用下方命令。

```bash
LEDGER_HTTP_SOAK=1 go test -parallel 32 -count=1 -run '^TestFamilyRestartReplay$'
```

每次正常关闭后重建本机 HTTP 服务和数据库连接。模拟的是客户端没有记录确认，未模拟服务器断电。

## 第六轮新增场景

在 app 目录运行以下两组。保留正确行为断言，当前存在失败项。备份导入仅指手动 ZIP 覆盖恢复。

```bash
flutter test --no-pub --concurrency=1 --reporter expanded scenarios/integrity_test.dart scenarios/amount_ui_test.dart
flutter test --no-pub --reporter expanded scenarios/integrity_test.dart --plain-name P12
```

| 文件与编号 | 注入条件与检查 |
|---|---|
| [integrity_test.dart](integrity_test.dart) A06 | 最小正金额、64 位有符号整数分上限和三种越界输入，要求精确解析或拒绝。 |
| [amount_ui_test.dart](amount_ui_test.dart) A07 | 从预算页面输入越界金额，保存后检查数据库没有写入错误预算。 |
| D03 | 暂存进度回调抛错、插入账单触发中止、图标目录被同名文件占用。检查旧账、原图和暂存目录，打印新图是否已合并。 |
| D04、D05 | 分别截断和等长修改原图，再次导入正确字节核对摘要。等长损坏后导出再换库恢复，核对缺失和损坏计数。 |
| M02 | 由当前库模拟 v13 升级中断时缺少部分表和触发器，检查重开、标记清理、版本写入与 SQLite 完整性。 |
| L02 | 两本账存同相对路径的附件、草稿和备份。模拟首次删库失败，重启检查只清理目标账本。 |
| P12 | 12 本本地账循环激活 50 轮，逐轮断言只复用 12 个运行实例，打印累计不同实例数、抽样轮耗时及宿主测试进程 RSS。数值受虚拟机和垃圾回收影响，不能直接推断真机常驻内存。 |

## 第七轮新增场景

在 app 目录分别启动两个独立进程。以下命令适用于支持 TZ 的 macOS 或 Linux 环境。T01 输出当地一天的实际小时数，纽约应依次为 23 和 25，上海均为 24。若输出相同，不能判定已覆盖换时边界。

```bash
TZ=Asia/Shanghai flutter test --no-pub --concurrency=1 --reporter expanded scenarios/calendar_test.dart scenarios/resume_test.dart
TZ=America/New_York flutter test --no-pub --concurrency=1 --reporter expanded scenarios/calendar_test.dart scenarios/resume_test.dart
```

| 编号 | 检查条件 |
|---|---|
| [calendar_test.dart](calendar_test.dart) T01、T02、T03 | 当天 23:30 与次日 00:30 的归属、跨夏令时日均天数、无效日期和倒序区间。 |
| H01、H02 | 闰日账单次月退款，对照统计、搜索、CSV 净额和助手汇总。模拟成员软删除后仍保留历史账单引用，核对分摊合计。 |
| Q01、E01 | 超长数字搜索、CSV 引号与换行、普通与超大金额精确到分。 |
| R01、R02 | 三个并发任务补齐月末规则。第二期插入失败时核验事务回滚、写入标志清理和显式重试。 |
| [resume_test.dart](resume_test.dart) R03 | 在临时本地库阻止启动补账，解除故障后用 LedgerScope 模拟同日切后台再恢复，检查自动重试，再显式补账对照。 |
| P13 | 365 和 3650 期日账均已生成后，重复调用五次取中位数，核对无新增账单。另删除闰日账单并软删相邻期次，验证只补闰日一次。 |

故障测试保留正确行为断言。两组运行有重叠，统计场景数时只计一次。助手测试在本地运行查询，不连接在线模型。

## 第八轮新增场景

在 app 目录运行。故障断言保留期望行为，已知异常会使测试命令返回非零。性能测试单独执行，避免与其他文件争用资源。

```bash
flutter test --no-pub --concurrency=1 --reporter expanded scenarios/reference_test.dart scenarios/collection_switch_test.dart
flutter test --no-pub --reporter expanded scenarios/reference_test.dart --plain-name P15
```

| 编号 | 检查条件 |
|---|---|
| [reference_test.dart](reference_test.dart) C03–C05 | 期初余额、期间结余、改名和停用，旧账名称两端有空白时的删除保护，转账类型在汇总、预算和 CSV 中的处理。 |
| K01–K03 | 分类迁移目标有无已有预算、恢复已删分类的旧账、子分类换父级后的预算归属。 |
| K04–K06 | 合并标签后再生成下一期账单、父子标签合并去重、同名账户和同级分类或标签并发创建。 |
| B04 | 分别移除附件和标签再删账单，将两次删除固定到相同持久化秒，撤销账单后检查独立移除项。 |
| U01 | 阻塞旧读取再写入，比较继续订阅和取消订阅时收到的序列。 |
| [collection_switch_test.dart](collection_switch_test.dart) U02 | 保留同一组件实例切换账户，延迟新数据流，分别检查加载中和加载完成后的旧明细。 |
| P14、P15 | 在 502 笔账单改名后注入周期规则更新失败，核对数据和同步队列整体回滚，重试检查每行版本、时间和队列。另做账户级联改名与查询计时，再固定结果仅一笔，增加同年其他账户记录。内存库预热一次后取五次中位数，不含界面绘制与网络同步。 |

## 第九轮新增场景

在 app 目录运行 [助手执行一致性测试](agent_consistency_test.dart)。使用内存数据库、模拟偏好设置、本地待确认卡片和 SQLite 触发器，不请求在线模型。故障断言未通过时返回非零。按编号可单独复跑。

```bash
flutter test --no-pub --reporter expanded scenarios/agent_consistency_test.dart
flutter test --no-pub --reporter expanded scenarios/agent_consistency_test.dart --plain-name X08
```

| 编号 | 复现条件与检查 |
|---|---|
| X01、X02、X11 | 预览前后新增退款、人工改账后提交旧预览、提高金额后新增退款再撤销。核对账单版本与净额。 |
| X03、X04、X09 | 助手操作后人工修改账单、报销、退款或预算，再尝试撤销。覆盖旧预算预览、撤销新建预算和恢复后再次删除。 |
| X05、X06、X10 | 全额退款混入批量报销、批量目标过期、第二笔写入中止、撤销时一笔已改、预览后目标账户被删。 |
| X07、X12、X13 | 不支持的预算周期、非整数分、1001 笔请求和非整数账单编号。无效参数只测试预览阶段。 |
| X08 | 同卡双次确认、完成或撤销日志写入失败、仅卡片未保存、卡片和完成日志均未保存、旧完成日志淘汰。重建控制器后再确认，检查退款笔数。 |
| P16、P17 | 比较 100 和 1000 笔的删除与修改预览。用同一份 1000 笔操作的撤销快照填充 201 条日志，核对保留范围，对比读取摘要和完整日志的耗时。各组预热一次后取五次中位数。 |

## 第十轮新增场景

在 app 目录运行 [进程中断场景](kill_test.dart)。账本是临时目录里的磁盘 SQLite 文件，回滚日志等连接参数与 App 一样取默认值。父测试会逐个启动子 `flutter test`（[kill_child.dart](kill_child.dart)，文件名不带 `_test`，不会单独运行），子进程由 TEMP 触发器停在指定 SQL 上后只杀掉自己，父测试重开同一个文件检查。整组约 1 分钟，首次编译或机器繁忙时约 2 到 3 分钟。需要 macOS 或 Linux。当前故障断言会返回非零。

```bash
flutter test --no-pub --concurrency=1 --reporter expanded scenarios/kill_test.dart
flutter test --no-pub --reporter expanded scenarios/kill_test.dart --plain-name Z01
```

| 编号 | 复现条件与检查 |
|---|---|
| Z00 | 不杀进程的对照。确认、撤销、批量改分类和报销、新建、删除、改标签都在子进程里正常写完。 |
| Z01 | 助手确认退款时，在卡片记为执行中之前、退款插入前、插入语句提交前、日志标完成前、卡片保存前被杀。重建控制器后核对退款笔数、卡片与日志，卡片仍可确认就再确认一次。 |
| Z02 | 撤销退款时在事务提交前、日志标为已撤销前、卡片保存前被杀。 |
| Z03 | 批量改分类、报销写到第二笔时被杀，以及账单写完而日志未完成时被杀。整批全改或全不改，核对待推送队列与版本号。 |
| Z04 | 仓储直接新建带标签账单、删除带退款和图片的账单、改标签时中途被杀，所有表与待推送队列应原样。 |
| Z05 | 两个独立连接交错读可退金额再写退款，合计不超过实付。当前 App 只有一个 Dart 引擎、每本账一个连接，此项是防御性检查。 |
| Z06 | 每次重开后执行 `PRAGMA integrity_check` 与 `foreign_key_check`，并入上述各项，没有单独用例。 |
| Z07 | v2 旧库升级到回填账户时被杀。版本号、表结构、账单原样，重开后升到最新。 |

这组只模拟进程被杀，不模拟断电、系统缓存丢失或安卓上的文件系统行为。

## 性能复测

按原数据规模复跑 P01、P02、P04、P10、P15、P16、Y19。P01 使用生产路径的单图引用查询，保留全量枚举用于查找缺图。Y19 使用生产分批保存逻辑，并计入结束时的写入。累计字节是每次保存后的文件大小之和，不等于磁盘物理写入量。

```bash
TZ=Asia/Shanghai flutter test --no-pub --concurrency=1 --reporter expanded scenarios --name 'P01|P02|P04|P10|P15|P16|Y19'
```

## 第 21–30 轮增量验证

[连续操作](continuity_test.dart)覆盖存钱撤销、旧图清点、直连重放、逻辑引用、随机账务模型和截断备份恢复。[截图撤销](capture_undo_test.dart)覆盖手工编辑与事务失败。每个时区 13 项。V21 删除目标分支、V25 已编辑分支和 V29 已修复并加入默认回归。V25 同时要求返回明确的冲突提示并保留编辑。目录测试已包含这两个文件。默认回归还检查重复确认只有一份撤销凭据，并发撤销收到相同的事务结果，重试后原截图仍可用。

```bash
TZ=Asia/Shanghai flutter test --no-pub --concurrency=1 --reporter expanded scenarios/continuity_test.dart scenarios/capture_undo_test.dart
TZ=America/New_York flutter test --no-pub --concurrency=1 --reporter expanded scenarios/continuity_test.dart scenarios/capture_undo_test.dart
TZ=Asia/Shanghai flutter test --no-pub --reporter expanded scenarios/decade_benchmark.dart
```

[十年规模基准](decade_benchmark.dart)单独运行，使用临时磁盘库，最大一百万笔。主库约 252 MB，另需日志和临时空间。输出重开首查、后五次中位数、主库字节和进程 RSS。只核对金额，不设时间门槛。
