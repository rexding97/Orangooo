import 'dart:convert';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../../core/utils/money.dart';
import '../../data/database/app_database.dart';
import '../../data/database/tables.dart';
import '../../data/media/media_store.dart';
import '../../data/repositories/attachment_repository.dart';
import '../../data/repositories/bill_repository.dart';
import '../../data/repositories/ledger_repository.dart';
import '../../data/repositories/refund_repository.dart';
import '../assistant_query_runner.dart';
import '../desensitize.dart';
import '../sandbox/js_sandbox.dart';
import 'import_file.dart';
import 'import_presets.dart';

/// 草稿里的一笔，已经对应到本机的分类、账户。
class ImportedBill {
  ImportedBill({
    required this.index,
    required this.table,
    required this.row,
    required this.type,
    required this.amountCents,
    required this.time,
    this.title = '',
    this.merchant = '',
    this.note = '',
    this.categoryId,
    this.categoryPath,
    this.accountId,
    this.accountName,
    this.memberId,
    this.memberName,
    this.tagIds = const [],
    this.tagNames = const [],
    this.originalCents = 0,
    this.refundCents = 0,
    this.refundAt,
    this.refundNote = '',
    this.reimburse = ReimburseStatus.none,
    this.reimbursedCents = 0,
    this.images = const [],
    this.skip = '',
  });

  /// 在草稿里的位置。
  final int index;

  /// 来自文件第几张表、第几行（从 1 数，和表格软件里看到的一样）。
  final int table;
  final int row;
  final BillType type;
  final int amountCents;
  final DateTime time;
  final String title;
  final String merchant;
  final String note;
  int? categoryId;
  String? categoryPath;
  final int? accountId;
  final String? accountName;
  final int? memberId;
  final String? memberName;
  final List<int> tagIds;
  final List<String> tagNames;
  final int originalCents;
  final int refundCents;
  final DateTime? refundAt;
  final String refundNote;
  final ReimburseStatus reimburse;
  final int reimbursedCents;
  final List<String> images;

  /// 不导入的原因；空表示要导入。
  final String skip;

  /// 金额在原表那一行里找不到来源：可能算错了，让用户看一眼。
  bool amountUnclear = false;

  /// 和账本里哪一笔重复。
  String duplicate = '';

  bool selected = true;

  /// 用户亲手勾过或取消过：AI 再改草稿也按用户的来。
  bool touched = false;
  void pick(bool value) {
    selected = value;
    touched = true;
  }

  /// 草稿重新生成后，靠它认出是不是同一笔。
  Object get key => (table, row, amountCents, title);

  int get netCents => type == BillType.income ? amountCents : amountCents - refundCents - reimbursedCents;
  bool get dateOnly => time.hour == 0 && time.minute == 0 && time.second == 0;
}

/// 一份文件的导入工作区：原始表格 + 改来改去的草稿。
///
/// AI 每一步写一段程序在隔离环境里改草稿，手机检查后把问题告诉它。账本只读，
/// 用户确认前不会写任何东西。
class ImportWorkspace {
  ImportWorkspace({required this.id, required this.file, required this.db, this.defaultMemberId});

  /// 对话里的编号，如 `f1`。
  final String id;
  final ImportFile file;
  final AppDatabase db;
  final int? defaultMemberId;

  /// 程序里的 `draft`，原样保留。
  List<Object?> _draft = [];
  List<ImportedBill> bills = [];
  Map<String, Object?> report = {};

  /// 用现成处理程序打的底；空表示没有现成的。
  String preset = '';
  bool committed = false;

  int get rowCount => file.tables.fold(0, (n, t) => n + t.rows.length);
  List<ImportedBill> get ready => [for (final b in bills) if (b.skip.isEmpty) b];
  List<ImportedBill> get chosen => [for (final b in ready) if (b.selected) b];

  static String _cell(String s) {
    final t = desensitizeText(s.replaceAll('\n', '⏎'));
    return t.length > 60 ? '${t.substring(0, 60)}…' : t;
  }

