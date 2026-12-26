# AI 智能导入（接口约定）

> 本文是服务端和客户端共同遵守的接口约定，变更请先修改本文并在 PR 中说明。

## 1. 总体流程

```
手机选多张图（截图/晒单/退款截图混在一起）
  → 压缩（长边 ≤ 2400px，JPEG q85）后 POST /v1/ai/recognize（multipart）
  → ledgerd：逐张调用本机 OCR（Apple Vision，中文+英文，accurate）
  → 脱敏（见 §4）
  → 把「OCR 文本 + 我们的分类/标签/账户/成员 + 今天日期」拼成 prompt 发 DeepSeek（JSON 输出）
  → 校验并修正模型输出（金额 > 0、名称必须在给定列表内，否则置空）
  → 返回草稿账单（含图片分组和顺序）
手机端：草稿列表可逐条修改 → 一键保存（图片按建议顺序挂到账单/退款上）
```

服务端旧版 `/v1/ai/recognize` 中图片会先由服务器 OCR，DeepSeek 只收到脱敏后的文字、不收图片；临时文件处理完即删除。新客户端优先在手机本地 OCR，只上传文字到 `/v1/ai/recognize_text`；仅当本地 OCR 无结果时才回退到本接口上传图片。

## 2. 接口：`POST /v1/ai/recognize`

鉴权同同步接口（Bearer）。`multipart/form-data`：

- `context`：JSON（见下）
- `images`：多个文件字段，按用户选择顺序；最多 30 张，单张 ≤ 8MB

`context`：

```json
{
  "mode": "auto",                    // auto = 默认按一笔合并，有明确证据才拆；single = 只出 1 条草稿；batch（或不传）= 按多笔拆分
  "today": "2026-12-19",
  "timezone": "Asia/Shanghai",        // 手机当前时区；东八区以外写成 "UTC-05:00" 这样
  "me": "Demo",                       // 当前成员显示名
  "members": ["Demo", "团子"],
  "expense_categories": [{"name": "餐饮", "children": ["正餐", "奶茶"]}],
  "income_categories":  [{"name": "工资", "children": ["月薪", "奖金"]}],
  "tags":     [{"name": "旅行", "children": ["2026 日本"]}],
  "accounts": [{"name": "微信支付", "kind": "wechat"}, {"name": "招行信用卡", "kind": "credit", "note": "尾号 1234"}],
  "hints": [ {"title": "多肉葡萄", "note": "喜茶 多肉葡萄", "merchant": "喜茶", "category": "餐饮/奶茶", "tags": ["下午茶"], "account": "微信支付"} ]
}
```

`hints`：客户端按这次的 OCR 文字挑最多 8 条**相似的**旧账（同一家店优先，其次标题对得上），关掉「参考以前的账」或没有相似的就不带。`title` 是用户给这类账单起的简短标题（可选），模型会把相同叫法用在相似账单上。

响应 `200`：

```json
{
  "images": [
    {"index": 0, "kind": "payment", "ocr_chars": 312},
    {"index": 1, "kind": "product_photo", "ocr_chars": 0}
  ],
  "drafts": [
    {
      "type": "expense",                 // expense | income | refund
      "amount_cents": 2350,              // 实付/实际支付（优惠后）
      "original_amount_cents": 0,        // 优惠前原价（分）；没有优惠为 0；满足 = amount_cents + discount_cents
      "discount_cents": 0,               // 优惠金额（分）；没有优惠为 0
      "refunded_cents": 0,               // 已经退到账的金额（分），仅 context.inline_refund=true 且大于 0 时返回；amount_cents 仍是退款前实付
      "refunded_at": null,               // 退款时间，没有就不返回
      "occurred_at": "2026-12-18T19:42:00+08:00",   // 截图上的钟点，客户端不按时区换算；识别不到就用 null，客户端用当前时间
      "merchant": "喜茶",
      "title": "多肉葡萄",                // 2–12 字简短标题，概括「买了什么 / 什么事」；不能是商户名/店名，不能带金额；兜底为 ""
      "note": "多肉葡萄 ×1",
      "category": "餐饮/奶茶",           // 必须是 context 中存在的 "一级" 或 "一级/二级"，否则 null
      "tags": ["下午茶"],                 // 只能取 context 中已有标签名（一级或二级名）
      "account": "微信支付",              // 只能取 context.accounts 的 name，否则 null
      "member": null,                     // 识别不出就 null（客户端默认当前成员）
      "image_indexes": [0, 1],            // 归入这笔的图片，已按建议顺序排好（支付截图在前，晒图在后）
      "refund_of": null,                  // type=refund 时：同一批 drafts 里原账单的下标，或 null
      "confidence": 0.86,
      "reason": "微信支付账单截图，商户喜茶"
    }
  ],
  "unassigned_image_indexes": [],
  "model": "deepseek-chat",
  "elapsed_ms": 4210
}
```

