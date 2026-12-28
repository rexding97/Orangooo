# 账号注册、多账本与账本共享

## 1. 服务端表

- `ledger_members(ledger_id, user_id, member_uuid, role, joined_at)`：用户与账本的多对多关系；`member_uuid` 是该用户在这本账本里的成员记录 uuid（每本账本不同）。启动时会把老 `users` 的账本关系回填进来。
- `ledger_invites(code, ledger_id, created_by, created_at, expires_at)`：账本邀请码；新生成的 8 位码有效期为 7 天。重复分享复用有效码，过期后重新生成。
- `users.ledger_id` / `users.member_uuid` 继续表示「当前激活账本」及其成员，登录返回与同步接口（push/pull/blob/ai）都按激活账本工作；切换账本只更新这两列，token 不变。请求带 `X-Ledger-Uuid` 时以它为准，见第 2 节。

## 2. HTTP 接口

- `POST /v1/auth/register` `{username, display, password, ledger_name, device_id, device_name}` → 200 同登录响应 `{token, user, ledger}`。账本重名会自动变成 `名字 (2)`，不会加入别人的账本。用户名重复 409 `username_taken`。关闭注册时优先返回 403 `registration_closed`。开放注册且启用 `require_invite` 时，还需传注册邀请码 `invite_code`，缺失或无效分别返回 403 `invite_required` 或 `invalid_invite`。注册邀请码与账本邀请码不能混用。
- `GET /v1/ledgers` → `{ledgers:[{uuid,name,member_uuid,role,member_count,active}]}`（需 Bearer）。
- `POST /v1/ledgers` `{name}` → `{user, ledger}`：新建账本并切换为当前，同时在该账本写入成员记录、插入 `ledger_members(role=owner)`。
- `POST /v1/ledgers/switch` `{ledger_uuid}` → `{user, ledger}`：必须是该账本成员，否则 404 `ledger_not_found`。
- `POST /v1/ledgers/share` → `{code, ledger_uuid}`：为当前账本生成/获取邀请码。
- `POST /v1/ledgers/join` `{code}` → `{user, ledger}`：按邀请码加入账本（已加入则直接切过去）；无效或过期的邀请码返回 404 `invalid_invite`。新成员会在账本里新建一条 members 记录（带新 member_uuid，记入同步日志 seq）。
- `POST /v1/ledgers/delete` `{ledger_uuid}`：删除只有自己一个成员的账本。服务端先打 `deleted_at` 标记并解除成员关系，成员立即不能再访问。满 14 天后的下一轮清理（启动时和每 5 分钟）彻底删除记录，其他账本不用的图片一起清理。期间只有管理员能从数据库恢复，没有恢复接口。需要数据库 v10，升级前已经删除的账本从升级时起算。正在用的 409 `ledger_active`，还有别人的 409 `ledger_has_members`。
- `POST /v1/ledgers/leave` `{ledger_uuid}`：退出还有其他成员的账本；创建者退出后移交给最早加入的人，再次加入沿用原来的 member_uuid。只剩自己时 409 `last_member`。

### 账号自助

都需要 Bearer。密码不对返回 403 `wrong_password`（不用 401，App 会把 401 当成登录过期）；同一账号 10 分钟最多试 10 次，超过返回 429。

- `POST /v1/auth/logout`：让这次请求用的登录信息失效。
- `GET /v1/account/devices` → `{devices:[{id,name,created_at,last_seen,current}]}`。
- `POST /v1/account/devices/revoke` `{id}`：让自己账号下的一台设备退出；不是自己的返回 404 `device_not_found`。
- `POST /v1/account/password` `{old_password, new_password}`：改完只留下当前设备，其他的都要重新登录。用了等级文件的服务端要求至少 8 位，否则 400 `password_too_short`（注册时也一样）。
- `POST /v1/account/delete` `{password}`：注销，不能恢复。只有自己的账本（包括自己以前删掉、还留在库里的）连记录和图片一起删除；图片别的账本也在用时保留。共用的账本只是退出，创建者的身份移交给最早加入的人，记过的账和成员名字都留着。

服务端 v10 数据库将待清理的图片编号与账号删除放在同一事务。返回成功表示账号和独享账本记录已删除。若图片暂时无法清理，服务启动时和每 5 分钟重试。清理前复查其他账本及旧记录的引用。已被重新使用的图片会保留。新快照排除待清理且无人引用的图片。旧快照按部署者的备份策略轮换，见[升级与备份轮换](backup-restore.md#升级与备份轮换)。

客户端在注销前会检查本机有没有跟着这个账号的服务器账本，有就要求先改成仅本机：账号没了以后，它们既不能同步，也不能再转成别的方式。

### 指定账本：`X-Ledger-Uuid`

一台手机可以有多本账，同一账号的多台手机也可能打开着不同的账本，所以按账本处理的接口（`/v1/sync/push`、`/v1/sync/pull`、图片、AI、`/v1/ledgers/share`）接受请求头 `X-Ledger-Uuid`：

- 有这个头：核对账号是该账本的成员后，按它处理，并在响应头里返回该账本的 UUID；请求头为空、重复、不是成员或账本不存在时返回 404 `ledger_not_found`。
- 没有这个头：按「当前激活账本」处理，旧客户端不受影响。
- 账号级接口（登录、账本列表、新建、切换、加入、删除、退出）不看也不返回这个头。

客户端推送前会先用一次最小的拉取确认服务端返回了这个头。没有返回说明服务端较旧，只有当它的当前激活账本正好是这一本时才同步，避免记错账本。

## 3. 客户端行为

- 账号跟着手机，不跟着账本：「我的 › 账号」登录或注册，用哪种同步方式的账本都可以登录。登录、退出都不改账本内容；登录只是为了新建、下载、加入服务器上的账本，以及使用服务器的 AI。
- 用这个账号同步的账本跟着账号走：重新登录后自动换上新的登录信息，主动退出后停下来，本机数据保留。属于别的账号的账本不受影响。
- 「我的」页最上面的卡片进「我的账本」：点一本进它的设置，点「切换」才换成用它；下面列出账号里还没下载的账本；在这里新建、扫码或输邀请码加入。
- 「我的」页上半是「账本配置」：正在用的这本账的分类、账户、标签、预算、备份等入口直接摆在这里；同步方式、邀请家人（显示邀请码，可复制）、冲突记录，以及改名、并入、删除在「同步与更多」里；直连账本在宫格里另有「设备」。下半是「通用配置」，对所有账本都一样。
- 从「我的账本」点别的账本，进的是那本账的设置页，入口和「账本配置」一样，另有切换、改名、删除、退出。
- 仅本机的账本改成服务器同步时，会在服务器上新建一本并把数据合并上去，其他成员保留。
- 每本账在手机上是独立的数据库和图片目录。切换只是换一个打开，不清空、不重新下载；新建和加入会新建一个空库再拉取，中途失败只删除这个新库。