  /// 打开后先看一眼：有几张表、开头几行；认得的格式直接打好底稿。
  Future<Map<String, Object?>> open() async {
    for (var i = 0; i < file.tables.length && preset.isEmpty; i++) {
      for (final known in importPresets) {
        final at = headerRow(file.tables[i].rows, known.columns);
        if (at < 0) continue;
        final r = await run(known.code.replaceAll('TABLE', '$i').replaceAll('HEADER', '$at'));
        if (r['error'] == null) {
          preset = known.name;
          break;
        }
      }
    }
    return describe(withHead: true);
  }

  Map<String, Object?> describe({bool withHead = false}) => {
    'file': id,
    'name': file.name,
    'tables': [
      for (final (i, t) in file.tables.take(12).indexed)
        {
          'index': i,
          if (t.name.isNotEmpty) 'name': t.name,
          'rows': t.rows.length,
          if (withHead) 'first_rows': [for (final r in t.rows.take(preset.isEmpty ? 25 : 3)) r.take(40).map(_cell).toList()],
        },
    ],
    if (file.images.isNotEmpty) 'images_in_zip': file.images.length,
    if (preset.isNotEmpty) 'preset': '已按「$preset」的格式打好底稿，在 draft 里，接着处理报告里的问题就行',
    if (report.isNotEmpty) 'report': report,
  };

  /// 跑一段程序：成功就换上新草稿并重新检查，失败草稿不变。
  Future<Map<String, Object?>> run(String code) async {
    final names = await _Names.load(db);
    final result = await runJsSandbox(
      '$_helpers$code',
      globals: {
        'tables': [for (final t in file.tables) {'name': t.name, 'rows': t.rows}],
        'draft': _draft,
        'names': names.toJson(),
        'known': await _knownMerchants(names),
        'images': file.images.keys.toList(),
      },
      natives: const {'parseTime': _parseTime, 'money': _money},
      keep: const ['draft'],
    );
    final printed = desensitizeText(result.printed.trim());
    final out = <String, Object?>{
      if (printed.isNotEmpty)
        'printed': printed.length > 8000 ? '${printed.substring(0, 8000)}\n…（太长，后面省略了）' : printed,
    };
    if (result.error.isNotEmpty) {
      return {...out, 'error': _fixLine(result.error), 'note': '程序没跑完，draft 没有变'};
    }
    final next = result.values['draft'];
    if (next is! List) return {...out, 'error': 'draft 必须是数组，这次没有保存'};
    final changed = jsonEncode(next) != jsonEncode(_draft);
    _draft = next;
    if (changed) await _check(names);
    return {...out, if (changed) 'report': report else 'note': 'draft 没有变化'};
  }

  /// 报错的行号减去前面垫的辅助函数。
  static String _fixLine(String error) => error.replaceAllMapped(
    RegExp(r'第 (\d+) 行'),
    (m) => '第 ${int.parse(m[1]!) - '\n'.allMatches(_helpers).length} 行',
  );

  /// 用户在预览里改了分类：记到草稿上，AI 之后再改也不会丢。
  Future<void> setCategory(ImportedBill bill, String path) async {
    final raw = _draft[bill.index];
    if (raw is Map) raw['category'] = path;
    await _check(await _Names.load(db));
  }

  Future<Map<String, Object?>> _knownMerchants(_Names names) async {
    final items = await BillRepository(db).getBillList(start: DateTime(2000), end: DateTime(2101));
    final out = <String, Object?>{};
    // 按时间倒序，留最近一次的记法。
    for (final it in items) {
      final shop = it.bill.merchant.trim();
      if (shop.isEmpty || it.category == null || out.containsKey(shop) || out.length >= 3000) continue;
      out[shop] = {
        'category': names.matcher.catPath(it.category),
        'account': names.matcher.accountName(it.bill),
        'tags': [for (final t in it.tags) t.name],
      };
    }
    return out;
  }

  // -------------------------------------------------------------------------
  // 检查
  // -------------------------------------------------------------------------