`kind` 取值：`payment`（支付/账单截图）、`order`（订单详情）、`refund`（退款截图）、`product_photo`（晒图/实物）、`receipt`（小票照片）、`other`。

错误：`400`（参数）、`413`（太大）、`503 {"error":"ai_not_configured"}`（没配 key）、`502`（模型失败；此时仍返回已完成的 OCR 文本 `images[].ocr_text`，方便排查）。

## 3. 服务端组成

- `server/ocr/`：Swift 小工具 `ledger-ocr`，参数是图片路径，输出 JSON `[{text, lines:[{text, confidence, box}]}]`；Vision `VNRecognizeTextRequest`，`recognitionLanguages = ["zh-Hans","en-US"]`，`.accurate`，开启语言纠正。仅 macOS 可选；需自行用 `swiftc` 编译并通过 `LEDGER_OCR_BIN` 或放在 ledgerd 同目录下使用。
- Go：`ai.go`（handler、prompt、DeepSeek 客户端、输出校验），`desensitize.go`。OCR 与 LLM 都抽成接口，测试用假实现。
- 配置：`--ai-env` 指定的文件（默认 `ai.env`，建议权限 600）：`DEEPSEEK_API_KEY`、`DEEPSEEK_BASE_URL`（默认 `https://api.deepseek.com`）、`DEEPSEEK_MODEL`（默认 `deepseek-chat`，可换成任意兼容模型名）。ledgerd 加 `--ai-env` 参数读取；文件缺失 → 503 `ai_not_configured`，其他功能不受影响。
- 并发：同一时间最多 2 个识别请求，OCR 并行度 4；整体超时 90s。
- 日志：只记录耗时、图片数、草稿数，**不记录 OCR 文本和 key**。

## 4. 脱敏（发给 DeepSeek 之前）

- 银行卡号 / 长数字串（≥ 12 位）：保留后 4 位，其余 `*`
- 手机号：`138****1234`
- 身份证号：只留后 4 位
- 地址：保留到区/县，门牌号打码（启发式即可）
- 订单号/交易单号这类长串同上处理
- 人名不处理（商户名需要保留）
- 历史账单、账户备注、「我的要求」、规则、记住的商户同样处理：手机端处理一遍，服务端再兜底一遍

## 5. Prompt 要点

