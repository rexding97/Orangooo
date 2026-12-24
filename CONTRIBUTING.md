# 贡献指南

欢迎提交 Issue 和 Pull Request。请先阅读 [docs/development.md](docs/development.md)。

## 开发流程

1. Fork 仓库并创建分支。
2. 范围尽量小：一个 PR 解决一个问题。
3. 提交前本地运行：
   - `cd server && go test ./...`
   - `cd app && flutter analyze && flutter test`
4. PR 描述里写清楚：改了什么、为什么、怎么验证、是否有迁移/同步兼容影响。

## 许可

- 项目按 [PolyForm Noncommercial License 1.0.0](LICENSE) 提供，个人和家庭免费，商用需要作者授权。
- 提交代码即表示：这些代码是你自己写的或你有权提交；你同意它按项目当前的许可发布；你同意作者可以把它连同项目一起按其他许可提供（包括向第三方提供商用授权、以后更换项目许可）。
- 不接受带有 GPL、AGPL 等要求整体开源的第三方代码。

## 行为约定

- 不提交任何真实用户数据、密钥、密码、域名、内网地址、个人服务器路径。
- 涉及数据同步/数据库迁移的改动，必须提供兼容策略和测试。
- 涉及 UI 的改动请附截图或录屏（不含真实账单）。
- 讨论请保持友善，参见 [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)。

## 报告安全问题

请不要在公开 Issue 中披露漏洞细节，按 [SECURITY.md](SECURITY.md) 私下联系维护者。