  Future<void> _check(_Names names) async {
    final problems = <String, List<String>>{};
    final unknown = <String, Map<String, int>>{};
    final out = <ImportedBill>[];
    final choices = {for (final b in bills) if (b.touched) b.key: b.selected};
    for (final (i, raw) in _draft.indexed) {
      if (raw is! Map) {
        (problems['不是对象'] ??= []).add('draft[$i]');
        continue;
      }
      final b = _toBill(raw, i, names, problems, unknown);
      if (b == null) continue;
      out.add(b);
    }
    bills = out;
    final repeated = await _markDuplicates(out);
    for (final b in out) {
      final picked = choices[b.key];
      if (picked != null) b.pick(picked);
    }

    final ready = [for (final b in out) if (b.skip.isEmpty) b];
    final skipped = <String, int>{};
    for (final b in out) {
      if (b.skip.isNotEmpty) skipped[b.skip] = (skipped[b.skip] ?? 0) + 1;
    }
    String yuan(Iterable<int> cents) => formatCents(cents.fold(0, (a, b) => a + b));
    final expense = ready.where((b) => b.type == BillType.expense);
    final bare = <String, List<ImportedBill>>{};
    for (final b in ready.where((b) => b.categoryId == null)) {
      (bare['${b.type.name} | ${b.merchant} | ${b.title}'] ??= []).add(b);
    }
    final groups = bare.entries.toList()..sort((a, b) => b.value.length.compareTo(a.value.length));
    final months = <String, List<int>>{};
    for (final b in ready) {
      final m = months['${b.time.year}-${b.time.month.toString().padLeft(2, '0')}'] ??= [0, 0];
      m[0]++;
      if (b.type == BillType.expense) m[1] += b.amountCents;
    }
    // 每一行都要有去向：要么成了草稿，要么写明为什么不导入。
    // 文件里的金额是退款前还是退款后，同一份文件只会有一种；有的行加回退款、有的没加，一定有错。
    final gross = <int>[];
    final net = <int>[];
    for (final b in ready.where((b) => b.refundCents > 0 && b.table < file.tables.length)) {
      final cells = file.tables[b.table].rows.elementAtOrNull(b.row - 1) ?? const <String>[];
      final cents = [for (final c in cells) if (_toMoney(c) case final double n?) (n.abs() * 100).round()];
      final same = cents.where((c) => c == b.amountCents).length;
      // 全额退款时金额列和退款列一样：出现两次是退款前的，只出现一次、另一格是 0 就是退款后的。
      if (same >= (b.refundCents == b.amountCents ? 2 : 1)) {
        gross.add(b.row);
      } else if (cents.contains(b.amountCents - b.refundCents)) {
        net.add(b.row);
      }
    }
    if (gross.isNotEmpty && net.isNotEmpty) {
      String rows(List<int> l) => '第 ${l.take(5).join('、')} 行${l.length > 5 ? '等 ${l.length} 行' : ''}';
      problems['有退款的行处理得不一致'] = [
        '${rows(gross)}直接用了文件里的金额，${rows(net)}把退款加了回去。'
            '先弄清文件里的金额是退款前还是退款后（退款比金额大、金额是 0 却有退款，都说明是退款后的），再用同一种算法处理所有行',
      ];
    }
    // 每笔金额都要能在原表那一行里找到：原样写着，或者加上退款才等于它。
    final unclear = <ImportedBill>[];
    for (final b in ready.where((b) => b.table < file.tables.length)) {
      final cells = file.tables[b.table].rows.elementAtOrNull(b.row - 1) ?? const <String>[];
      final cents = {
        for (final m in _anyNumber.allMatches(cells.join(' ')))
          if (_toMoney(m.group(0)!) case final double n?) (n.abs() * 100).round(),
      };
      b.amountUnclear = !cents.contains(b.amountCents) &&
          !(b.refundCents > 0 && cents.contains(b.amountCents - b.refundCents));
      if (b.amountUnclear) unclear.add(b);
    }
    // 第一笔之前的是表头和说明，不算。
    final used = {for (final b in out) (b.table, b.row)};
    final firstRow = <int, int>{};
    for (final (t, r) in used) {
      firstRow.update(t, (v) => r < v ? r : v, ifAbsent: () => r);
    }
    final missing = [
      for (final MapEntry(key: t, value: first) in firstRow.entries)
        if (t < file.tables.length && first > 0)
          for (var r = first; r <= file.tables[t].rows.length; r++)
            if (!used.contains((t, r))) (t, r),
    ];
    report = {
      'draft': _draft.length,
      'will_import': ready.length,
      if (skipped.isNotEmpty) 'skipped': skipped,
      'expense_total': yuan(expense.map((b) => b.amountCents)),
      'income_total': yuan(ready.where((b) => b.type == BillType.income).map((b) => b.amountCents)),
      if (expense.any((b) => b.refundCents > 0)) 'refund_total': yuan(expense.map((b) => b.refundCents)),
      if (ready.any((b) => b.reimburse != ReimburseStatus.none))
        'reimburse_count': ready.where((b) => b.reimburse != ReimburseStatus.none).length,
      if (ready.any((b) => b.images.isNotEmpty)) 'image_count': ready.fold<int>(0, (n, b) => n + b.images.length),
      if (months.isNotEmpty && months.length <= 24)
        'by_month': {for (final k in months.keys.toList()..sort()) k: '${months[k]![0]} 笔，支出 ${formatCents(months[k]![1])}'},
      if (problems.isNotEmpty)
        'problems': {
          for (final e in problems.entries)
            e.key: e.key.contains('不一致')
                ? e.value.single
                : '${e.value.length} 笔，例如 ${e.value.take(3).join('；')}',
        },
      if (unclear.isNotEmpty)
        'amount_not_found_in_row': {
          'count': unclear.length,
          'examples': [
            for (final b in unclear.take(5))
              '第 ${b.row} 行 amount=${formatCents(b.amountCents)}${b.refundCents > 0 ? ' refund=${formatCents(b.refundCents)}' : ''}，'
                  '原行：${file.tables[b.table].rows.elementAtOrNull(b.row - 1)?.where((c) => c.isNotEmpty).take(10).map(_cell).join(' | ') ?? '没有这一行'}',
          ],
        },
      if (missing.isNotEmpty)
        'rows_not_in_draft': {
          'count': missing.length,
          'examples': [
            for (final (t, r) in missing.take(6)) '表 $t 第 $r 行：${file.tables[t].rows[r - 1].take(8).map(_cell).join(' | ')}',
          ],
        },
      if (unknown.isNotEmpty)
        'names_not_in_ledger': {
          for (final e in unknown.entries)
            e.key: {
              for (final v in (e.value.entries.toList()..sort((a, b) => b.value.compareTo(a.value))).take(60))
                v.key: v.value,
            },
        },
      if (groups.isNotEmpty)
        'no_category': {
          'count': groups.fold<int>(0, (n, g) => n + g.value.length),
          'groups (类型 | 商户 | 标题: 笔数)': {
            for (final g in groups.take(80)) _cell(g.key): g.value.length,
          },
          if (groups.length > 80) 'more_groups': groups.length - 80,
        },
      if (repeated > 0) 'already_in_ledger': '$repeated 笔和账本里已有的重复，默认不勾选',
      'examples': [
        for (final b in ready.take(2)) _preview(b),
      ],
    };
  }

