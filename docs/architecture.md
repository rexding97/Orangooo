# 架构与数据模型

> 想先看懂整体流程，请读[工作流程图解](how-it-works.md)。

## 1. 总览

```text
Android App（Flutter）
  ├─ 本地 SQLite（Drift）：ledgers / members / accounts / categories / tags / bills / ...
  ├─ 本地图片目录 + 内容寻址缩略图
  ├─ 多账本：一本账一个数据库和图片目录，登记在 app_registry；各自选同步方式
  ├─ 服务器同步：outbox / sync_meta / tombstones → HTTP /v1/sync/*
  ├─ 设备直连：row_versions / conflict_history → WebRTC 数据通道（只直连，不中转）
  └─ AI：本地 OCR → 脱敏并拼提示词 → 家庭服务器转发，或直连自己的 OpenAI 兼容渠道 → 检查结果

自托管服务端（Go，ledgerd）
  ├─ SQLite：users / devices / ledgers / ledger_members / ledger_invites / records / ledger_blobs
  ├─ blobs/：按 sha256 分目录存原图与缩略图
  ├─ 同步接口：/v1/sync/push, /v1/sync/pull, /v1/blobs/*
  └─ AI 接口（可选）：/v1/ai/complete（转发） /v1/ai/ocr（手机认不出文字时）；其余 /v1/ai/* 只供旧版 App 使用

发现服务（Go，signald，可选）
  └─ 设备直连跨网络时用：在线状态、交换连接信息、STUN；没有数据库，不经手账单和图片
```

## 2. 本地优先

- 所有记账操作先写手机本地 SQLite，离线也能用。
- 每张需要同步的表带 `uuid / created_at / updated_at / device_id / rev / deleted_at`。
- SQLite 触发器把写入行加入 `sync_outbox`，删除或墓碑进入 `sync_tombstones`。
- 同步时上传记录的 `data` 使用 uuid 表示外键，避免两台设备的自增 id 冲突。

## 3. 同步流程

1. 客户端登录获得 token（服务端只存 token 哈希）。
2. Push：按表依赖顺序上传 outbox；服务端对同一记录按 `rev / updated_at` 接受或拒绝。
3. Pull：按服务端全局递增 `seq` 增量拉取；客户端应用到本地 SQLite。
4. 图片：附件元数据作为同步记录；内容通过 sha256 寻址，缺失时从 `/v1/blobs/<sha>` 下载；上传时按当前账本关联访问权限。
5. 详细字段和接口见 [sync-protocol.md](sync-protocol.md)。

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
| `schema_migrations` | 服务端数据库迁移版本 |

## 5. 客户端 AI 数据

- `ai_profiles` / `ai_rules` / `ai_memories` 随账本同步（个人规则按 owner 过滤，`scope=ledger` 两人共用）；规则的分类/标签/账户同时存名称与稳定 UUID，改名后按 UUID 解析最新名称。
- `ai_rule_versions` / `ai_action_logs` 只存在本机。
- 识别偏好和规则由 App 写进提示词，服务端只转发，不保存。
- 本地 OCR 直接在手机识别文字；正常情况下服务器只收到脱敏后的文字；本地认不出文字时，图片会临时上传到你自己的服务器识别，用完即删。自己的 AI 渠道由客户端直连。

## 6. 选型说明

- 服务端默认 SQLite（WAL，单进程串行写）适合家庭规模自托管；数据量/并发增长后可抽象到 PostgreSQL（后续）。
- 图片不存数据库，使用内容寻址文件；后续可扩展 S3/R2/MinIO 等对象存储实现。
- 当前同步是行级 LWW（last-write-wins），已知限制见 [known-limitations.md](known-limitations.md)。
