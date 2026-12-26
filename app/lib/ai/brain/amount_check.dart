/// 核对 AI 报的金额：AI 只指出依据在哪一行，对不对由手机看原文决定。
///
/// 要在「把原价、优惠、实付凑平」之前做；凑平以后，读错的数字就看不出来了。
library;

import 'dart:math' as math;

enum AmountCheckLevel {
  ok,

  /// 标黄，不拦保存。
  warn,

  /// 标红，用户点一下确认才能保存。
  block,
}

/// 依据在第几张图的第几行（图从 0 数，行从 1 数）。
typedef LineRef = ({int image, int line});

class AmountIssue {
  const AmountIssue(this.level, this.code, this.message, {this.field = 'amount', this.cents});

  final AmountCheckLevel level;
  final String code;
  final String message;

  /// 该标哪一栏：amount / discount。
  final String field;

  /// 截图上另一处实付的数（分），用户可以直接选它。
  final int? cents;
}

class AmountCheck {
  const AmountCheck({this.issues = const [], this.sources = const [], this.formula = ''});

  final List<AmountIssue> issues;

  /// 金额的出处，用来裁原图。
  final List<LineRef> sources;

  /// 几个数算出来的金额，例如「50.00 + 50.00 = 100.00」；直接读到的为空。
  final String formula;

  /// AI 觉得这不像账单；照样填好了，只提醒。
  AmountIssue? get notBill => issues.where((i) => i.code == notBillCode).firstOrNull;
  static const notBillCode = 'not_bill';

  AmountCheckLevel get level =>
      issues.fold(AmountCheckLevel.ok, (l, i) => i.level.index > l.index ? i.level : l);

  Map<String, dynamic> toJson() => {
    'issues': [
      for (final i in issues)
        {'level': i.level.name, 'code': i.code, 'message': i.message, 'field': i.field, 'cents': ?i.cents},
    ],
    'sources': [
      for (final s in sources) [s.image, s.line],
    ],
    if (formula.isNotEmpty) 'formula': formula,
  };

  static AmountCheck? fromJson(Object? raw) {
    if (raw is! Map) return null;
    return AmountCheck(
      issues: [
        for (final i in raw['issues'] as List? ?? const [])
          if (i is Map)
            AmountIssue(
              AmountCheckLevel.values.asNameMap()['${i['level']}'] ?? AmountCheckLevel.warn,
              '${i['code']}',
              '${i['message']}',
              field: '${i['field'] ?? 'amount'}',
              cents: i['cents'] as int?,
            ),
      ],
      sources: [
        for (final s in raw['sources'] as List? ?? const [])
          if (s is List && s.length == 2 && s.every((v) => v is int))
            (image: s[0] as int, line: s[1] as int),
      ],
      formula: '${raw['formula'] ?? ''}',
    );
  }
}

/// 一张图的文字切成行。发给 AI 的行号和核对时用的行号都从这里来。
List<String> ocrLines(String text, {int maxRunes = 20000}) {
  final t = text.trim();
  final r = t.runes;
  return (r.length <= maxRunes ? t : String.fromCharCodes(r.take(maxRunes))).split('\n');
}

/// 模型写的行号：「0:12」，也容忍「图0-12」「[0,12]」。
List<LineRef> parseLineRefs(Object? raw) => [
  for (final v in raw is List ? raw : [?raw])
    if (RegExp(r'(\d+)\D+(\d+)').firstMatch('$v') case final m?)
      (image: int.parse(m.group(1)!), line: int.parse(m.group(2)!)),
];

final _dateTimeRe = RegExp(
  r'\d{4} ?[-/.年] ?\d{1,2} ?[-/.月] ?\d{1,2}日?|\d{1,2}月\d{1,2}日|\d{1,2}:\d{2}(?::\d{2})?|\d+(?:\.\d+)?%',
);
final _numberRe = RegExp(
  r'(?<![\d.A-Za-z])(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?(?![\d]|\.\d|,\d{3}|[A-Za-z*])',
);
final _payRe = RegExp(r'实付|实际支付|实际付款|支付金额|付款金额|应付|需付|已付|合计|总计|总额|到手|补贴后|退款金额|收款金额');