  Map<String, Object?> _preview(ImportedBill b) => {
    'time': _timeText(b.time),
    'type': b.type.name,
    'amount': formatCents(b.amountCents),
    if (b.refundCents > 0) 'refund': formatCents(b.refundCents),
    'title': _cell(b.title),
    'merchant': _cell(b.merchant),
    'category': b.categoryPath,
    'account': b.accountName,
    'member': b.memberName,
    if (b.tagNames.isNotEmpty) 'tags': b.tagNames,
    if (b.note.isNotEmpty) 'note': _cell(b.note),
  };

  ImportedBill? _toBill(
    Map<Object?, Object?> raw,
    int index,
    _Names names,
    Map<String, List<String>> problems,
    Map<String, Map<String, int>> unknown,
  ) {
    String str(String k) => '${raw[k] ?? ''}'.trim();
    final table = (raw['table'] as num?)?.toInt() ?? 0;
    final row = (raw['row'] as num?)?.toInt() ?? 0;
    final skip = str('skip');
    final where = '第 $row 行';
    var ok = true;
    void bad(String why, Object? value) {
      ok = false;
      (problems[why] ??= []).add('$where：${value == null ? '空' : _cell('$value')}');
    }

    if (row <= 0) (problems['没写 row（原表第几行）'] ??= []).add('draft[$index]');
    int cents(String key, {bool required = false}) {
      final v = raw[key];
      if (v == null || v == '') {
        if (required) bad('$key 是空的', null);
        return 0;
      }
      final n = v is num ? v.toDouble() : _toMoney('$v');
      if (n == null || n < 0 || !n.isFinite || (required && n == 0)) {
        bad('$key 应该是大于 0 的数字', v);
        return 0;
      }
      return (n * 100).round();
    }

    final time = _toTime(str('time'));
    final checking = skip.isEmpty;
    if (!checking) {
      return ImportedBill(
        index: index,
        table: table,
        row: row,
        type: raw['type'] == 'income' ? BillType.income : BillType.expense,
        amountCents: raw['amount'] is num ? ((raw['amount']! as num) * 100).round() : 0,
        time: time ?? DateTime(2000),
        title: str('title'),
        merchant: str('merchant'),
        skip: skip,
      );
    }
    if (time == null) {
      bad('time 认不出（要写成 2026-12-03 12:30）', raw['time']);
    } else if (time.year < 2000 || time.isAfter(DateTime.now().add(const Duration(days: 2)))) {
      bad('time 不合理', raw['time']);
    }
    final type = switch (str('type')) {
      'expense' => BillType.expense,
      'income' => BillType.income,
      _ => null,
    };
    if (type == null) bad('type 只能是 expense 或 income', raw['type']);
    final amount = cents('amount', required: true);
    final refund = type == BillType.income ? 0 : cents('refund');
    if (refund > amount && amount > 0) bad('refund 比 amount 大', raw['refund']);
    final original = type == BillType.income ? 0 : cents('original');
    final status = switch (str('reimburse')) {
      '' || 'none' => ReimburseStatus.none,
      'pending' => ReimburseStatus.pending,
      'done' => ReimburseStatus.done,
      _ => null,
    };
    if (status == null) bad('reimburse 只能是 none / pending / done', raw['reimburse']);
    final reimbursed = status == ReimburseStatus.done
        ? (raw['reimbursed'] == null ? amount - refund : cents('reimbursed'))
        : 0;
    if (reimbursed > amount - refund) bad('reimbursed 比扣掉退款后的金额大', raw['reimbursed']);
    if (!ok) return null;

    void miss(String kind, String name) =>
        (unknown[kind] ??= {}).update(name, (n) => n + 1, ifAbsent: () => 1);
    Category? category;
    if (str('category').isNotEmpty) {
      category = names.category(str('category'), type!);
      if (category == null) miss('category', str('category'));
    }
    Account? account;
    if (str('account').isNotEmpty) {
      account = names.accounts[str('account')];
      if (account == null) miss('account', str('account'));
    }
    Member? member;
    if (str('member').isNotEmpty) {
      member = names.members[str('member')];
      if (member == null) miss('member', str('member'));
    }
    final tags = <Tag>{};
    for (final t in raw['tags'] is List ? raw['tags']! as List : const []) {
      final tag = names.tags['$t'.trim()];
      if (tag != null) {
        tags.add(tag);
      } else if ('$t'.trim().isNotEmpty) {
        miss('tags', '$t'.trim());
      }
    }
    return ImportedBill(
      index: index,
      table: table,
      row: row,
      type: type!,
      amountCents: amount,
      time: time!,
      title: str('title'),
      merchant: str('merchant'),
      note: str('note'),
      categoryId: category?.id,
      categoryPath: category == null ? null : names.matcher.catPath(category),
      accountId: account?.id,
      accountName: account?.name,
      memberId: member?.id ?? defaultMemberId,
      memberName: member?.name,
      tagIds: [for (final t in tags) t.id],
      tagNames: [for (final t in tags) t.name],
      originalCents: original > amount ? original : 0,
      refundCents: refund,
      refundAt: _toTime(str('refund_time')),
      refundNote: str('refund_note'),
      reimburse: status!,
      reimbursedCents: reimbursed,
      images: [
        for (final i in raw['images'] is List ? raw['images']! as List : const [])
          if (file.images.containsKey(p.basename('$i'.trim()))) p.basename('$i'.trim()),
      ],
    );
  }