- system：你是记账助手；只输出 JSON；分类/标签/账户只能从给定列表里选，没有合适的就 null；金额以「实付」为准（优惠后），单位换成分；截图有优惠信息（商品总价/原价、店铺优惠/官方立减/平台券/红包等合计优惠、实付款）时还要填 `original_amount_cents`（原价）和 `discount_cents`（优惠），满足 `original = amount + discount`，没有就都填 0；服务端校验时也会按「只给原价→算优惠 / 只给优惠→算原价 / 矛盾或收入→清 0」规整。客户端单笔 AI 记账把优惠预填进记一笔，批量草稿卡片显示「原价 + 惠 ¥x」并在保存时写进账单；一张截图里有多笔交易就拆成多条；同一笔的支付截图 + 订单 + 晒图归到一个 draft；退款截图尽量通过商户/金额/时间对上原账单（同批次内），对不上就作为 `type=refund, refund_of=null` 单独列出。
- `title`（标题）：2–12 个字，概括「买了什么 / 什么事」，从商品名或备注里提炼（例：「生椰拿铁」「打车回家」「12 月房租」）；**不能是商户名或店名，也不能带金额**。正反例：商户「瑞幸咖啡（滨江龙湖店）」是商户不是标题，标题应写「生椰拿铁」；提炼不出就填空字符串。
- 用 `hints` 做 few-shot，没有更明确的要求时照着模仿；`hints` 里有 `title` 时，把用户以往给这类账单起的简短标题当作叫法参考。
- 让模型先输出 `reason`（看到了什么、有没有用到规则），再填其他字段。
- `note`（备注）要尽量详细：商品/服务完整名称（大标题）、规格/款式/口味/尺码等副标题或 SKU（小标题）、数量、单价，多件商品每件一行，有用的补充（优惠/运费、行程起止、订单备注）也写；不写订单号、手机号、详细地址；不重复商户和金额。同一笔的多张截图各自只显示一部分时（一张大标题全、一张小标题全，或文字带「…」被截断），合并成最完整的一份：每条信息只写一次，用完整版替换截断版。
- `mode=single`：用户消息里加「【本次是单笔记账】」说明，要求只出 1 条 draft、包含全部图片。服务端兜底：模型仍拆成多条时，以第一条非退款草稿为主（金额、分类、账户以它为准），其余草稿的图片按顺序追加，备注逐行去重合并，标签取并集，未归类图片也并入，`unassigned_image_indexes` 为空。
- `mode=auto`：用户消息里加「【本次自动判断笔数】」说明：默认全部图片是同一笔；只有不同图片各有不同实付且商户/订单/时间也不同，或一张图是账单列表时才拆；拿不准就合并。
- 服务端校验 `title`：去掉首尾空白并截到 12 个字；如果为空、和 `merchant` 相同，或包含 `merchant` 主体（去掉括号里的分店名后比较），就退回到 `note` 的第一个短语（按标点切分、截 12 个字）；再不行就置空，由客户端显示分类名。客户端把 `title` 存进账单的 `title` 字段。

## 6. 客户端

- 主页正中只有一个「图记」入口（`mode=auto`，最多 30 张）。判断错了可以一键改判并重新识别：多笔结果页在右上角菜单里点「重新识别成一笔」（`mode=single`），单笔确认页点「拆成多笔」（`mode=batch`）。
- **截屏记账**（Android 11+，见「我的 › 截屏记账」）：原生无障碍服务在指定支付/购物应用里检测到账单页（`BillPage`）、或到了用户教过的页面（`PageRules`）时显示悬浮截屏条，也可以从下拉快捷开关（`CaptureTileService`）直接截，用户主动连截多张后点对勾，人留在原来的应用里：`BackgroundCapture` 在后台引擎里取走截图、按 `mode=auto` 走同一套识别，通过 `cn.rexding.chengtuan/screenshot_capture` 通道把进度告诉悬浮团子（正在记 → 记好了 / 要处理）；点开团子才打开 App 的确认页，确认完退回刚才的应用。要登录、要同意用 AI、账本只读时不识别，截图留着，点开后由首页接着处理。
- 选图后识别在**后台任务**里跑（`AiJobsController`，同时最多 2 个，其余排队）：草稿页可以点「后台识别，先去做别的」离开；主页顶部任务条显示「排队中 / 正在识别 / 点我确认 / 识别失败」，完成时弹提示「去确认」。没保存就返回，任务和已改的草稿都还在；主页把所有没确认的合成一行「N 笔待核对」。识别好的草稿和截图存在本机（`AiDraftStore`），重启后还在。
- 只有一笔时直接打开填好的「记一笔」；几笔就进核对清单（`BillReviewPage`），连着截的几次放在同一张里。
  - 要用户看的排在前面，当场处理：金额对不上（选截图上的哪个数）、没认出分类、像是记过了、退款退到哪笔。没问题的收成一行，默认勾好。
  - 点一笔用「记一笔」同一个页面改，可以接着看上一笔、下一笔；长按多选，一起改分类、账户、标签，合成一笔，或不记。
  - 「记下 N 笔」一次写进账本，没处理好的留在主页。记完能整批撤销，账单回到待核对。
  - 规则都在 `bill_review.dart`，清单页和 AI 助手用的是同一份。
