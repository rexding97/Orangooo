# 橙团记账公开文档

## 使用与隐私

| 我想做什么 | 直接查看 |
| --- | --- |
| 安装或升级 | [安装与设置](../README.md#开始用) · [更新日志](../CHANGELOG.md) · [升级前备份](backup-restore.md) |
| 记账、导入或改账 | [截图记账](how-it-works.md#图记截图变成账单) · [导入账单文件](how-it-works.md#导入账单文件) · [助手查账和改账](how-it-works.md#助手查账和改账) |
| 找统计、按天回看图片和账单 | [账单和时光](how-it-works.md#账单和时光) |
| 在多台设备上用同一本账 | [设备直连](how-it-works.md#设备直连) · [服务器同步](how-it-works.md#服务器同步) · [核对合并后的账](how-it-works.md#合并后对不上的账) |
| 换手机或找回账本 | [导出备份](backup-restore.md#31-导出备份) · [从文件恢复](backup-restore.md#32-从备份恢复) · [网盘备份与恢复](backup-restore.md#33-网盘自动备份webdav) |
| 了解权限和数据去向 | [工作流程图解](how-it-works.md) · [隐私与数据边界](privacy.md) · [已知限制](known-limitations.md) |

## 部署与数据维护

| 目标 | 阅读指南 |
| --- | --- |
| 用服务器保存和同步账本 | [自托管指南](self-hosting.md)涵盖 ledgerd 的部署、账号管理、额度和升级。 |
| 让不同网络的手机找到彼此 | [发现服务部署说明](../signald/README.md)介绍 signald 的端口、访问口令和配置。它只帮助设备建立直连，不转发账单。 |
| 迁移或恢复服务器 | [服务端备份](backup-restore.md#1-服务端备份) · [恢复数据目录](backup-restore.md#2-恢复) · [恢复后检查](backup-restore.md#5-恢复后检查清单) |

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