  /// 和账本已有的比：同类型、金额相同，时间差两分钟内；只有日期的比同一天。
  /// 账本里的一笔只抵一次，同一天两杯一样的咖啡不会都算重复。
  Future<int> _markDuplicates(List<ImportedBill> all) async {
    final list = [for (final b in all) if (b.skip.isEmpty) b];
    if (list.isEmpty) return 0;
    final times = [for (final b in list) b.time]..sort();
    final existing = await BillRepository(db).getBillList(
      start: DateTime(times.first.year, times.first.month, times.first.day),
      end: DateTime(times.last.year, times.last.month, times.last.day + 1),
    );
    final taken = <int>{};
    var n = 0;
    bool sameDay(DateTime a, DateTime b) => a.year == b.year && a.month == b.month && a.day == b.day;
    bool atMidnight(DateTime d) => d.hour == 0 && d.minute == 0;
    for (final exact in [true, false]) {
      for (final b in list) {
        if (b.duplicate.isNotEmpty) continue;
        for (final e in existing) {
          final o = e.bill;
          if (taken.contains(o.id) || o.type != b.type) continue;
          if (o.amount != b.amountCents && (b.refundCents == 0 || o.amount != b.amountCents - b.refundCents)) continue;
          final close = o.occurredAt.difference(b.time).abs() < const Duration(minutes: 2);
          final loose = sameDay(o.occurredAt, b.time) &&
              (atMidnight(b.time) ||
                  atMidnight(o.occurredAt) ||
                  (b.merchant.isNotEmpty && o.merchant.trim() == b.merchant));
          if (!(exact ? close : loose)) continue;
          taken.add(o.id);
          b
            ..duplicate = '账本里已有：${_timeText(o.occurredAt)} ${o.title.trim().isEmpty ? o.merchant : o.title}'
            ..selected = false;
          n++;
          break;
        }
      }
    }
    return n;
  }