- **重复检测**（客户端本地库比对，非退款草稿）：
  - 强重复，默认不记：草稿里的图片（sha256）已经挂在一笔未删除的账单上；或同类型、同金额、时间相差不到 2 分钟。
  - 弱重复，只提醒：同类型、同金额、同一天。
  - 一起核对的几次识别之间也比：同一张图，或同类型、同金额、时间相差不到 2 分钟，后面那条默认不记。
  - 每条都能选「不记」或「照样记」；改金额/时间/类型/图片后重新比对。退款的原账单因重复没记时，退款挂到那笔已有账单上。
- **同一笔订单里的退款**：客户端传 `context.inline_refund=true` 时，服务端让模型把已到账的退款填进原来那笔的 `refunded_cents` / `refunded_at`（退款中、申请退款、七天无理由等不算），只有对不上任何消费的退款截图才单独出 `type=refund`。确认页和草稿卡片显示「已退款 ¥x · 净支出 ¥y」，点一下可改或去掉，保存后自动在这笔下记一条退款。老客户端不传这个字段，仍按单独的退款草稿返回；新客户端连旧服务端时，如果只有一笔消费、其余都是它的退款，会在本地并进去。
- 退款草稿 `refund_of` 指向同批草稿时，保存后挂到对应账单的退款下；为 null 时让用户在已有账单里选。

## 7. AI 助手：`POST /v1/ai/chat`（JSON）

鉴权同上。隐私边界：查账时只把**脱敏后的账单明细**发给 AI 服务。

分两步，都由客户端发起：

1. `stage=plan`：`{stage, context, messages}`。`context` 同识图（分类/标签/账户/成员/hints/今天），`messages` 是最近 12 条对话（`role` = user/assistant，最后一条必须是 user）。服务端对消息脱敏后让模型判断意图，返回：
   - `intent=record`：`drafts`（字段同识图草稿，没有图片；复用 `validateAIOutput` 校验，退款类型丢弃）+ `reply`。没有有效金额时转成 `chat` 追问金额。
   - `intent=query`：`query = {ranges:[{label,start,end}], type: expense|income|all, categories, tags, members, accounts, keyword}`。服务端校验：日期 `YYYY-MM-DD`、最多 3 段、首尾颠倒会纠正、名称必须在 context 列表里、关键词最多 20 字；没给时间段默认本月。
   - `intent=chat`：直接 `reply`。
2. `stage=answer`：`{stage, context, messages, data}`。客户端按 `query` 在**手机本地**查账（`assistant_query_runner.dart`），`data = {filters, ranges:[{label,start,end,summary,bills,truncated}]}`：
   - `summary`：笔数、天数、支出（净额）/收入/结余、日均、退款与报销合计、按一级分类/二级分类（前 15）/成员/标签（前 10）排行；金额都是「元」字符串。
   - `bills`：每段最多 200 笔（日期、类型、金额、净额、分类、标题、备注、商户、成员、账户、标签、退款）；服务端总共最多取 600 笔，并对标题/备注/商户再做一次脱敏。
   - 模型被要求总数一律用 `summary`，不自己加明细。返回 `{intent:"answer", reply}`。

错误：`400`（参数/最后一条不是 user/stage 不对）、`502 llm_failed`、`503 ai_not_configured`、`504 timeout`。日志只记 stage、intent、耗时，不记对话内容。