/// 「实付价」是单件的价，不是整单实付。
final _paidRe = RegExp(r'实付(?!价)|实际支付|实际付款|支付金额|付款金额');
final _notPaidRe = RegExp(r'原价|划线|市场价|吊牌|单价|已省|共省|节省|优惠|立减|共减|减免|/ ?(?:件|斤|个|份|次|瓶|盒|包|kg)');
final _wordRe = RegExp(r'[\u4e00-\u9fffA-Za-z]');

typedef _Hit = ({LineRef ref, int cents, bool money});

String _yuan(int cents) => (cents / 100).toStringAsFixed(2);

class AmountChecker {
  AmountChecker(List<String> texts) : _lines = [for (final t in texts) ocrLines(t)] {
    for (var i = 0; i < _lines.length; i++) {
      for (var j = 0; j < _lines[i].length; j++) {
        _hits.addAll(_numbers((image: i, line: j + 1)));
      }
    }
  }

  final List<List<String>> _lines;
  final _hits = <_Hit>[];

  /// 整批图里明确写成金额的（带 ¥、「元」或两位小数）只有一个数时，就是它。
  ({LineRef ref, int cents})? get onlyAmount {
    final found = <int, LineRef>{};
    final yuan = RegExp(r'[¥￥] ?[\d,.]+|[\d,.]+ ?元|\d\.\d\d(?!\d)');
    for (final h in _hits) {
      if (h.money && h.cents > 0 && yuan.hasMatch(_line(h.ref)!.replaceAll(_dateTimeRe, ' '))) {
        found.putIfAbsent(h.cents, () => h.ref);
      }
    }
    return found.length == 1 ? (ref: found.values.single, cents: found.keys.single) : null;
  }

  String? _line(LineRef r) =>
      r.image < _lines.length && r.line >= 1 && r.line <= _lines[r.image].length
      ? _lines[r.image][r.line - 1]
      : null;

  Iterable<_Hit> _numbers(LineRef ref) sync* {
    final line = _line(ref);
    if (line == null) return;
    final s = line.replaceAll(_dateTimeRe, ' ');
    final alone = !_wordRe.hasMatch(s);
    for (final m in _numberRe.allMatches(s)) {
      final v = m.group(0)!;
      final cents = (double.parse(v.replaceAll(',', '')) * 100).round();
      final before = s.substring(0, m.start).trimRight();
      final after = s.substring(m.end).trimLeft();
      yield (
        ref: ref,
        cents: cents,
        // 像金额：带 ¥ 或「元」、有两位小数、整行只有它，或跟在「实付」这类词后面。
        money:
            before.endsWith('¥') ||
            before.endsWith('￥') ||
            after.startsWith('元') ||
            RegExp(r'\.\d\d$').hasMatch(v) ||
            alone ||
            _payRe.hasMatch(before),
      );
    }
  }

  /// 这一行说的是什么；标签常常单独占一行，这时连上一行一起看。
  String _meaning(LineRef r) {
    final line = _line(r) ?? '';
    if (r.line < 2 || _payRe.hasMatch(line)) return line;
    final above = _line((image: r.image, line: r.line - 1))!;
    // 「实付款」下面一行是「共减¥20.00｜¥80.00」：自己有字，也要看上面的标签。
    final label = !above.contains(RegExp(r'\d')) && above.trim().runes.length <= 8;
    return label || !_wordRe.hasMatch(line) ? '$above $line' : line;
  }