  // -------------------------------------------------------------------------
  // 入账
  // -------------------------------------------------------------------------

  /// 把勾选的写进账本（一次事务，要么全成要么全不成），再逐张存图片。返回账单 id。
  Future<List<int>> commit({
    MediaStore? mediaStore,
    Future<Uint8List> Function(Uint8List bytes)? shrink,
    void Function(int done, int total)? onImages,
  }) async {
    final list = chosen;
    if (committed || list.isEmpty) throw StateError(committed ? '这份文件已经导入过了' : '没有要导入的账单');
    final ledger = await LedgerRepository(db).getDefaultLedger();
    final repo = BillRepository(db);
    final refunds = RefundRepository(db);
    final ids = <int>[];
    await db.transaction(() async {
      for (final b in list) {
        final id = await repo.createBill(
          ledgerId: ledger.id,
          type: b.type,
          amountCents: b.amountCents,
          categoryId: b.categoryId,
          accountId: b.accountId,
          account: b.accountName ?? '',
          occurredAt: b.time,
          note: b.note,
          merchant: b.merchant,
          title: b.title,
          memberId: b.memberId,
          tagIds: b.tagIds,
          originalAmountCents: b.originalCents,
          discountAmountCents: b.originalCents > 0 ? b.originalCents - b.amountCents : 0,
        );
        if (b.refundCents > 0) {
          await refunds.addRefund(
            billId: id,
            amountCents: b.refundCents,
            occurredAt: b.refundAt ?? b.time,
            reason: b.refundNote,
          );
        }
        if (b.reimburse != ReimburseStatus.none) {
          await repo.updateReimbursement(
            billId: id,
            status: b.reimburse,
            reimbursedCents: b.reimburse == ReimburseStatus.done ? b.reimbursedCents : null,
          );
        }
        ids.add(id);
      }
    });
    committed = true;
    if (mediaStore != null) await _saveImages(list, ids, mediaStore, shrink, onImages);
    file.close();
    return ids;
  }

