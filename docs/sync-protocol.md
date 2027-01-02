# 橙团记账：家庭共享同步协议 v1

> 本文是服务端（`server/`）和 App（`app/`）的**共同契约**。两端各自实现，接口以本文为准；
> 协议变更请先修改本文并在 PR 中说明。

## 0. 目标与非目标

- 目标：两台手机共用一个账本；离线照常记账，联网后自动双向同步；图片也同步。
- 非目标（v1 协议不含）：注册/找回密码、实时推送、字段级合并、端到端加密。

## 1. 部署约定

| 项 | 值 |
|---|---|
| 服务端 | Go 单二进制 `ledgerd`，源码 `server/`，SQLite 用纯 Go 驱动 `modernc.org/sqlite`（不要 cgo） |
| 监听 | 默认 `127.0.0.1:50009`，可通过 `--addr` 或 `LEDGERD_ADDR` 修改；公网请经 HTTPS 反向代理（Caddy/Nginx/Traefik） |
| 程序 | `ledgerd`（Docker 镜像或手动构建），日志输出到 stderr，由容器/systemd 收集 |
| 数据 | `--data`/`LEDGERD_DATA` 指定的数据目录：`ledger.db` + `blobs/<sha[0:2]>/<sha>`（原图）+ `blobs/<sha[0:2]>/<sha>.thumb`（缩略图） |
| 常驻 | 推荐 Docker Compose 或 systemd 管理，重启策略自定；自托管时请先备份数据目录 |
| 账号 | 可通过 `POST /v1/auth/register` 自助注册，或 CLI 创建：`ledgerd user add --username alice --display 我 --ledger home`，密码交互输入，argon2id 存储。`user add` 同时在该账本写入一条 `members` 记录（`data:{name: display, color_slot}`），把它的 uuid 存为 `users.member_uuid` |

## 2. 认证

- `POST /v1/auth/login` `{username, password, device_id, device_name}` → `200 {token, user:{uuid, username, display, member_uuid}, ledger:{uuid, name}}`
- token：32 字节随机数，base64url；服务端只存 sha256。每个设备一个 token，可 `ledgerd token revoke` 吊销。
- 之后所有请求带 `Authorization: Bearer <token>`；无效返回 `401 {error:"unauthorized"}`，App 回到登录页但**不清本地数据**。
- 同步和附件请求可用 `X-Ledger-Uuid` 指定账本。服务端校验成员关系并回显账本 UUID。仅在未带该头时使用账号当前激活的账本。详见[多账本约定](accounts-ledger.md)。

## 3. 同步模型

### 3.1 记录（record）

服务端**不理解业务字段**，只存通用记录：

```json
{
  "table": "bills",
  "uuid": "6f1c…",
  "rev": 3,
  "updated_at": "2026-12-18T12:00:00.000Z",
  "device_id": "a1b2…",
  "deleted_at": null,
  "data": { "...业务字段，见 3.2..." }
}
```

- `table` 白名单：`ledgers, members, categories, tags, bills, bill_tags, refunds, attachments, recurring_rules`（v4 新增最后一个）。
- 时间一律 UTC ISO-8601 毫秒。
- 删除 = 墓碑：`deleted_at` 非空，`data` 可为空对象。**任何删除都必须产生墓碑**，包括目前代码里的硬删除（见 4.2）。

### 3.2 外键一律用 uuid

本地表用自增整数 id 互相引用，两台手机的整数 id 会撞，所以**上传时把整数外键换成对方记录的 uuid，下载时再换回本地 id**。字段名约定加 `_uuid` 后缀：

| 表 | data 中的引用字段 |
|---|---|
| members / categories / tags / bills | `ledger_uuid`（统一填服务端返回的账本 uuid） |
| categories | `parent_uuid`（一级为 null） |
| bills | `category_uuid`, `member_uuid` |
| bill_tags | `bill_uuid`, `tag_uuid` |
| refunds | `bill_uuid` |
| attachments | `owner_type`（bill/refund）, `owner_uuid` |
| tags（v4） | `parent_uuid`（一级为 null） |
| bills（v4） | `recurring_rule_uuid`；另有普通字段 `reimburse_status`(none/pending/done)、`reimbursed_amount`、`reimbursed_at`、`reimburse_note`、`recurring_occurrence` |
| recurring_rules（v4） | `ledger_uuid`, `category_uuid`, `member_uuid`；`tag_uuids` 本身就是 uuid 数组，原样传 |

