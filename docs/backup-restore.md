# 备份与恢复

账本数据只存在你的服务器和手机本地，**没有云端自动备份**。请在做升级、迁移硬盘、换服务器前先备份。

## 1. 服务端备份

服务端数据都在数据目录（Docker 默认是 `./data`，手动部署默认是 `--data` 指定的目录）：

```text
data/
  ledger.db           SQLite 数据库
  blobs/              图片/文件内容（按 sha256 存放）
```

### 使用内置备份命令

```bash
# Docker Compose（先备份到容器 /tmp，再复制到宿主机）
docker compose exec -u ledger ledgerd ledgerd --data /data backup /tmp/backup
docker compose cp ledgerd:/tmp/backup ./backup

# 手动运行
./ledgerd --data ./data backup /path/outside/data/backup
```

命令会在目标目录生成：

```text
backup/
  ledger.db           用 VACUUM INTO 生成的完整一致性快照
  blobs/              所有图片与缩略图
```

说明：
- 备份目录必须在数据目录之外；
- 备份完成后建议把整个备份目录再复制到另一块硬盘或加密对象存储；
- 数据库和 `blobs/` 必须一起备份，单独一份都不完整。

### 定期备份示例（cron）

```cron
# 每天凌晨 3:10 备份并保留 14 天
10 3 * * * cd /opt/ledger && /opt/ledger/ledgerd --data /var/lib/ledger backup /backup/ledger-$(date +\%F) >> /var/log/ledger-backup.log 2>&1
```

请自行按磁盘空间设置清理策略，并至少保留一份异地备份。

## 2. 恢复

> 恢复前请先停止正在运行的 `ledgerd`，避免覆盖时进程还在写数据库。

### 使用恢复命令（推荐）

```bash
# 目标数据目录为空，或已停止服务
./ledgerd --data ./data restore /path/to/backup

# 目标已有数据时，显式确认覆盖
./ledgerd --data ./data restore /path/to/backup --force
```

恢复流程会：
1. 复制备份的 `ledger.db` 到临时文件；
2. 执行 SQLite `PRAGMA integrity_check` 校验；
3. 复制 `blobs/`（同名文件覆盖，旧的多余 blob 暂不删除）；
4. 用校验通过的数据库替换目标 `ledger.db`。

Docker Compose 示例：

```bash
docker compose stop ledgerd
docker compose run --rm --no-deps -v "$PWD:/host" ledgerd \
  --data /data restore /host/backup --force
docker compose start ledgerd
curl http://127.0.0.1:50009/healthz
```

恢复后服务端启动会自动检查/迁移数据库 schema。

### 手动恢复（不依赖命令）

1. 停服务；
2. 将备份的 `ledger.db` 覆盖到数据目录；
3. 将备份的 `blobs/` 合并/覆盖到数据目录的 `blobs/`；
4. 启动服务，检查 `/healthz` 和账号登录。

## 3. 手机端备份与迁移

App 内提供「我的 › 备份恢复」：

### 3.1 导出备份

1. 打开「我的 › 备份恢复」；
2. 选择：
   - **导出完整备份（含图片）**：包含账本记录、AI 规则/偏好、账单图片、自定义分类图标；
   - **只导出账本数据（不含图片）**：文件更小，导入后原图片附件会缺失。
3. 系统会打开文件保存界面，选择保存位置（手机文件/网盘）。
4. 备份文件是未加密的 zip（`backup.json` + 图片），请妥善保管，不要发给不可信的人；
5. 手机平时只存缩略图和看过的原图。导出时会尽量补齐其余原图：服务器同步的账本从服务器取，设备直连的账本从在线的设备取；拿不到的会提示数量，只备份缩略图。

备份文件格式（version 2）是一个 zip：

```text
backup.json              格式、版本、导出时间、账本名、全部业务记录（同步协议格式）
originals/<sha256>       原图
thumbs/<sha256>.jpg      缩略图
icons/<sha256>           自定义分类图标
```

恢复时原图和图标会按 sha256 核对，内容损坏的跳过并提示。

### 3.2 从备份恢复

打开「我的 › 备份恢复」，选择之前导出的 `.zip` 备份（旧版的 `.json` 也可以）。恢复前会先检查整个文件，出错时本机数据不变。有两种方式：

- **恢复为一本新账本**（一般选这个）：新建一本只存在本机的账本，现有账本都不受影响。之后可以再选同步方式，或者并入另一本账。
- **覆盖这本账**：清空这本账的业务数据、AI 规则/偏好、操作日志和图片，再写入备份内容。**无法撤销**，建议先导出一份当前数据。只有仅本机的账本能被覆盖；服务器同步和设备直连的账本请恢复为新账本。

提示：换新手机时，直接同步通常更简单。服务器同步的账本在新手机登录账号后下载即可；设备直连的账本用旧手机添加新手机。手机备份适合迁移账本或保留离线副本。

## 4. 手机本地数据注意事项

- 手机本地数据独立保存在应用私有目录；
- 卸载 App 或在系统设置里清除应用数据会清掉本机数据（包括尚未同步的记录和图片），请先确认已备份或同步成功；
- 一台设备不要同时进行手动导入和同步恢复，避免覆盖。

## 5. 恢复后检查清单

- [ ] `curl https://你的域名/healthz` 返回 `ok: true`
- [ ] 用原账号能登录
- [ ] 手机能看到最近账单
- [ ] 打开一张有图片的账单，图片能显示
- [ ] 再做一次新的备份