  Future<void> _saveImages(
    List<ImportedBill> list,
    List<int> ids,
    MediaStore mediaStore,
    Future<Uint8List> Function(Uint8List bytes)? shrink,
    void Function(int done, int total)? onImages,
  ) async {
    final total = list.fold<int>(0, (n, b) => n + b.images.length);
    var done = 0;
    for (final (i, b) in list.indexed) {
      final items = <NewAttachment>[];
      for (final name in b.images) {
        try {
          final raw = file.images[name]!();
          final bytes = shrink == null ? raw : await shrink(raw);
          final stored = await mediaStore.importBytes(
            bytes,
            extension: identical(bytes, raw) ? p.extension(name).toLowerCase() : '.jpg',
            kind: 'bill',
          );
          items.add(
            NewAttachment(
              sha256: stored.sha256,
              originalPath: stored.originalPath,
              thumbPath: stored.thumbPath,
              width: stored.width,
              height: stored.height,
              kind: 'bill',
            ),
          );
        } catch (_) {
          // 坏掉的图片跳过，账单照常导入。
        }
        onImages?.call(++done, total);
      }
      if (items.isNotEmpty) {
        await AttachmentRepository(db).addAttachments(
          ownerType: AttachmentOwnerType.bill,
          ownerId: ids[i],
          items: items,
        );
      }
    }
  }
}

/// 账本里真实存在的名称。
class _Names {
  _Names(this.categories, List<Tag> tagRows, List<Account> accountRows, List<Member> memberRows)
    : matcher = AssistantBillMatcher(categories: categories, tags: tagRows, accounts: accountRows),
      tags = {for (final t in tagRows) t.name: t},
      accounts = {for (final a in accountRows) if (!a.archived) a.name: a},
      members = {for (final m in memberRows) m.name: m};

  static Future<_Names> load(AppDatabase db) async => _Names(
    await (db.select(db.categories)..where((c) => c.deletedAt.isNull())).get(),
    await (db.select(db.tags)..where((t) => t.deletedAt.isNull())).get(),
    await (db.select(db.accounts)..where((a) => a.deletedAt.isNull())).get(),
    await (db.select(db.members)..where((m) => m.deletedAt.isNull())).get(),
  );

  final List<Category> categories;
  final AssistantBillMatcher matcher;
  final Map<String, Tag> tags;
  final Map<String, Account> accounts;
  final Map<String, Member> members;

  Category? category(String path, BillType type) {
    final want = path.replaceAll('／', '/').split('/').map((s) => s.trim()).join('/');
    final kind = type == BillType.income ? CategoryKind.income : CategoryKind.expense;
    final same = [for (final c in categories) if (c.kind == kind) c];
    return same.where((c) => matcher.catPath(c) == want).firstOrNull ??
        // 只写了二级名称、又不重名时也认。
        (same.where((c) => c.name == want).length == 1 ? same.firstWhere((c) => c.name == want) : null);
  }