其他字段原样用 snake_case（`amount`、`occurred_at`、`sort_key`、`icon_type`…）。`id`、`originalPath`、`thumbPath` 是本地字段，**不上传**（文件靠 sha256 定位）。

自定义分类图标：`icon_type=custom` 时 `icon_ref` 只传 sha256，文件走 blob 接口。

### 3.3 推送

`POST /v1/sync/push` `{device_id, records:[record…]}`（每批 ≤ 500 条）

服务端逐条处理，规则 **记录级 LWW**：
- 服务端没有该 uuid → 接受。
- 有 → 比较 `(updated_at, device_id)` 字典序，新的赢；两者都相等时 `rev` 更大的赢（时间只到秒，同一秒里可能改两次）；其余视为重复，幂等接受。
- 输了的记录不报错，在响应 `rejected` 里返回服务端当前版本，客户端用它覆盖本地。
- 客户端只让「推送之后没再改过」的记录出队；推送期间又改过的留到下一轮，也不让收到的旧版本盖掉。

响应：`200 {accepted:[uuid…], rejected:[record…], server_seq: 1234}`

每条被接受的记录分配一个账本内单调递增的 `seq`。

### 3.4 拉取

`GET /v1/sync/pull?since=<seq>&limit=500` → `200 {records:[record+seq…], next_since, has_more, epoch}`

- 按 seq 升序返回 `seq > since` 的记录，**包括本设备自己推上去的**（客户端按 uuid 幂等覆盖即可）。
- 客户端持久化 `next_since`（和还缺依赖的暂存记录在同一个事务里）；`has_more=true` 就继续拉。
- `epoch` 是服务端数据库的代号，`ledgerd restore` 之后会换。客户端发现它变了，就从 `since=0` 重拉，并把本机全部记录重新排队推送（新旧仍按上面的规则裁决）。手工拷贝数据库文件不会换代号，恢复请用 `ledgerd restore`。
- 撞上唯一约束（同一分类同一周期的预算、同一规则同一期的账单）时，留 `uuid` 小的那条，另一条当作删除推上去，和设备直连一致。
- 客户端应用顺序：先按表依赖排序再落库：ledgers → members → categories（先一级后二级）→ tags → bills → bill_tags → refunds → attachments。引用的 uuid 本地还不存在时，把该记录暂存、本批结束再试一次。

### 3.5 一次完整同步

`push 全部待推送` → `pull 直到 has_more=false` → `下载缺失的缩略图`。触发时机：App 回到前台、保存/删除后 3 秒防抖、下拉刷新、每 15 分钟（前台时）。同一时刻只跑一个同步。

### 同机交接后的首次同步

同机交接本身仅在 Android 本地进行。迁入的服务器账本保持只读，用户在原服务器登录原账号并主动点「核对并恢复同步」后，客户端才使用下列接口。两个请求均要求登录令牌和显式的 `X-Ledger-Uuid`。旧客户端继续使用普通拉取和推送。

| 请求 | 约定 |
| --- | --- |
| `GET /v1/sync/handoff/pull?since=N` | 从保存的非负游标开始。返回 `records`、`next_since`、`has_more` 和同一事务读取的 `user_uuid`、`member_uuid`、`ledger_uuid`、`epoch`、`max_seq`。最后五项共同构成核对范围。游标大于该账本最大序号时拒绝。 |
| `POST /v1/sync/handoff/push` | 在普通请求的 `device_id`、`records` 外增加 `scope` 对象，含上述五项。每批最多 500 条，记录保留旧操作的 `device_id`。每批在写事务中复查范围、版本和同版本内容，范围变化或冲突时该批回滚并返回 409（`handoff_scope_changed` 或 `handoff_conflict`）。成功沿用普通推送回执。 |

客户端先从保存的游标分页读取增量，再与历史待发修改逐条裁决：

