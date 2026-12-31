import 'dart:convert';

import '../../data/database/tables.dart';
import '../sync_engine.dart';
import '../sync_models.dart';
import '../sync_time.dart';

enum _T { ref, optRef, text, optText, integer, optInteger, real, flag, optFlag, date, optDate, oneOf, uuids }

class _Field {
  const _Field(this.type, {this.table = '', this.values = const {}});
  final _T type;
  final String table;
  final Set<String> values;
}

const _text = _Field(_T.text);
const _optText = _Field(_T.optText);
const _int = _Field(_T.integer);
const _optInt = _Field(_T.optInteger);
const _real = _Field(_T.real);
const _flag = _Field(_T.flag);

/// 后来才加的开关：升级前存下的记录里没有这一项，按没开算，不当成格式错。
const _optFlag = _Field(_T.optFlag);
const _date = _Field(_T.date);
const _optDate = _Field(_T.optDate);
_Field _ref(String table) => _Field(_T.ref, table: table);
_Field _optRef(String table) => _Field(_T.optRef, table: table);
_Field _oneOf(Iterable<Enum> values) =>
    _Field(_T.oneOf, values: {for (final v in values) v.name});
const _period = _Field(_T.oneOf, values: {'monthly', 'yearly'});
const _tracking = _Field(_T.oneOf, values: {'count', 'days'});
const _iconType = _Field(_T.oneOf, values: {'builtin', 'custom'});

/// 对端数据不可信：20 张表每个字段的类型白名单。
///
/// 本机导出和对端收到的都过一遍 [normalize]，同一份内容得到的结果逐字节相同，
/// 才能直接比较；多余的字段丢掉，缺字段或类型不对抛 [FormatException]。
abstract final class RecordSchema {
  static final Map<String, Map<String, _Field>> _tables = {
    'ledgers': {'name': _text, 'currency': _text},
    'members': {
      'ledger_uuid': _ref('ledgers'),
      'name': _text,
      'color_slot': _int,
      'sort_order': _int,
      'is_default': _flag,
    },
    'accounts': {
      'ledger_uuid': _ref('ledgers'),
      'name': _text,
      'kind': _oneOf(AccountKind.values),
      'note': _text,
      'member_uuid': _optRef('members'),
      'initial_balance': _int,
      'color_slot': _int,
      'sort': _int,
      'archived': _flag,
    },
    'categories': {
      'ledger_uuid': _ref('ledgers'),
      'parent_uuid': _optRef('categories'),
      'kind': _oneOf(CategoryKind.values),
      'name': _text,
      'icon_type': _iconType,
      'icon_ref': _text,
      'color_slot': _int,
      'sort': _int,
      'hidden': _flag,
    },
    'tags': {
      'ledger_uuid': _ref('ledgers'),
      'parent_uuid': _optRef('tags'),
      'name': _text,
      'emoji': _text,
      'color': _text,
      'color_slot': _int,
      'sort': _int,
    },
    'bills': {
      'ledger_uuid': _ref('ledgers'),
      'type': _oneOf(BillType.values),
      'amount': _int,
      'category_uuid': _optRef('categories'),
      'account': _text,
      'account_uuid': _optRef('accounts'),
      'occurred_at': _date,
      'note': _text,
      'merchant': _text,
      'title': _text,
      'member_uuid': _optRef('members'),
      'reimburse_status': _oneOf(ReimburseStatus.values),
      'reimbursed_amount': _int,
      'reimbursed_at': _optDate,
      'reimburse_note': _text,
      'recurring_rule_uuid': _optRef('recurring_rules'),
      'recurring_occurrence': _optText,
      'original_amount': _int,
      'discount_amount': _int,
      'excluded': _optFlag,
      // 不当成引用：主账单删了、还没到，这笔照样能写进去，只是当作没有关联。
      'main_uuid': _optText,
    },
    'bill_tags': {'bill_uuid': _ref('bills'), 'tag_uuid': _ref('tags')},
    'refunds': {
      'bill_uuid': _ref('bills'),
      'amount': _int,
      'occurred_at': _date,
      'reason': _text,
    },
    'attachments': {
      'owner_type': _oneOf(AttachmentOwnerType.values),
      // 指向哪张表由 owner_type 决定，见 [parents]。
      'owner_uuid': _ref(''),
      'sha256': _text,
      'width': _optInt,
      'height': _optInt,
      'sort_key': _real,
      'kind': _text,
    },
    'recurring_rules': {
      'ledger_uuid': _ref('ledgers'),
      'enabled': _flag,
      'frequency': _oneOf(RecurringFrequency.values),
      'every_n': _int,
      'start_date': _date,
      'end_date': _optDate,
      'last_occurrence': _optText,
      'type': _oneOf(BillType.values),
      'amount': _int,
      'category_uuid': _optRef('categories'),
      'account': _text,
      'account_uuid': _optRef('accounts'),
      'note': _text,
      'merchant': _text,
      'title': _text,
      'member_uuid': _optRef('members'),
      'tag_uuids': const _Field(_T.uuids),
    },
    'budgets': {
      'ledger_uuid': _ref('ledgers'),
      'category_uuid': _optRef('categories'),
      'period': _period,
      'amount': _int,
      'name': _text,
      'color_slot': _int,
      'sort': _int,
    },
    'savings_goals': {
      'ledger_uuid': _ref('ledgers'),
      'name': _text,
      'target_amount': _int,
      'deadline': _optDate,
      'note': _text,
      'color_slot': _int,
      'sort': _int,
      'archived': _flag,
    },
    'savings_entries': {
      'goal_uuid': _ref('savings_goals'),
      'amount': _int,
      'occurred_at': _date,
      'note': _text,
    },
    'item_types': {'ledger_uuid': _ref('ledgers'), 'name': _text, 'sort': _int},
    'items': {
      'ledger_uuid': _ref('ledgers'),
      'type_uuid': _optRef('item_types'),
      'name': _text,
      'brand': _text,
      'spec': _text,
      'unit': _text,
      'quantity': _int,
      'total_cost': _int,
      'purchased_at': _date,
      'channel': _text,
      'location': _text,
      'expiry_at': _optDate,
      'tracking_mode': _tracking,
      'used_count': _int,
      'target_cost': _int,
      'color_slot': _int,
      'sort': _int,
      'archived': _flag,
    },
    'item_logs': {
      'item_uuid': _ref('items'),
      'kind': _text,
      'delta_quantity': _int,
      'amount': _int,
      'unit_price': _int,
      'note': _text,
      'occurred_at': _date,
    },
    'ai_profiles': {
      'ledger_uuid': _ref('ledgers'),
      'owner_username': _text,
      'level': _text,
      'focus_json': _text,
      'custom_focus': _text,
      'auto_learn': _flag,
    },
    'ai_rules': {
      'ledger_uuid': _ref('ledgers'),
      'owner_username': _text,
      'text': _text,
      'kind': _text,
      'scope_type': _text,
      'scope_value': _text,
      'match_json': _text,
      'actions_json': _text,
      'enabled': _flag,
      'source': _text,
      'priority': _int,
      'hit_count': _int,
      'version': _int,
    },
    'ai_memories': {
      'ledger_uuid': _ref('ledgers'),
      'owner_username': _text,
      'merchant_key': _text,
      'kind': _text,
      'value_json': _text,
      'confidence': _real,
      'hit_count': _int,
      'state': _text,
    },
    'moments': {
      'ledger_uuid': _ref('ledgers'),
      'member_uuid': _optRef('members'),
      'occurred_at': _date,
      // 类型不设白名单：以后加收藏等类型时，新旧版本之间不必再升一次格式。
      'kind': _text,
      'title': _text,
      'body': _text,
      'mood': _text,
      'source': _text,
      'extra_json': _text,
    },
  };