客户端：底部导航「AI 助手」。对话在 `assistantProvider` 里后台进行（离开页面不中断，回来能看到回答），存在本机数据库 `assistant_messages`（最近 200 条，不同步；换账本、恢复备份或点清空时删除）。记账草稿可「保存」「保存后再改」（保存后打开编辑页）、「不要了」，保存前同样做重复检测（金额+时间）。查账回答里的文字和下面的卡片都能点开对应的账单，见第 10 节。

## 8. AI 偏好与记忆（`context.ai`）

```json
{
  "level": "standard",                 // simple / standard / detailed：备注写多细
  "custom_focus": "标题里带上口味",      // 「我的要求」：用户自己写的 prompt，每次都带（客户端 1000 字，服务端 2000 字上限）
  "rules": [
    {"text": "小岛CAFE 都用支付宝", "keywords": ["小岛CAFE"], "account": "支付宝"},
    {"source": "learned", "text": "…"}  // 每日总结得出的经验
  ],
  "memories": [{"merchant": "喜茶", "category": "餐饮/奶茶", "account": "微信支付"}]
}
```

规则都由 AI 自己判断要不要用，手机和服务端不强制改结果：「我的要求」和用户教的规则默认照做，只有截图里有明确反证（例如写明了另一种付款方式）才以截图为准；其余参考的先后是记住的商户 > 自动总结的经验 > hints，都不能盖过截图。模型先写 `reason` 再填字段（思考已关闭，先写结论容易和理由对不上）。

- 客户端只带和这次文字对得上的规则与商户（忽略空白和标点，店名允许少量差别）。
- 「参考以前的账」关掉后不带 `memories`、`source=learned` 的规则和 `hints`，也不再做每日总结。

记忆的四个来源：① 设置里写「我的要求」；② 设置里「教它一句」（`POST /v1/ai/rule-propose`）；③ 对助手说「记住…」；④ 确认账单时勾「记住」（默认不勾）。另有每日总结自动产生。

## 9. 每日总结：`POST /v1/ai/reflect`

保存 AI 账单时，手机把 AI 填的原始内容留在本地表 `ai_bill_drafts`（不同步，30 天后清掉）。每天第一次打开 App 时，把昨天及以前的草稿和账单现在的内容对比；有不同才请求：

```json
{"context": {…, "ai": {"rules": [{"id": "1a2b3c4d", "source": "learned", …}]}},
 "changes": [{"merchant": "喜茶", "title": "多肉葡萄", "fields": [{"field": "账户", "before": "微信支付", "after": "支付宝"}]}],
 "forgotten": ["用户亲手删掉过的经验，不能再加"]}
```

返回 `{summary, rules (≤5), remove}`。金额和日期的修改不发送；`remove` 只能删自动总结的经验；没有关键词的经验不能带分类/账户/标签。客户端存进规则表（`source=learned`，最多 40 条），用户教过同一关键词时以用户的为准。失败时草稿不动，下次再试。

## 10. 助手动作：`POST /v1/ai/agent`

客户端传 `"version": 2` 才会收到 `bill.create`（生成草稿，一次最多 5 笔）、`memory.add`、`memory.remove`、`prompt.set`；都要用户确认才生效，记忆类动作可撤销。旧客户端不认识这些动作，服务端不会下发。

查询结果（`observations[].data`）超过 24000 字节时，服务端保留全部统计，明细先截短备注、再按金额从大到小只留一部分，并标 `truncated` 和 `bills_note`；不会整份丢弃。

### version 3：一组账单

客户端传 `"version": 3` 时，服务端换用 `server/ai_agent_prompt.go` 的提示词（自己的 AI 渠道用 `app/lib/ai/assistant_prompt.dart`，两份必须一致，服务端测试会检查），一轮最多 3 个写动作，并返回 `suggestions`（0–3 条，用户接下来可能想说的话）。