  /// [amount]、[original]、[discount] 是模型原样报的数（分），没经过凑平。
  /// [images] 是这笔账用到的图；[onlyDraft] 表示这批图里只有这一笔账。
  AmountCheck check({
    required int amount,
    int original = 0,
    int discount = 0,
    List<LineRef> amountLines = const [],
    List<int> images = const [],
    bool onlyDraft = false,
    List<int> mergedAmounts = const [],
    String doubts = '',
    String notBill = '',
  }) {
    final issues = <AmountIssue>[
      if (notBill.isNotEmpty)
        AmountIssue(AmountCheckLevel.warn, AmountCheck.notBillCode, '可能不是账单：$notBill', field: 'bill'),
    ];
    if (amount <= 0) return AmountCheck(issues: issues);
    final scope = [
      for (final h in _hits)
        if (images.isEmpty || images.contains(h.ref.image)) h,
    ];
    final cited = {...amountLines}.where((r) => _line(r) != null).toList();
    var sources = <LineRef>[];
    var formula = '';

    final direct = [
      for (final r in cited)
        if (_numbers(r).any((h) => h.cents == amount)) r,
    ];
    final elsewhere = [
      for (final h in scope)
        if (h.money && h.cents == amount) h.ref,
    ];
    List<int>? parts;
    if (direct.isNotEmpty) {
      sources = [direct.first];
    } else if ((parts = _sum(cited, amount)) != null) {
      sources = cited;
      formula = '${parts!.map(_yuan).join(' + ')} = ${_yuan(amount)}';
    } else if (elsewhere.isNotEmpty) {
      sources = [elsewhere.first];
    } else if (original > 0 && discount > 0 && original - discount == amount) {
      final o = scope.where((h) => h.money && h.cents == original).firstOrNull;
      final d = scope.where((h) => h.money && h.cents == discount).firstOrNull;
      if (o != null && d != null) {
        sources = [o.ref, d.ref];
        formula = '${_yuan(original)} - ${_yuan(discount)} = ${_yuan(amount)}';
      }
    }

    if (sources.isEmpty) {
      issues.add(AmountIssue(AmountCheckLevel.block, 'not_found', '截图里没找到 ${_yuan(amount)}'));
    } else if (formula.isEmpty) {
      final meanings = {...direct, ...elsewhere}.map(_meaning).toList();
      final paid = meanings.any(_payRe.hasMatch);
      final other = !onlyDraft || paid
          ? null
          : scope
                .where((h) => h.money && h.cents != amount && _paidRe.hasMatch(_meaning(h.ref)))
                .firstOrNull;
      if (other != null) {
        sources = [...sources, other.ref];
        issues.add(
          AmountIssue(
            AmountCheckLevel.block,
            'other_paid',
            '还有一处实付 ${_yuan(other.cents)}',
            cents: other.cents,
          ),
        );
      } else if (!paid && meanings.every(_notPaidRe.hasMatch)) {
        issues.add(const AmountIssue(AmountCheckLevel.warn, 'not_paid_label', '可能是原价或单价'));
      }
    }

    final others = mergedAmounts.where((a) => a != amount).toSet();
    if (others.isNotEmpty) {
      issues.add(
        AmountIssue(AmountCheckLevel.warn, 'merged', '已合并 ${others.map(_yuan).join('、')}'),
      );
    }
    if (original > 0 && (original < amount || (discount > 0 && original - discount != amount))) {
      issues.add(
        AmountIssue(
          AmountCheckLevel.warn,
          'discount_mismatch',
          discount > 0
              ? '优惠对不上：原价 ${_yuan(original)}，减 ${_yuan(discount)}'
              : '原价 ${_yuan(original)} 比实付少',
          field: 'discount',
        ),
      );
    }
    if (doubts.isNotEmpty) {
      issues.add(AmountIssue(AmountCheckLevel.warn, 'ai_doubt', doubts));
    }
    return AmountCheck(issues: issues, sources: sources, formula: formula);
  }

  /// 每一行各取一个数，加起来正好等于 [amount]；行数太多时不试。
  List<int>? _sum(List<LineRef> refs, int amount) {
    if (refs.length < 2 || refs.length > 20) return null;
    var sums = <int, List<int>>{0: const []};
    for (final r in refs) {
      final numbers = {
        for (final h in _numbers(r))
          if (h.cents > 0) h.cents,
      };
      if (numbers.isEmpty) return null;
      final next = <int, List<int>>{};
      for (final e in sums.entries) {
        for (final n in numbers) {
          final s = e.key + n;
          if (s <= amount) next.putIfAbsent(s, () => [...e.value, n]);
        }
      }
      if (next.isEmpty || next.length > math.pow(10, 4)) return null;
      sums = next;
    }
    return sums[amount];
  }
}
