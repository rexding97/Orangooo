# 橙团记账协作指南

## 接手任务

1. 先看 `git status --short`，保留已有改动。用中文说明工作和验证结果。
2. 按下表找到相关实现、公开约定和测试。若本地存在 `docs/private/AGENTS.md`，也要读取其中的维护指引。公开克隆无需该文件。
3. 判断当前行为时沿调用链核对代码和测试。判断已发布行为时核对 Git 标签与 CHANGELOG。若代码与协议不符，说明差异，先确认是实现缺陷还是文档过期，保留兼容性要求。

## 按任务定位

客户端路径相对 `app/lib/`，测试相对 `app/test/`。服务端路径相对仓库根目录。

| 任务 | 先看实现 | 公开约定 | 重点验证 |
| --- | --- | --- | --- |
| 截屏与识别 | `ai/ai_import_job.dart`、`ai/local_ocr_service.dart`、`ai/brain/ai_model.dart`、`app/android/` | [识别](docs/ai-import.md)、[隐私](docs/privacy.md) | `screenshot_capture_test.dart`、`local_ocr_test.dart`、`ai_import_test.dart` |
| 助手、提示词和试用 | `ai/assistant_controller.dart`、`ai/brain/`、`server/http.go`、`server/trial.go` | [AI 接口](docs/ai-import.md) | `assistant_parity_test.dart`、`trial_prompts_test.dart`、服务端测试 |
| 多账本和服务器同步 | `data/ledgers/`、`sync/sync_api.dart`、`sync/sync_engine.dart`、`server/ledger.go`、`server/protocol.go` | [账号](docs/accounts-ledger.md)、[同步协议](docs/sync-protocol.md) | `sync_safety_test.dart`、`sync_acceptance_test.dart`、服务端测试 |
| 数据迁移和备份 | `data/database/`、`data/backup/`、`data/cloud_backup/`、`server/store.go` | [备份恢复](docs/backup-restore.md)、[架构](docs/architecture.md) | `migration_test.dart`、`ledger_backup_test.dart`、`cloud_backup_test.dart` |
| 直连和发现 | `p2p/`、`sync/versions/`、`signald/` | [发现服务](signald/README.md)、[已知限制](docs/known-limitations.md) | `p2p/`、`p2p_migration_test.dart`、发现服务测试 |

## 完成前

涉及同步、备份、账务、草稿或账本切换时，按[故障模拟说明](app/scenarios/README.md)选跑对应场景，记录修复前后的结果。

- 按[开发指南](docs/development.md)运行相关检查，完整命令以 [CI](.github/workflows/ci.yml) 为准。文档改动运行 `python3 tools/check_docs.py` 和 `git diff --check`，并核对命令路径。报告实际运行项和未验证项。
- 接口、数据结构或行为变化时同步更新对应公开说明。新增可写操作时核查助手能否执行以及是否需要确认。涉及数据迁移时验证旧数据升级和兼容性。
- 示例和测试使用虚构数据。公开文件只链接可随仓库分发的内容，禁止带入个人配置、真实账单、内部记录或密钥。