1. 同一 UUID 两边都改过时，沿用普通同步的 LWW 次序（`updated_at`、`device_id`、`rev`）。本机较新的继续推送。落败且内容不同的本机记录写入本机 `conflict_history`，可在「冲突记录」里换回。仅 `created_at` 不同不算冲突。
2. 检查图片补传，再按每批回执更新预期最大序号。
3. 从最新序号拉取空页确认后，在一个本地事务里清理已确认队列、留档落败内容、应用增量、裁决重复的预算和周期账单，并保存进度。裁决产生的修改由随后的普通同步送出。

推送返回 `handoff_conflict` 说明服务器有更新的一版，但序号早于本机游标。客户端把游标退回 0，全部重新拉取并裁决一次。再次冲突时停止，等用户重试。

`epoch` 改变或 `max_seq` 小于本机游标，说明服务器从备份恢复过。客户端先提示用户，确认后换用新的 `epoch`，把本机记录全部排入待发，从 0 核对。历史上已缺少的原图不会挡住这次核对。

中断时先前成功的批次可能已到服务器，重试时逐条核对，避免重复入账。旧服务端不支持接口、账号或成员变化、记录类型不符时，保留待发内容和只读状态，不自动切换到普通推送。用户可以主动把账本改成仅本机：客户端换用新的账本编号，清除登录、直连和交接信息，不通知服务器。