  static const _maxText = 1 << 20;
  static const _maxInt = 1 << 53;
  static const _minSec = -62135596800; // 公元 1 年
  static const _maxSec = 253402300799; // 公元 9999 年
  static final _sha = RegExp(r'^[0-9a-f]{64}$');

  static bool knows(String table) => _tables.containsKey(table);

  static SyncRecord normalize(SyncRecord r) {
    final fields = _tables[r.table];
    if (fields == null || r.rev < 0 || r.rev > _maxInt || r.deviceId.length > 200) {
      throw const FormatException('记录格式不正确');
    }
    final data = <String, dynamic>{
      'created_at': _dateValue(r.data['created_at']),
      for (final MapEntry(:key, value: field) in fields.entries)
        key: _value(field, r.data[key]),
    };
    // 图片路径由 sha256 拼出来，这里不把关就可能写到别的目录。
    if (r.table == 'attachments' && !_sha.hasMatch(data['sha256'] as String) ||
        r.table == 'categories' &&
            data['icon_type'] == 'custom' &&
            !_sha.hasMatch(data['icon_ref'] as String) ||
        r.table == 'categories' && RegExp(r'[/\\]').hasMatch(data['icon_ref'] as String) ||
        data['parent_uuid'] == r.uuid ||
        r.table == 'bills' && data['main_uuid'] == r.uuid) {
      throw const FormatException('记录格式不正确');
    }
    return SyncRecord(
      table: r.table,
      uuid: r.uuid,
      rev: r.rev,
      updatedAt: _dateValue(r.updatedAt),
      deviceId: r.deviceId,
      deletedAt: r.deletedAt == null ? null : _dateValue(r.deletedAt),
      data: data,
    );
  }

  /// 这条记录引用的其他记录；都到齐了才能写。
  static List<(String, String)> parents(SyncRecord r) => [
    for (final MapEntry(:key, value: field) in _tables[r.table]!.entries)
      if (field.type == _T.ref || field.type == _T.optRef)
        if (r.data[key] case final String uuid)
          (
            r.table == 'attachments'
                ? SyncEngine.attachmentOwnerTable(r.data['owner_type'] as String)
                : field.table,
            uuid,
          ),
  ];