  Map<String, Object?> toJson() => {
    'expense_categories': [for (final c in categories) if (c.kind == CategoryKind.expense) matcher.catPath(c)],
    'income_categories': [for (final c in categories) if (c.kind == CategoryKind.income) matcher.catPath(c)],
    'accounts': accounts.keys.toList(),
    'tags': tags.keys.toList(),
    'members': members.keys.toList(),
  };
}

String _two(int n) => n.toString().padLeft(2, '0');
String _timeText(DateTime d) =>
    '${d.year}-${_two(d.month)}-${_two(d.day)}${d.hour + d.minute + d.second == 0 ? '' : ' ${_two(d.hour)}:${_two(d.minute)}${d.second == 0 ? '' : ':${_two(d.second)}'}'}';

final _anyNumber = RegExp(r'\d[\d,]*(?:\.\d+)?');
final _timeRe = RegExp(
  r'(\d{4})\s*[-/.年]\s*(\d{1,2})\s*[-/.月]\s*(\d{1,2})\s*[日号]?(?:\D{0,6}?(上午|下午|晚上|中午|凌晨|AM|PM)?\s*(\d{1,2})\s*[:：时]\s*(\d{1,2})(?:\s*[:：分]\s*(\d{1,2}))?\s*(AM|PM)?)?',
  caseSensitive: false,
);

DateTime? _toTime(String s) {
  final compact = RegExp(r'^(\d{4})(\d{2})(\d{2})(?:\s*(\d{2})(\d{2})(\d{2})?)?$').firstMatch(s.trim());
  final m = compact ?? _timeRe.firstMatch(s);
  if (m == null) return null;
  int g(int i) => int.tryParse(m.group(i) ?? '') ?? 0;
  final (h0, mi, sec) = compact != null ? (g(4), g(5), g(6)) : (g(5), g(6), g(7));
  var h = h0;
  if (compact == null) {
    final half = '${m.group(4) ?? ''}${m.group(8) ?? ''}'.toUpperCase();
    if (const {'下午', '晚上', 'PM'}.contains(half) && h < 12) h += 12;
    if (const {'上午', '凌晨', 'AM'}.contains(half) && h == 12) h = 0;
  }
  final d = DateTime(g(1), g(2), g(3), h, mi, sec);
  return d.month == g(2) && d.day == g(3) && h < 24 && mi < 60 ? d : null;
}

double? _toMoney(String s) {
  var t = s.replaceAll(RegExp(r'[¥￥$,，\s元]|人民币|CNY|RMB', caseSensitive: false), '');
  // 会计写法：(12.50) 是负数。
  final negative = RegExp(r'^[(（].*[)）]$').hasMatch(t);
  if (negative) t = t.substring(1, t.length - 1);
  t = t.replaceFirst(RegExp('^[−–]'), '-');
  final n = double.tryParse(t);
  return n == null ? null : (negative ? -n : n);
}

/// 程序里的 parseTime(x)：各种写法 → `2026-12-03 12:30`；认不出是 null。
Object? _parseTime(List<Object?> a) {
  final d = a.isEmpty || a.first is! String ? null : _toTime(a.first! as String);
  return d == null ? null : _timeText(d);
}

/// 程序里的 money(x)：`¥1,234.50`、`(12.5)`、`-3` → 数字；认不出是 null。
Object? _money(List<Object?> a) => switch (a.firstOrNull) {
  final double n => n,
  final String s => _toMoney(s),
  _ => null,
};

/// 每段程序前面垫的辅助函数。
const _helpers = r'''
function objects(table, header) {
  const names = table.rows[header].map((h, i) => (h || "列" + (i + 1)).replace(/\s+/g, ""));
  return table.rows.slice(header + 1).map((r, i) => {
    const o = { _row: header + 2 + i };
    names.forEach((n, k) => { o[n] = (r[k] ?? "").trim(); });
    return o;
  });
}
function count(list, key) {
  const out = {};
  for (const x of list) { const k = String(typeof key === "function" ? key(x) : x[key]); out[k] = (out[k] || 0) + 1; }
  return Object.fromEntries(Object.entries(out).sort((a, b) => b[1] - a[1]));
}
''';
