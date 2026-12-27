# 橙团记账公开文档

本索引面向用户、自托管者和贡献者。内部开发记录不随公开仓库发布。

首次使用请从[安装与设置](../README.md#开始用)开始。升级前可查看[更新日志](../CHANGELOG.md)和[备份与恢复](backup-restore.md)。

## 使用与隐私

- [工作流程图解](how-it-works.md)展示截图记账、文件导入、助手改账和设备同步的完整过程。
- [隐私与数据边界](privacy.md)说明 Android 权限、本机处理的数据和发送给 AI 的内容。
- [已知限制](known-limitations.md)列出同步、存储、AI 和 Android 的使用限制。

## 部署与数据维护

| 目标 | 阅读指南 |
| --- | --- |
| 用服务器保存和同步账本 | [自托管指南](self-hosting.md)涵盖 ledgerd 的部署、账号管理、额度和升级。 |
| 让不同网络的手机找到彼此 | [发现服务部署说明](../signald/README.md)介绍 signald 的端口、访问口令和配置。它只帮助设备建立直连，不转发账单。 |
| 迁移手机或恢复服务器 | [备份与恢复](backup-restore.md)分别介绍两端的操作和恢复后的检查步骤。 |

## 开发与接口

先看[架构与数据模型](architecture.md)，再按[开发与贡献指南](development.md)配置环境、运行测试和构建应用。[Flutter 客户端说明](../app/README.md)提供设备调试命令。

| 模块 | 文档内容 |
| --- | --- |
| [账号、多账本与共享](accounts-ledger.md) | 注册、邀请和成员管理涉及的数据表、HTTP 接口与客户端行为 |
| [同步协议 v1](sync-protocol.md) | 认证、同步模型、两端实现和验收 |
| [AI 导入与助手接口](ai-import.md) | 识别、脱敏、对话、助手动作和文件导入，另见[旧版接口](ai-legacy.md) |

## 参与项目

提交改动前请阅读[贡献指南](../CONTRIBUTING.md)和[行为准则](../CODE_OF_CONDUCT.md)。发现安全问题请按[安全政策](../SECURITY.md)私下报告。

项目授权见[许可证](../LICENSE)，依赖和素材的声明见[第三方声明](../THIRD_PARTY_NOTICES.md)。
