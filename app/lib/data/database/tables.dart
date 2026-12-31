import 'package:drift/drift.dart';

/// 账单类型。
enum BillType { expense, income, transfer }

/// 分类的收支归属：支出分类与收入分类分开管理。
enum CategoryKind { expense, income }

/// 图片附件的归属对象（v10 起支持物品和存钱目标，v15 起支持时光记录）。
enum AttachmentOwnerType { bill, refund, item, savingsGoal, moment }

/// 报销状态：不报销 / 待报销 / 已报销。已报销金额像退款一样从净额里扣除。
enum ReimburseStatus { none, pending, done }

/// 周期记账的重复频率。
enum RecurringFrequency { daily, weekly, monthly, yearly }

/// 资产账户类型（v5）。
enum AccountKind { wechat, alipay, debit, credit, cash, other }

/// 所有表共用的字段，供增量同步使用：
/// `uuid` 是全局身份，`updatedAt` + `deviceId` + `rev` 用于冲突合并，
/// `deletedAt` 做软删除（同步时作为 tombstone 传播）。
mixin SyncColumns on Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get uuid => text().unique()();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();
  TextColumn get deviceId => text().withDefault(const Constant(''))();
  IntColumn get rev => integer().withDefault(const Constant(1))();
  DateTimeColumn get deletedAt => dateTime().nullable()();
}

/// 账本。默认一个账本，可多人共享同一账本。
class Ledgers extends Table with SyncColumns {
  TextColumn get name => text()();
  TextColumn get currency => text().withDefault(const Constant('CNY'))();
}