- **查询**：`bill.query` 每个时间段的结果在手机里存成一组账单，编号 `set`（`s1`、`s2`…）随结果发给模型。条件支持 `keywords`（任一命中）、`exclude_keywords`、`flags`、金额范围；不写 `ranges` 查全部时间。分类、标签、账户名写错会返回错误让模型改，不会静悄悄查出 0 笔。
- **修改**：`bill.batch_update` / `bill.delete` 用 `"set":"s1"` 指整组（可加 `exclude_ids`），一次最多 1000 笔。确认卡生成时换成具体的账单，之后不再依赖编号；本来就对的、收支类型不符的账单会自动跳过。用户可以在卡片里去掉几笔。执行前有任何一笔被改过就整批不动；撤销时跳过后来又单独改过的账单。
- **链接**：模型在 `reply` 里写 `[[文字|s1]]`、`[[文字|s1|category=餐饮/奶茶]]`、`[[文字|bill:12]]`。手机重新筛一遍再决定给不给点：组不存在、筛出来是空的、文字里的金额或笔数和实际对不上，就只显示文字。
- **多步**：一句话最多 8 轮，每轮最多 2 个查询；较早的查询只保留合计。写动作失败时把原因发回给模型重试。对话记录里，助手的话后面附上当时查到的账单组和操作结果，用户说「这些」时模型知道指什么。
- **配置**：`config.get`（只读）返回分类、标签、账户、预算、周期规则、存钱目标、物品；`config.update` 的 `changes` 一批最多 40 条，按顺序在一个事务里执行，生成确认卡时先在事务里真跑一遍再回滚，校验和执行用同一套代码。含删除或合并的批次不能撤销。
- **确认后继续**：模型在输出里加 `"more": true` 表示这些写动作确认后还有下一步。卡片都有了结果、至少一个成功且没有失败时，手机替用户发一句「已确认，继续」，连着最多 4 次。

## 11. 提示词在 App 里：`POST /v1/ai/complete`（m49 起）

m49 起，提示词、上下文拼装、脱敏和结果检查都在 App 的 `app/lib/ai/brain/`，家庭服务器和自己的 AI 渠道用同一份。服务器只做转发：

- `POST /v1/ai/complete`：`{"system":"…","user":"…"}` → `{"content":"模型原文","model":"…","elapsed_ms":1}`。需要登录；请求最大 1MB；和其他 AI 接口共用并发与 90 秒超时；日志只记账号名、长度和耗时。带了等级文件的公开服务器只转发 App 自带的提示词、最大 192 KB，并关闭第 1–10 节的老接口，见 [自托管](self-hosting.md)。
- `POST /v1/ai/ocr`：multipart `images`（最多 30 张）→ `{"texts":["…"]}`。只在手机认不出文字时用，不经过模型，图片用完即删。

第 1–10 节里的 `/v1/ai/recognize*`、`/agent`、`/chat`、`/rule-propose`、`/reflect` 留给 m48 及更早的 App，不再加新功能。`app/test/fixtures/ai_brain_golden.json` 由搬家前的服务端代码生成，用来保证两边一致。

### 助手能做的事（0.6.2 起）

原则：人在界面上能做的，助手都要能做，由 `app/test/assistant_parity_test.dart` 守着——界面上新增了会改东西的操作却没登记助手怎么做，测试就会失败。

- **直接做，能撤销**：主题、排序、标签颜色、分类图标、配新颜色、改首页、悬浮团子和桌面图标等。由手机判断，AI 自己说「不用确认」不算数。
- **先挑再换**：新画的分类图标，全家都能看到，用户挑中才换。
- **先确认**：账单、退款、图片、存取钱、物品、账户、隐私词、账本的新建和切换、冲突找回、会影响隐私或耗电的设置。
- **只打开页面**：删账本、恢复备份、注销账号、填密码和密钥。