  /// 去掉指向已删除内容的引用，剩下的能完整写进一本空账本。备份用。
  ///
  /// 几部手机先后同步时会留下这种引用：账单在一部手机上删了，标签关联还在；或者分类删了，
  /// 另一部手机上还有账单用着它。必须有主人的记录（标签关联、退款、图片等）整条不要；
  /// 可以没有的引用（分类、成员等）只清空，记录留着。缺账本记录的不处理，那是备份真的坏了。
  static List<SyncRecord> dropDangling(List<SyncRecord> records) {
    var left = records;
    while (true) {
      final have = {for (final r in left) (r.table, r.uuid)};
      final next = <SyncRecord>[];
      for (final r in left) {
        final cleared = <String>[];
        var orphan = false;
        for (final MapEntry(:key, value: field) in _tables[r.table]!.entries) {
          if (field.type != _T.ref && field.type != _T.optRef || field.table == 'ledgers') continue;
          final uuid = r.data[key];
          if (uuid is! String || uuid.isEmpty) continue;
          final ownerType = r.data['owner_type'];
          final table = r.table != 'attachments'
              ? field.table
              : ownerType is String
              ? SyncEngine.attachmentOwnerTable(ownerType)
              : null;
          if (table == null || have.contains((table, uuid))) continue;
          field.type == _T.ref ? orphan = true : cleared.add(key);
        }
        if (orphan) continue;
        next.add(
          cleared.isEmpty
              ? r
              : SyncRecord.fromJson({
                  ...r.toJson(),
                  'data': {...r.data, for (final key in cleared) key: null},
                }),
        );
      }
      // 去掉一条可能让依附它的又没了主人（退款没了，退款的图也不要），直到不再变少。
      if (next.length == left.length) return next;
      left = next;
    }
  }

  static Object? _value(_Field f, Object? v) => switch (f.type) {
    _T.ref => v is String && v.isNotEmpty && v.length <= 200 ? v : _bad(),
    _T.optRef => v == null || v == ''
        ? null
        : v is String && v.length <= 200
        ? v
        : _bad(),
    _T.text => v is String && v.length <= _maxText ? v : _bad(),
    _T.optText => v == null || v is String && v.length <= _maxText ? v : _bad(),
    _T.integer => _isInt(v) ? v : _bad(),
    _T.optInteger => v == null || _isInt(v) ? v : _bad(),
    _T.real => v is num && v.isFinite ? v.toDouble() : _bad(),
    _T.flag => v is bool ? v : _bad(),
    _T.optFlag => v == null ? false : v is bool ? v : _bad(),
    _T.date => _dateValue(v),
    _T.optDate => v == null ? null : _dateValue(v),
    _T.oneOf => f.values.contains(v) ? v : _bad(),
    _T.uuids => v is List &&
            v.length <= 1000 &&
            v.every((e) => e is String && e.length <= 200)
        ? [...v]
        : _bad(),
  };

  static bool _isInt(Object? v) => v is int && v.abs() <= _maxInt;

  static String _dateValue(Object? v) {
    final time = v is String && v.length <= 40 ? DateTime.tryParse(v) : null;
    if (time == null) return _bad();
    final sec = (time.millisecondsSinceEpoch / 1000).floor();
    if (sec < _minSec || sec > _maxSec) return _bad();
    return isoFromEpochSeconds(sec);
  }

  static Never _bad() => throw const FormatException('记录格式不正确');

  // -------------------------------------------------------------------------
  // 内容比较
  // -------------------------------------------------------------------------

  /// 库存和使用次数由物品日志推算，各设备自己算，不参与任何比较。
  static const _derived = {'items': {'quantity', 'used_count'}};

  /// 变了也不值得打扰用户的字段。created_at 是因为两台手机各自生成同一期周期账单，
  /// is_default 是因为它表示「本机的我」，两台手机本来就不同。
  static const _quiet = {'created_at', 'sort', 'sort_order', 'hit_count', 'is_default'};

  /// 同一时间戳下比较内容用：固定字段顺序的文本。
  static String canonical(SyncRecord r) => jsonEncode([
    r.updatedAt,
    r.deletedAt,
    r.rev,
    r.deviceId,
    for (final e in r.data.entries)
      if (!(_derived[r.table]?.contains(e.key) ?? false)) e.value,
  ]);

  /// 花费平时按流水重算，两版不同不用打扰用户。只在记不记冲突时忽略它：
  /// 旧版手动改的花费没有流水、算不出来，[canonical] 仍要靠它让各设备选同一版。
  static const _recounted = {'items': {'total_cost'}};

  /// 用户看得出来的内容是否不同。
  static bool differs(SyncRecord a, SyncRecord b) {
    String visible(SyncRecord r) => jsonEncode([
      for (final e in r.data.entries)
        if (!_quiet.contains(e.key) &&
            !(_derived[r.table]?.contains(e.key) ?? false) &&
            !(_recounted[r.table]?.contains(e.key) ?? false))
          e.value,
    ]);
    return visible(a) != visible(b);
  }
}