/// 成员（“我”“她”）。
class Members extends Table with SyncColumns {
  IntColumn get ledgerId => integer().references(Ledgers, #id)();
  TextColumn get name => text()();
  IntColumn get colorSlot => integer().withDefault(const Constant(0))();
  IntColumn get sortOrder => integer().withDefault(const Constant(0))();
  BoolColumn get isDefault => boolean().withDefault(const Constant(false))();
}

/// 资产账户（v5）：微信、支付宝、各张银行卡/信用卡、现金……
/// 账单通过 `accountId` 关联；`Bills.account` 文本保留为账户名快照（老数据 / 老客户端兼容）。
class Accounts extends Table with SyncColumns {
  IntColumn get ledgerId => integer().references(Ledgers, #id)();
  TextColumn get name => text()();
  TextColumn get kind =>
      textEnum<AccountKind>().withDefault(const Constant('other'))();
  /// 卡号后四位等辅助信息，例如「招行 1234」。
  TextColumn get note => text().withDefault(const Constant(''))();
  /// 账户归属成员；为空表示共用。
  IntColumn get memberId => integer().nullable()();
  /// 期初余额（分），为将来的资产统计预留；可为负（信用卡欠款）。
  IntColumn get initialBalance => integer().withDefault(const Constant(0))();
  IntColumn get colorSlot => integer().withDefault(const Constant(0))();
  IntColumn get sort => integer().withDefault(const Constant(0))();
  /// 停用的账户不出现在记账选择里，但历史账单照常显示。
  BoolColumn get archived => boolean().withDefault(const Constant(false))();
}

/// 分类，最多两级（`parentId` 为空是一级分类）。
/// `kind` 区分支出 / 收入分类，两套分类树互不混用。
class Categories extends Table with SyncColumns {
  IntColumn get ledgerId => integer().references(Ledgers, #id)();
  IntColumn get parentId => integer().nullable()();
  TextColumn get kind => textEnum<CategoryKind>().withDefault(const Constant('expense'))();
  TextColumn get name => text()();
  TextColumn get iconType => text().withDefault(const Constant('builtin'))();
  TextColumn get iconRef => text().withDefault(const Constant('other'))();
  IntColumn get colorSlot => integer().withDefault(const Constant(0))();
  IntColumn get sort => integer().withDefault(const Constant(0))();
  BoolColumn get hidden => boolean().withDefault(const Constant(false))();
}

/// 账单。`amount` 以“分”为单位的正整数存储。
class Bills extends Table with SyncColumns {
  IntColumn get ledgerId => integer().references(Ledgers, #id)();
  TextColumn get type => textEnum<BillType>()();
  IntColumn get amount => integer()();
  IntColumn get categoryId => integer().nullable()();
  TextColumn get account => text().withDefault(const Constant(''))();
  /// v5：关联的资产账户；为空时按 [account] 文本显示。
  IntColumn get accountId => integer().nullable()();
  DateTimeColumn get occurredAt => dateTime()();
  TextColumn get note => text().withDefault(const Constant(''))();
  TextColumn get merchant => text().withDefault(const Constant(''))();
  /// v6：可选的简短标题（如「生椰拿铁」）；为空时显示分类名。
  TextColumn get title => text().withDefault(const Constant(''))();
  IntColumn get memberId => integer().nullable().references(Members, #id)();

  // —— v4：报销 ——
  TextColumn get reimburseStatus =>
      textEnum<ReimburseStatus>().withDefault(const Constant('none'))();
  /// 已报销金额（分）；仅 reimburseStatus=done 时有意义，可小于账单金额（部分报销）。
  IntColumn get reimbursedAmount => integer().withDefault(const Constant(0))();
  DateTimeColumn get reimbursedAt => dateTime().nullable()();
  TextColumn get reimburseNote => text().withDefault(const Constant(''))();

  // —— v4：周期记账生成的账单 ——
  IntColumn get recurringRuleId => integer().nullable()();
  /// 这笔账对应的期次（本地日期 yyyy-MM-dd）。
  TextColumn get recurringOccurrence => text().nullable()();

  // —— v7：优惠（原价 / 优惠金额），`amount` 仍是优惠后的实付金额 ——
  /// 优惠前原价（分）；0 表示没有设置优惠。
  IntColumn get originalAmount => integer().withDefault(const Constant(0))();
  /// 优惠金额（分）；原价 − 优惠金额 = 实付金额。
  IntColumn get discountAmount => integer().withDefault(const Constant(0))();

  // —— v16：不计入收支、主从账单 ——
  /// 不计入收支：账单照常留着、能搜到，但不算进支出、收入、预算和统计。
  BoolColumn get excluded => boolean().withDefault(const Constant(false))();
  /// 主账单的 uuid；自己是主账单、或者没有关联时为空。只有一层：从账单不能再带从账单。
  /// 故意不做成外键：主账单删了、还没同步到，都当作没有关联，找回来就又连上了。
  TextColumn get mainUuid => text().nullable()();
}

/// 标签。
class Tags extends Table with SyncColumns {
  IntColumn get ledgerId => integer().references(Ledgers, #id)();
  /// v4：两级标签，`parentId` 为空是一级标签。
  IntColumn get parentId => integer().nullable()();
  TextColumn get name => text()();
  /// v8：自定义表情（留空时按名字/分类自动匹配默认表情）。
  TextColumn get emoji => text().withDefault(const Constant(''))();
  /// v9：自定义颜色（#RRGGBB；留空时按名字自动配色）。
  TextColumn get color => text().withDefault(const Constant(''))();
  IntColumn get colorSlot => integer().withDefault(const Constant(0))();
  IntColumn get sort => integer().withDefault(const Constant(0))();
}

class BillTags extends Table with SyncColumns {
  IntColumn get billId => integer().references(Bills, #id)();
  IntColumn get tagId => integer().references(Tags, #id)();
}

/// 图片附件。`ownerType` + `ownerId` 指向账单或退款。
/// 文件按 sha256 内容寻址存于应用私有目录，`sortKey` 控制显示顺序。
class Attachments extends Table with SyncColumns {
  TextColumn get ownerType => textEnum<AttachmentOwnerType>()();
  IntColumn get ownerId => integer()();
  TextColumn get sha256 => text()();
  TextColumn get originalPath => text()();
  TextColumn get thumbPath => text()();
  IntColumn get width => integer().nullable()();
  IntColumn get height => integer().nullable()();
  RealColumn get sortKey => real()();
  TextColumn get kind => text().withDefault(const Constant('other'))();
}

/// v4：周期记账规则。到期按模板自动生成账单。
///
/// 两台手机都会执行生成，为避免重复：生成账单的 uuid 必须由
/// `uuidV5(rule.uuid + occurrence)` 确定性计算，两边算出同一个 uuid，同步时按 LWW 合并成一笔。
class RecurringRules extends Table with SyncColumns {
  IntColumn get ledgerId => integer().references(Ledgers, #id)();
  BoolColumn get enabled => boolean().withDefault(const Constant(true))();
  TextColumn get frequency => textEnum<RecurringFrequency>()();
  /// 每隔几个周期，默认 1。
  IntColumn get everyN => integer().withDefault(const Constant(1))();
  /// 第一期日期（本地日期 00:00）；月/年频率按它的"日"重复，遇到小月取月末。
  DateTimeColumn get startDate => dateTime()();
  DateTimeColumn get endDate => dateTime().nullable()();
  /// 已生成到的最后一期（yyyy-MM-dd），仅作优化；去重以确定性 uuid 为准。
  TextColumn get lastOccurrence => text().nullable()();

  // 账单模板
  TextColumn get type => textEnum<BillType>()();
  IntColumn get amount => integer()();
  IntColumn get categoryId => integer().nullable()();
  TextColumn get account => text().withDefault(const Constant(''))();
  /// v5：模板关联的资产账户。
  IntColumn get accountId => integer().nullable()();
  TextColumn get note => text().withDefault(const Constant(''))();
  TextColumn get merchant => text().withDefault(const Constant(''))();
  /// v6：模板标题，生成的账单继承它。
  TextColumn get title => text().withDefault(const Constant(''))();
  IntColumn get memberId => integer().nullable()();
  /// 模板标签，直接存 tag uuid 的 JSON 数组（跨设备无需映射）。
  TextColumn get tagUuids => text().withDefault(const Constant('[]'))();
}

/// 退款，挂在原账单下；一笔账单可多次部分退款。
class Refunds extends Table with SyncColumns {
  IntColumn get billId => integer().references(Bills, #id)();
  IntColumn get amount => integer()();
  DateTimeColumn get occurredAt => dateTime()();
  TextColumn get reason => text().withDefault(const Constant(''))();
}


/// 预算（v7）。`categoryId` 为空表示总预算；`period` 为 monthly / yearly。
class Budgets extends Table with SyncColumns {
  IntColumn get ledgerId => integer().references(Ledgers, #id)();
  IntColumn get categoryId => integer().nullable()();
  TextColumn get period => text().withDefault(const Constant('monthly'))();
  IntColumn get amount => integer()();
  TextColumn get name => text().withDefault(const Constant(''))();
  IntColumn get colorSlot => integer().withDefault(const Constant(0))();
  IntColumn get sort => integer().withDefault(const Constant(0))();
}

/// 存钱计划目标（v7）。
class SavingsGoals extends Table with SyncColumns {
  IntColumn get ledgerId => integer().references(Ledgers, #id)();
  TextColumn get name => text()();
  IntColumn get targetAmount => integer()();
  DateTimeColumn get deadline => dateTime().nullable()();
  TextColumn get note => text().withDefault(const Constant(''))();
  IntColumn get colorSlot => integer().withDefault(const Constant(0))();
  IntColumn get sort => integer().withDefault(const Constant(0))();
  BoolColumn get archived => boolean().withDefault(const Constant(false))();
}

/// 存钱流水（v7）：存入为正、取出为负。
class SavingsEntries extends Table with SyncColumns {
  IntColumn get goalId => integer().references(SavingsGoals, #id)();
  IntColumn get amount => integer()();
  DateTimeColumn get occurredAt => dateTime()();
  TextColumn get note => text().withDefault(const Constant(''))();
}

/// 物品类型（v7），对应「类型管理」里的纸尿裤 / 衣服 / 奶瓶等。
class ItemTypes extends Table with SyncColumns {
  IntColumn get ledgerId => integer().references(Ledgers, #id)();
  TextColumn get name => text()();
  IntColumn get sort => integer().withDefault(const Constant(0))();
}

/// 物品（v7）。`trackingMode`：count = 按使用次数算次均成本；days = 按陪伴天数算日均成本。
class Items extends Table with SyncColumns {
  IntColumn get ledgerId => integer().references(Ledgers, #id)();
  IntColumn get typeId => integer().nullable()();
  TextColumn get name => text()();
  TextColumn get brand => text().withDefault(const Constant(''))();
  TextColumn get spec => text().withDefault(const Constant(''))();
  TextColumn get unit => text().withDefault(const Constant('件'))();
  /// 当前库存数量。
  IntColumn get quantity => integer().withDefault(const Constant(1))();
  /// 累计花费（分），买入会累加。
  IntColumn get totalCost => integer().withDefault(const Constant(0))();
  DateTimeColumn get purchasedAt => dateTime()();
  TextColumn get channel => text().withDefault(const Constant(''))();
  TextColumn get location => text().withDefault(const Constant(''))();
  DateTimeColumn get expiryAt => dateTime().nullable()();
  TextColumn get trackingMode => text().withDefault(const Constant('count'))();
  /// 累计使用次数（按次统计）。
  IntColumn get usedCount => integer().withDefault(const Constant(0))();
  /// 目标次均 / 日均成本（分）；0 表示未设置。
  IntColumn get targetCost => integer().withDefault(const Constant(0))();
  IntColumn get colorSlot => integer().withDefault(const Constant(0))();
  IntColumn get sort => integer().withDefault(const Constant(0))();
  BoolColumn get archived => boolean().withDefault(const Constant(false))();
}

/// 物品日志（v7）：创建、买入、使用、调整。
class ItemLogs extends Table with SyncColumns {
  IntColumn get itemId => integer().references(Items, #id)();
  /// create / buy / use / adjust。
  TextColumn get kind => text().withDefault(const Constant('buy'))();
  IntColumn get deltaQuantity => integer().withDefault(const Constant(0))();
  /// 本次花费（分）；买入时为正，其余可为 0。
  IntColumn get amount => integer().withDefault(const Constant(0))();
  /// 均价（分）；买入时为 本次花费 / 数量。
  IntColumn get unitPrice => integer().withDefault(const Constant(0))();
  TextColumn get note => text().withDefault(const Constant(''))();
  DateTimeColumn get occurredAt => dateTime()();
}

/// 时光记录（v15）：一句话、几张照片或一条收藏都是一条，按发生的那天出现在时光里。
///
/// 和账单一样属于账本，随账本同步和备份，账本成员都能看到。图片挂在 [Attachments]
/// 上（`ownerType = moment`）。当天的账单不存在这里，时光页按天把两边拼在一起。
class Moments extends Table with SyncColumns {
  IntColumn get ledgerId => integer().references(Ledgers, #id)();
  /// 谁记的。成员被删掉以后留空。
  IntColumn get memberId => integer().nullable().references(Members, #id)();
  DateTimeColumn get occurredAt => dateTime()();
  /// note（手写的）。以后的收藏等类型也用这一列区分，不认识的类型按 note 显示。
  TextColumn get kind => text().withDefault(const Constant('note'))();
  TextColumn get title => text().withDefault(const Constant(''))();
  TextColumn get body => text().withDefault(const Constant(''))();
  TextColumn get mood => text().withDefault(const Constant(''))();
  /// 从哪来的（应用包名等），手写的为空。
  TextColumn get source => text().withDefault(const Constant(''))();
  /// 以后要加的内容先放这里，不必每次都改同步格式。
  TextColumn get extraJson => text().withDefault(const Constant('{}'))();
}

/// 待推送队列：任何业务表写入（非远端应用）都会由触发器登记到这里。
class SyncOutbox extends Table {
  TextColumn get tableKey => text().named('table_name')();
  TextColumn get rowUuid => text().named('row_uuid')();

  @override
  Set<Column> get primaryKey => {tableKey, rowUuid};
}

/// 同步元数据（服务地址、口令、游标、applying_remote 标记等）。
class SyncMeta extends Table {
  TextColumn get key => text()();
  TextColumn get value => text()();

  @override
  Set<Column> get primaryKey => {key};
}

/// 硬删除墓碑：BEFORE DELETE 触发器写入，推送后生成 deleted_at 记录。
class SyncTombstones extends Table {
  TextColumn get tableKey => text().named('table_name')();
  TextColumn get rowUuid => text().named('row_uuid')();
  IntColumn get deletedAt => integer().named('deleted_at')();

  @override
  Set<Column> get primaryKey => {tableKey, rowUuid};
}

/// AI 识别偏好（v10）。每个账本下每个用户一条；随账本同步。
class AiProfiles extends Table with SyncColumns {
  IntColumn get ledgerId => integer().references(Ledgers, #id)();
  TextColumn get ownerUsername => text().withDefault(const Constant(''))();
  /// simple / standard / detailed。
  TextColumn get level => text().withDefault(const Constant('standard'))();
  /// 旧版「关注点」JSON 数组；界面已移除，列保留以兼容同步与备份。
  TextColumn get focusJson => text().withDefault(const Constant('[]'))();

  /// 用户自己写给 AI 的要求（设置里的「我的要求」），每次识别都带上。
  TextColumn get customFocus => text().withDefault(const Constant(''))();

  /// 「AI 记忆」总开关：关掉后不学新的，也不把历史账单、记住的商户和自动总结发给 AI。
  BoolColumn get autoLearn => boolean().withDefault(const Constant(true))();
}

/// 用户教给 AI 的识别规则（v10）；`ownerUsername` 为空表示两人共用。
class AiRules extends Table with SyncColumns {
  IntColumn get ledgerId => integer().references(Ledgers, #id)();
  TextColumn get ownerUsername => text().withDefault(const Constant(''))();
  TextColumn get ruleText => text()();
  /// classify / note_style / defaults / general。
  TextColumn get kind => text().withDefault(const Constant('general'))();
  /// personal / ledger。
  TextColumn get scopeType => text().withDefault(const Constant('personal'))();
  TextColumn get scopeValue => text().withDefault(const Constant(''))();
  /// {"keywords":[...],"merchant":"..."}。
  TextColumn get matchJson => text().withDefault(const Constant('{}'))();
  /// {"category":"","tags":[],"account":"","title_mode":"","note_style":""}。
  TextColumn get actionsJson => text().withDefault(const Constant('{}'))();
  BoolColumn get enabled => boolean().withDefault(const Constant(true))();
  /// user / learned / imported。
  TextColumn get source => text().withDefault(const Constant('user'))();
  IntColumn get priority => integer().withDefault(const Constant(100))();
  IntColumn get hitCount => integer().withDefault(const Constant(0))();
  IntColumn get version => integer().withDefault(const Constant(1))();
}

/// 从用户纠错中学到的商户习惯（v10）；`ownerUsername` 为空表示共用。
class AiMemories extends Table with SyncColumns {
  IntColumn get ledgerId => integer().references(Ledgers, #id)();
  TextColumn get ownerUsername => text().withDefault(const Constant(''))();
  TextColumn get merchantKey => text()();
  TextColumn get kind => text().withDefault(const Constant('merchant'))();
  /// {"category":"","tags":[],"account":"","title":"","note_style":""}。
  TextColumn get valueJson => text().withDefault(const Constant('{}'))();
  RealColumn get confidence => real().withDefault(const Constant(0.5))();
  IntColumn get hitCount => integer().withDefault(const Constant(0))();
  /// active / hidden。
  TextColumn get state => text().withDefault(const Constant('active'))();
}

/// 规则/偏好的本地版本快照（v10，不同步，只保留最近 20 版）。
class AiRuleVersions extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get ruleUuid => text()();
  IntColumn get version => integer()();
  TextColumn get snapshotJson => text()();
  TextColumn get source => text().withDefault(const Constant('save'))();
  DateTimeColumn get createdAt => dateTime()();
}

/// AI 填好的原始草稿（v12，不同步）：每日总结拿它和账单现在的内容对比，看用户改了什么。
@DataClassName('AiBillDraft')
class AiBillDrafts extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get billUuid => text().unique()();
  /// AI 填的内容；总结过之后换成当时账单的内容，避免同一处改动反复学。
  TextColumn get baselineJson => text()();
  DateTimeColumn get createdAt => dateTime()();
}

/// AI 助手的对话（v13，不同步，只在本机，保留最近 200 条）。
@DataClassName('AssistantMessageRow')
class AssistantMessages extends Table {
  IntColumn get id => integer()();
  TextColumn get bodyJson => text()();

  @override
  Set<Column> get primaryKey => {id};
}

/// 账本 Agent 操作日志（v10，不同步，本地保留最近 200 条）。
class AiActionLogs extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get messageId => text()();
  TextColumn get actionId => text()();
  TextColumn get name => text()();
  TextColumn get risk => text()();
  TextColumn get argsJson => text().withDefault(const Constant('{}'))();
  TextColumn get argsHash => text()();
  TextColumn get previewJson => text().withDefault(const Constant('{}'))();
  TextColumn get undoJson => text().withDefault(const Constant('{}'))();
  /// pending / done / undone / failed。
  TextColumn get status => text().withDefault(const Constant('pending'))();
  TextColumn get error => text().withDefault(const Constant(''))();
  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get executedAt => dateTime().nullable()();
  DateTimeColumn get undoneAt => dateTime().nullable()();
}

// ---------------------------------------------------------------------------
// v14：设备直连（都只在本机，不参与同步）
// ---------------------------------------------------------------------------

/// 每一行业务数据的版本，由触发器维护，只在设备直连的账本里写入。
class RowVersions extends Table {
  TextColumn get tableKey => text().named('table_name')();
  TextColumn get rowUuid => text().named('row_uuid')();

  /// 删除计数：偶数 = 存在，奇数 = 已删除。
  IntColumn get cl => integer()();
  TextColumn get hlc => text()();
  TextColumn get vv => text()();
  IntColumn get seq => integer()();

  @override
  Set<Column> get primaryKey => {tableKey, rowUuid};
}

/// 本机时钟与变更序号，只有 id=1 一行。
@DataClassName('P2pClockRow')
class P2pClock extends Table {
  // ignore: recursive_getters
  IntColumn get id => integer().check(id.equals(1))();
  TextColumn get replicaId => text()();
  IntColumn get wallMs => integer()();
  IntColumn get counter => integer()();
  IntColumn get seq => integer()();

  @override
  Set<Column> get primaryKey => {id};
}

/// 已配对的设备（由名单操作推算出来的结果）。
@DataClassName('P2pDeviceRow')
class P2pDevices extends Table {
  TextColumn get deviceId => text()();
  TextColumn get pubkey => text()();
  TextColumn get name => text()();
  TextColumn get memberUuid => text()();

  /// active / removed。
  TextColumn get status => text()();
  IntColumn get lastSeenMs => integer().nullable()();
  IntColumn get lastSyncMs => integer().nullable()();
  TextColumn get lastError => text().nullable()();

  @override
  Set<Column> get primaryKey => {deviceId};
}

/// 带签名的名单操作（添加 / 移除设备）。
@DataClassName('P2pMembershipOp')
class P2pMembershipLog extends Table {
  TextColumn get opId => text()();
  TextColumn get opJson => text()();
  IntColumn get tsMs => integer()();

  @override
  Set<Column> get primaryKey => {opId};
}

@DataClassName('P2pCursorRow')
class P2pCursors extends Table {
  TextColumn get deviceId => text()();
  TextColumn get replicaId => text()();
  IntColumn get receivedSeq => integer()();
  IntColumn get ackedSeq => integer()();

  @override
  Set<Column> get primaryKey => {deviceId};
}

/// 父记录还没到的远端记录。
@DataClassName('P2pDeferredRow')
class P2pDeferred extends Table {
  TextColumn get tableKey => text().named('table_name')();
  TextColumn get rowUuid => text().named('row_uuid')();
  TextColumn get recordJson => text()();

  @override
  Set<Column> get primaryKey => {tableKey, rowUuid};
}

/// 冲突里被盖掉的版本，可以找回。
@DataClassName('ConflictRow')
class ConflictHistory extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get tableKey => text().named('table_name')();
  TextColumn get rowUuid => text().named('row_uuid')();
  TextColumn get lostJson => text()();
  TextColumn get keptJson => text()();
  TextColumn get lostDevice => text()();
  IntColumn get createdMs => integer()();

  /// new / seen / restored。
  TextColumn get state => text()();
}
