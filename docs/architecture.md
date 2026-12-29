# 架构与数据模型

> 想先看懂整体流程，请读[工作流程图解](how-it-works.md)。

## 1. 总览

```text
Android App（Flutter）
  ├─ 本地 SQLite（Drift）：ledgers / members / accounts / categories / tags / bills / ...
  ├─ 本地图片目录 + 内容寻址缩略图
  ├─ 本机手账：每本账私有目录下的 time_journal/，按账本 UUID 隔离，每月一个 JSON，选中的照片另存副本
  ├─ 多账本：一本账一个数据库和图片目录，登记在 app_registry；各自选同步方式
  ├─ 备份：本地 ZIP 导出与恢复，或加密后上传 WebDAV（可选）
  ├─ 服务器同步：outbox / sync_meta / tombstones → HTTP /v1/sync/*
  ├─ 设备直连：row_versions / conflict_history → WebRTC 数据通道（只直连，不中转）
  └─ AI：本地 OCR → 脱敏并拼提示词 → 服务器转发（账号或试用），或直连自己的 OpenAI 兼容渠道 → 检查结果

自托管服务端（Go，ledgerd）
  ├─ SQLite：users / devices / ledgers / ledger_members / ledger_invites / records / ledger_blobs
  ├─ blobs/：按 sha256 分目录存原图与缩略图
  ├─ 同步接口：/v1/sync/push, /v1/sync/pull, /v1/blobs/*
  └─ AI 接口（可选）：/v1/ai/complete（转发）、/v1/trial/complete（试用）、/v1/ai/ocr（图片识字）；其余 /v1/ai/* 只供旧版 App 使用

发现服务（Go，signald，可选）
  └─ 设备直连跨网络时用：在线状态、交换连接信息、STUN；没有数据库，不经手账单和图片
```

## 2. 本地优先

- 所有记账操作先写手机本地 SQLite，离线也能用。
- 每张需要同步的表带 `uuid / created_at / updated_at / device_id / rev / deleted_at`。
- SQLite 触发器把写入行加入 `sync_outbox`，删除或墓碑进入 `sync_tombstones`。
- 同步时上传记录的 `data` 使用 uuid 表示外键，避免两台设备的自增 id 冲突。
- 本地库的建库和升级整个在一个事务里，版本号一起提交：中途失败或被杀会退回原样，下次重来。每一步仍可重复执行，用来救回旧版本升到一半的库。升级时同一周期有多条有效预算的，留 uuid 小的一条，其余软删除并同步出去。

## 3. 服务器同步流程

1. 客户端登录获得 token（服务端只存 token 哈希）。
2. Push：按表依赖顺序上传 outbox；服务端对同一记录依次比较 `updated_at`、`device_id`、`rev`，较大者优先。
3. Pull：按账本内递增 `seq` 增量拉取；客户端应用到本地 SQLite。
4. 图片：附件元数据作为同步记录；内容通过 sha256 寻址，缺失时从 `/v1/blobs/<sha>` 下载；上传时按当前账本关联访问权限。
5. 详细字段和接口见 [sync-protocol.md](sync-protocol.md)。

设备直连通过 [p2p](../app/lib/p2p/) 交换版本和记录，独立于上述 HTTP 流程。网盘备份由 [cloud_backup](../app/lib/data/cloud_backup/) 实现，恢复步骤见[备份与恢复](backup-restore.md)。

### Android 同机交接

旧包过渡版在常规账本和同步服务启动前进入交接页。[快照](../app/lib/data/backup/handoff_snapshot.dart)逐本保存业务表、删除历史、草稿、媒体和允许迁移的同步信息。[旧端交接记录](../app/android/app/src/main/kotlin/cn/rexding/tuantuan/HandoffJournal.kt)保存会话、摘要和移交决定。旧端可在准备阶段取消，提交后只允许原目标安装实例继续。

[新版登记](../app/lib/data/ledgers/handoff_registration.dart)先写入不可见的暂存库，关闭重开并核验，取得旧端决定后在登记库事务里整批公开。提交回执丢失时按同一会话重试。仅本机账本恢复可写，归档保持只读。其余账本以 `handoff` 状态等待[服务器核对](sync-protocol.md#同机交接后的首次同步)或直连重新配对。重启补登记与正常解锁都要求 `handoff_verified=1` 且不存在 `handoff_pending`。手选旧格式文件仅能导入本机副本。

## 4. 服务端数据表

| 表 | 作用 |
|---|---|
| `users` | 账号、密码哈希（argon2id）、当前账本、成员 uuid |
| `devices` | 设备 token 哈希、设备名、最后在线时间 |
| `ledgers` | 账本元数据与当前最大同步序号 `max_seq` |
| `ledger_members` | 用户与账本的成员关系 |
| `ledger_invites` | 加入账本的邀请码 |
| `records` | 每个账本的同步记录 `(ledger_id, uuid)` |
| `ledger_blobs` | 每个账本引用的 blob sha256（访问控制） |
| `pending_blob_deletions` | 注销后待清理的独享图片摘要，v10 起与账号删除同事务登记 |
| `ledger_past_members` | 退出后重新加入时复用成员身份 |
| `register_invites` | 注册邀请码，与账本邀请码分开 |
| `ai_usage` / `trial_devices` | AI 用量和试用设备记录 |
| `server_meta` | 服务端元数据 |
| `schema_migrations` | 服务端数据库迁移版本 |

## 5. 客户端 AI 数据

- `ai_profiles` / `ai_rules` / `ai_memories` 随账本同步（个人规则按 owner 过滤，`scope=ledger` 两人共用）；规则的分类/标签/账户同时存名称与稳定 UUID，改名后按 UUID 解析最新名称。
- `ai_rule_versions` / `ai_action_logs` 只存在本机。
- 识别偏好和规则由 App 写进提示词，服务端只转发，不保存。
- 本地 OCR 直接在手机识别文字；整批无文字和识别报错走不同分支，是否上传图片取决于渠道，详见[截图识别](ai-import.md#截图识别)。

## 6. 选型说明

- 服务端默认 SQLite（WAL，单进程串行写）适合家庭规模自托管；数据量/并发增长后可抽象到 PostgreSQL（后续）。
- 图片不存数据库，使用内容寻址文件；后续可扩展 S3/R2/MinIO 等对象存储实现。
- 当前同步是行级 LWW（last-write-wins），已知限制见 [known-limitations.md](known-limitations.md)。