| 动作 | 做什么 | 代码 |
|---|---|---|
| `app.get`、`settings.update`、`app.run`、`page.open` | 看状态、改设置、立即执行、打开页面 | `assistant_app.dart`、`assistant_pages.dart`、`agent_app_actions.dart` |
| `bill.get`、`refund.update`、`refund.delete`、`bill.images` | 看一笔、改退款、调整图片 | `agent_bill_actions.dart` |
| `config.update` | 分类、标签、账户、预算、周期、存钱目标、物品、隐私词 | `agent_config_actions.dart`、`agent_config_more.dart` |
| `app.run` 里的 `theme.*`、`home.update`、`bubble.update`、`app.icon`、`look.reset` | 配颜色、改首页、悬浮团子、桌面图标、恢复原样，写法在 `app.get` 的 `look` 里 | `agent_look_actions.dart` |
| `app.run` 里的 `icon.draw` | 给分类画图标，写法在 `app.get` 的 `icons` 里 | `agent_icon_actions.dart` |
| `app.run` 里的 `pending.*` | 改、合并、记下或去掉「待核对」的账，写法在 `app.get` 的 `pending` 里；有待核对的时候，用户消息里会带上一共几笔 | `agent_pending_actions.dart` |
| `app.run` 里的账本、冲突、触发页 | 换账本要等结果存好再离开 | `agent_ledger_actions.dart` |

少用的写法不放在提示词里，AI 查 `config.get`、`app.get`、`bill.get` 时由手机随结果发过去（`how` 字段），提示词不会越来越长。确认卡里的改动明细只给用户看，发给 AI 的只有一句概要。

**配颜色**：AI 只定主色、底色和点缀色，其余颜色由手机推算（`core/theme/custom_theme.dart`），并保证文字对比度，所以 AI 给什么颜色都看得清。照着照片配时，颜色在手机上取，照片不发给 AI。

**画图标**：AI 只画圆底上面的图形，手机用白名单检查标签、属性和颜色（`core/icons/drawn_icon.dart`），再垫圆底、加描边。存成普通 PNG，图形写在 PNG 的文字块里：新版 App 读出来按主题上色，旧版照常显示图片，同步和备份不用另外处理。

## 12. 导入账单文件

代码在 `app/lib/ai/import/` 和 `app/lib/ai/sandbox/`。

1. **读文件**（`import_file.dart`、`xls_reader.dart`）：CSV / TSV（自动判断分隔符，GBK 由系统转换）、xlsx、旧版 xls（BIFF8）、JSON、网页表格，以及装着它们的 zip（可带密码，密码只在手机上用）。单元格一律读成文字。压缩包里的图片用到时才解压。不支持 PDF 和加密的 Excel。
2. **打底稿**（`import_presets.dart`）：微信、支付宝、一木记账有现成程序，打开就跑。
3. **AI 分步处理**（`import_workspace.dart`）：AI 用 `import.run` 发来一段 JavaScript，改 `draft`；手机把打印内容和检查报告发回去，一句话最多 24 步。出错时草稿不变，报错带行号。
4. **检查报告**：表格里每一行的去向、合计和按月小计、写错的字段、账本里没有的名称、还没分类的商户、和账本重复的、金额在原表那一行找不到来源的、有退款的行算法不一致的。还有字段错误时不允许预览。
5. **预览确认**：`import.preview` 出确认卡，用户可以逐笔勾选、改分类。确认后一次事务写入，再存图片（大于 1MB 的压到短边 1600）。撤销会删掉这次导入的账单。

**隔离环境**（`sandbox/`）：自己写的 JavaScript 解释器，只有语言本身和数组、字符串、正则、日期等内置方法，没有文件、网络、定时器，也碰不到账本。限制 10 秒、步数、字符串长度和调用深度，在后台线程运行，正则卡死时从外面结束。不支持 class、async、模块和生成器。`test/fixtures/js_cases.json` 里的答案由 Node.js 生成。

AI 不可用时，有现成处理方法的文件仍可直接预览导入。文件和草稿只在本次打开 App 期间有效。