实现见[服务端](../server/handoff.go)和[客户端](../app/lib/sync/sync_handoff.dart)，验收见[故障模拟](../app/scenarios/README.md#android-跨包迁移)。

### 3.6 v4：周期记账去重

两台手机都会按规则生成到期账单。生成的账单 uuid 必须是确定性的：
`uuid = UUIDv5(namespace=6ba7b811-9dad-11d1-80b4-00c04fd430c8, name = "<rule.uuid>|<yyyy-MM-dd>")`。
两边算出同一个 uuid，同步时按 LWW 合成一笔。生成前先查这个 uuid 是否已存在（**包括已软删除的**），存在就跳过——用户删掉的某一期不能被另一台手机"复活"。

### 3.7 v5：资产账户 `accounts`

- 新表 `accounts`（服务端白名单已加入），`data` 字段：`ledger_uuid`、`name`、`kind`（`wechat|alipay|debit|credit|cash|other`）、`note`、`member_uuid`（null=共用）、`initial_balance`（分，可负）、`color_slot`、`sort`、`archived`。
- `bills` / `recurring_rules` 新增 `account_uuid`（可为 null），`account` 文本继续保留为账户名快照，**改名账户时客户端要同步更新关联账单的 `account` 文本**。
- 预置账户和从老 `account` 文本迁移出的账户，uuid = `UUIDv5(6ba7b811-9dad-11d1-80b4-00c04fd430c8, "account|<名称>")`，两台手机各自迁移得到同一条记录。用户新建的账户用随机 uuid v4。
- 解码账单时：`account_uuid` 能找到就用；没有（老客户端）则按 `account` 名称在本账本里匹配。

### 3.8 v6：账单标题 `title`

- `bills` 与 `recurring_rules`（模板）新增可选文本字段 `title`（默认空串）。记录的 `data.title` 随同步上传/下发；老客户端发来的记录没有该字段时按空串处理。
- 显示规则：`title` 非空时用它作为标题，否则用分类名（没有分类时用「支出 / 收入 / 转账」）。`merchant` 仍照常保存，只在账单详情里作为「商户」显示，不再作为标题。
- 周期规则生成的账单继承规则模板的 `title`。
- AI 识别的草稿与保存的账单也带 `title`（简短标题，规则见 `docs/ai-import.md`）；`context.hints` 同时带上最近账单的 `title`。

### 3.9 v7：优惠、预算、存钱计划、物品管理

- `bills` 新增两个整数字段：`original_amount`（优惠前原价，分，0=没有优惠）、`discount_amount`（优惠金额，分）。`amount` 仍是优惠后的**实付**金额；`original_amount = amount + discount_amount`（没有优惠时两个都为 0）。老记录缺字段按 0 处理。
- 新表（服务端白名单已加入，均带 `ledger_uuid`）：
  - `budgets`：`category_uuid`（null=总预算）、`period`（`monthly|yearly`）、`amount`（分）、`name`、`color_slot`、`sort`。
  - `savings_goals`：`name`、`target_amount`（分）、`deadline`（ISO 或 null）、`note`、`color_slot`、`sort`、`archived`。
  - `savings_entries`：`goal_uuid`、`amount`（分，存入为正/取出为负）、`occurred_at`、`note`。
  - `item_types`：`name`、`sort`。默认类型（纸尿裤/衣服/婴儿纸/奶瓶/化妆品/其他）uuid = `UUIDv5(6ba7b811-9dad-11d1-80b4-00c04fd430c8, "item_type|<名称>")`，两台手机各自补齐也会合并。注意 `created_at/updated_at` 必须是秒（不是毫秒），客户端同步编码也会兜底把毫秒折算成秒。
  - `items`：`type_uuid`（null=未分类）、`name`、`brand`、`spec`、`unit`、`quantity`（当前库存）、`total_cost`（累计花费，分）、`purchased_at`、`channel`、`location`、`expiry_at`、`tracking_mode`（`count|days`）、`used_count`、`target_cost`（分，0=未设置）、`color_slot`、`sort`、`archived`。
  - `item_logs`：`item_uuid`、`kind`（`create|buy|use|adjust`）、`delta_quantity`、`amount`（分）、`unit_price`（分）、`note`、`occurred_at`。
  - 物品的库存和花费是整行后写者赢，流水两边都保留，所以客户端应用远端记录后按流水重算（服务器同步和设备直连同一套）。重算不改 `rev`、`updated_at`、`device_id`，也不再推送。没有 `create` 流水的物品不动。
    - `quantity`、`used_count` 按有效流水重算。
    - `total_cost` 和有效流水 `amount` 之和不一致时，只有差额能由其他设备的流水解释才改成流水之和：以行的 `device_id` 以外的流水为候选（最近 16 条，不含 `create`），有效的取正、删掉的取负，凑某几条之和。否则视为手动改过的花费，保持原值。旧版手动改花费不留流水，若手动值恰好等于少算其他设备某几笔，会被改成流水之和。
    - 手动改花费会写一条 `adjust` 流水，`amount` 是新花费与原流水之和的差，可为负。
    - 为此客户端收到本机没有的已删除 `item_logs`（带 `item_uuid`）时按软删除行保存；物品还没拉到就先暂存，一轮结束仍没有物品则丢弃。直连里两版只有花费不同不记冲突。
- 客户端应用顺序：…… → budgets / savings_goals → savings_entries / item_types → items → item_logs → bills → …（引用的父记录不存在时延迟重试）。
- 标签方案导入：`ledgerd tag import-preset --username U --dir <预设目录> [--dry-run]`，按「父级 + 名字」合并写入 `tags`，可重复执行。预设文件需自行准备（格式见 `server/tag_import.go` 的 `tagPreset`：`{"groups":[{"name":"购物","children":[{"name":"淘宝","emoji":"🛒"}]}]}`，`emoji` 可选），仓库不附带。已有标签不会重复创建；预设带 `emoji` 且该标签还没有表情时会补上（rev+1），用户自己设过的表情不覆盖。标签在 App 里显示为彩色胶囊，名字前后自动带表情（映射在 `app/lib/core/utils/tag_style.dart`，自建标签按父级/关键字/稳定哈希兜底）。

### 3.10 v8：标签自定义表情 `emoji`

- `tags` 新增文本字段 `emoji`（默认空串）。为空时客户端按名字/父级/关键字自动匹配默认表情；用户可在标签重命名 / 新建时选择或输入表情，写入 `data.emoji` 随同步上传/下发，另一台手机同步后也会显示同一个表情。
- 老客户端没有 `emoji` 字段时按空串处理；服务端白名单不需要改动（`tags` 已在白名单里，字段透传）。

### 3.10.1 v9 扩展：图片附件支持物品与存钱目标

- `attachments.data.owner_type` 新增 `item`（对应 `items` 表）和 `savingsGoal`（对应 `savings_goals` 表）；`owner_uuid` 填对应记录 uuid。客户端同步解码兼容 `savings_goal`。物品详情和存钱目标卡片直接读这些附件展示缩略图/大图。

### 3.11 v9：标签自定义颜色 `color`

- `tags` 再新增文本字段 `color`（`#RRGGBB`，默认空串 = 按名字自动配色）。标签管理里新建/重命名/「换颜色」可自定义颜色或选预设色块，写入 `data.color` 随同步透传；老客户端没有该字段按空串处理。

### 3.12 v15：时光记录 `moments`

- 新表 `moments`（服务端白名单已加入）：`ledger_uuid`、`member_uuid`（谁记的，可为 null）、`occurred_at`、`kind`（见下一条）、`title`、`body`、`mood`、`source`、`extra_json`（JSON 对象的文本，默认 `{}`）。文本字段缺省为空串。
- `kind` 区分同一张表里的四类记录，客户端只显示认识的类型，不认识的不显示：
  - `note`：时间线上的一条时光。
  - `collect`：一条收藏，字段含义相同，不出现在时间线里。
  - `event`：一件事，`title` 是名字。
  - `link`：「某笔账单或某条时光属于某件事」的一条关联，`extra_json` 为 `{"event": 事的 uuid, "bill": 账单 uuid}` 或 `{"event": …, "moment": 时光 uuid}`，其余文本字段为空。它的 uuid 是 `UUIDv5(0b1f6f0e-6f0f-5e86-9d5a-6f2a3d0c7e11, "<事的 uuid>|bill 或 moment|<对方 uuid>")`，两台设备各自建立同一条关联会合并成一条；移出是软删除，再圈回来是把同一条恢复。指向的账单或时光已删除时，客户端读取时跳过。
- 四类记录共用一张表，读写时各走各的入口：
  - 同步、设备直连、备份、并入账本不看 `kind`，整张表照搬，不认识的类型原样带走。
  - 时间线、收藏、搜索、往年今日和「改一条、删一条时光」只碰 `note` 和 `collect`；一件事的列表和增删改只碰 `event` 和 `link`。拿一件事或关联的编号去改、删时光会被拒绝，反过来也一样。
  - 关联只在内容对得上时才算数：`extra_json` 要是对象，写明 `event`，并且 `bill` 和 `moment` 恰好有一个。对不上的照常保存和同步，读取时当它不存在。
  - 关联指向的必须是账单、`note` 或 `collect`。指向另一件事、另一条关联或不认识的类型时，读取时取不到内容；本机建立关联时也只圈现在还在的账单、时光和收藏，所以一件事里不会套着另一件事。
  - 账单和时光并入另一本账时 uuid 不变，关联里写的 uuid 不用改写就仍然对得上。
- `attachments.data.owner_type` 新增 `moment`，`owner_uuid` 填时光记录的 uuid。客户端应用顺序里 `moments` 排在 `attachments` 之前。
- 删除时光记录时，挂在它上面的图片一起软删除。账单和账单图片不受影响。
- 新旧版本混用：
  - 旧版客户端跳过不认识的表，挂在时光上的图片因为找不到主人，重试一轮后丢弃，不影响其他记录。升级到 v15 时客户端会清掉 `since_seq` 从头拉取一次，补上升级前别人记的时光。
  - 旧版服务端收到 `moments` 会以 `invalid_record` 退回整批。客户端这时把时光记录和挂在它上面的图片留在本机待推送队列里，其余记录照常推送，并提示服务器版本还不支持时光。服务端更新后下一轮同步自动补传。把仅本机或直连账本转成服务器账本时没有这一步，旧版服务端会让转换失败，需要先更新服务端。
  - 设备直连握手要求两边数据库版本相同，两台手机都升级后才能继续同步。
  - 同机交接的快照格式停在 v14，不含时光记录。交出方账本里有时光记录时拒绝导出。

### 3.13 v16：不计入收支 `excluded`、主从账单 `main_uuid`

- `bills.data` 新增两个字段，表没有变，服务端不用改（字段原样存取）：
  - `excluded`（布尔，缺省 `false`）：这笔不计入收支。账单照常保留、能搜到，客户端在支出、收入、预算、统计和按天小计里不算它。转账本来就不算收支，写入时一律存 `false`。
  - `main_uuid`（账单 uuid 或 null，缺省 null）：这笔是哪笔主账单的从账单。只有一层：主账单自己的 `main_uuid` 必须为空。
- `main_uuid` 故意不当作外键处理：
  - 指向的账单已删除、还没同步到，或者它自己也挂在别的账单下面时，客户端读取时当作没有关联，字段照常保留和同步。主账单恢复以后关联自动回来。
  - 应用记录时不要求主账单先到，也不因为主账单缺失而推迟或丢弃这条记录。
  - 指向自己的值不认：服务器同步收下时写成 null，设备直连直接拒收这条记录。
- 主账单和从账单都是各自独立的一笔，各自照常计入收支；关联只用来放在一起看和算合计。想让其中某一笔不算，用 `excluded`。
- 新旧版本混用：
  - 旧版客户端不认识这两个字段，收下时丢掉，显示和合计都按没标、没关联。旧版改过这笔账再推上来时，记录里没有这两个字段，其他设备按缺省值写入，标记和关联会丢（整条记录以后改的为准）。所以共用一本账的手机应当都升级。
  - 升级到 v16 时客户端会清掉 `since_seq` 从头拉取一次，补上升级前别的设备已经标过的账单。
  - 设备直连握手要求两边数据库版本相同，两台手机都升级后才能继续同步。直连的字段白名单里，升级前存下、缺 `excluded` 的记录按 `false` 处理。
  - 同机交接的快照格式停在 v14，不含这两个字段。接收方的新库按缺省值写入；交出方只要有一笔账单标了不计入收支或关联了主账单，就拒绝导出。

## 4. 客户端实现要点

### 4.1 待推送队列：用 SQLite 触发器

- 新表 `sync_outbox(table_name, row_uuid, PRIMARY KEY(table_name,row_uuid))` 与 `sync_meta(key PRIMARY KEY, value)`。schema 升 v3。
- 为 8 张表建 `AFTER INSERT / AFTER UPDATE / BEFORE DELETE` 触发器，`INSERT OR IGNORE` 进 outbox。
  这样**所有写入路径自动入队**，不依赖每个 repository 记得调用。
- 应用远端记录时先 `sync_meta.applying_remote=1`，触发器带 `WHEN (SELECT value FROM sync_meta WHERE key='applying_remote') IS NOT '1'`，结束后清掉。
- 硬删除的行在 `BEFORE DELETE` 时把 uuid 写进 `sync_tombstones(table_name, row_uuid, deleted_at)`，推送时生成墓碑记录。（或把现有硬删除全部改成软删除，二选一，但必须覆盖：删账单、删附件、删退款、移除标签、清空演示数据、删分类。）

### 4.2 图片

- 推送记录前，先确保该附件的 blob 已上传：`HEAD /v1/blobs/<sha>` 不存在就 `PUT /v1/blobs/<sha>`（原图）和 `PUT /v1/blobs/<sha>/thumb`（缩略图）。
- 图片空间已满、或本机原图/图标的内容和 sha256 对不上时，客户端跳过这张图、记在本机补传清单里，记录照常推送；清单在记录出队前落盘，之后每次同步重试。
- 同步时会重新检查本地缩略图是否存在。首次检查还核对 PNG 或 JPEG 尺寸和结束标记，空文件、首尾不完整或宽度不足 720 像素的图片按 SHA 去重后补拉。运行期间会缓存已核验的规格。该检查不能发现所有内容损坏。
- 客户端升级缩略图时先在本地 `sync_meta` 记录重建计划。重建后，待上传清单和升级版本在同一事务中提交并清除计划。中断后下次启动会重新检查计划内的原图。上传前再次检查实际发送的缩略图字节。缺失、截断或尺寸不合格的项保留待重试，不阻塞其他正常图片。上传后只清除本轮已成功的项。
- 拉到别人的附件：后台下载缩略图；原图在**全屏查看时**才下载，下载中显示缩略图 + 转圈。
- 本地缺图时 UI 不能崩，显示占位。

### 4.3 首次登录（合并本机数据）

登录成功后，按服务端账本是否为空分两种情况：
1. **服务端空**：把本机账本的 uuid 改写为服务端账本 uuid（本地 `ledgers.uuid` 更新，同时其他表的 ledger 外键不变），然后全量推送。
2. **服务端已有数据**：先全量拉取；本机分类按 `(kind, 父分类名, 名称)` 对上服务端分类则把本机账单改挂到对应分类、删掉本机重复分类（不产生墓碑），对不上的上传；标签按名称同理；账单、退款、附件全部上传。
- 本机若还有演示数据，登录前提示先清空，不允许把演示数据推上服务器。
- 成员：成员记录由服务端 `user add` 创建，客户端**不再上传本机的"我/她"成员**。首次登录时：本机默认成员（"我"）名下的账单改挂到 `user.member_uuid`；本机"她"名下的账单改挂到另一个用户的成员（拉取后按"不是自己的那个成员"确定；若对方账号还没建，先挂自己并在界面提示）。然后删掉本机旧成员行（不产生墓碑）。
- 显示规则：成员 uuid 等于当前登录用户的 `member_uuid` 显示"我"，否则显示该成员的 `name`（如"团子"）。所以同一笔账在两台手机上分别显示"我记"和"团子记"。

### 4.4 界面

- 「我的 › 账号」：服务器地址（例如 `https://ledger.example.com`，开发时可改成局域网地址调试）、登录、注册、退出。
- 「我的 › 同步与更多 › 同步方式」：这本账属于哪个账号、上次同步时间、没同步的条数、立即同步按钮、错误信息。
- 主页左上角标题旁合并显示同步状态（右上角不再单独放状态灯）：团子 logo 右下角有状态小图标。同步中（团子呼吸晃动、角标转圈）和已同步（角标绿勾）只用图标表达，下方照常显示日期和问候语；其他状态在下方写字——还有没推完的写「N 条待同步」、同步失败（团子摇头一次，角标红叹号，写「同步失败」）；离线、等待对方、无法直连、需要登录各有对应文字。纯本机账本只安静显示「仅本机」。点状态行进「同步方式」页，点标题或往下翻后点顶部仍是回到最上面；系统开启「减弱动态效果」时不播动画，只用图标和文字区分。
- 账单卡片和详情继续显示"我记 / 她记"。

## 5. 服务端实现要点

- 表：`users`、`devices(token_hash, user_id, device_id, name, last_seen)`、`ledgers`、`records(ledger_id, table_name, uuid, rev, updated_at, device_id, deleted_at, data_json, seq, PRIMARY KEY(ledger_id, uuid))`、`seq` 计数用 `ledgers.max_seq` 在同一事务里自增。
- push 整批一个事务；`seq` 严格递增、无空洞不是必须，但**必须单调**。
- blob：`HEAD/GET/PUT /v1/blobs/<sha>` 与 `/v1/blobs/<sha>/thumb`；PUT 时校验内容的 sha256（thumb 不校验，但 sha 对应的原图记录要属于本账本或稍后补齐）；单文件上限 30MB；先写临时文件再原子 rename。
- `GET /healthz` 返回 `{ok, version, db_ok, blobs_dir_ok}`，数据目录不可写时 `blobs_dir_ok=false`。
- 所有请求日志一行：时间、用户、路径、状态码、耗时；**不要打印 token 和密码**。
- CLI：`ledgerd serve`、`ledgerd user add/list/passwd/rename`（rename 改显示名，同时更新对应 members 记录并分配新 seq）、`ledgerd token list/revoke`、`ledgerd backup <dir>`（使用新目录或空目录，SQLite `VACUUM INTO` + blobs 硬链接/复制）。
- 测试：LWW 冲突（新旧、相等幂等）、跨账本隔离、401、pull 分页、blob sha 校验失败、并发 push 不丢 seq。

## 5.1 初始账号

账本 `home`；示例用户 `alice`、`bob`。密码由用户部署时在终端输入。

## 6. 验收

1. 两个模拟设备（两个独立 App 数据目录或集成测试）：A 离线记 3 笔带图 → 上线同步 → B 拉到 3 笔且缩略图可见。
2. A、B 同时改同一笔账单 → 两边最终一致（后改的赢）。
3. A 删除一笔 → B 上也消失；退款、附件一起消失。
4. 服务端不可用时 App 照常记账，状态显示离线；恢复后自动补推。
5. 数据卷未挂载或不可写时服务端拒绝写入并在 healthz 报错。
