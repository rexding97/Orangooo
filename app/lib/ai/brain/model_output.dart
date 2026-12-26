import 'dart:convert';

import '../ai_import_models.dart';
import 'amount_check.dart';
import 'user_prompts.dart';

/// 检查并修正模型的输出：编出来的名称、不合理的金额、越界的图片都在这里挡掉。

Map<String, dynamic> decodeModelJson(String raw) {
  var s = raw.trim();
  if (s.startsWith('```')) {
    final nl = s.indexOf('\n');
    s = nl >= 0 ? s.substring(nl + 1) : s.substring(3);
    final end = s.lastIndexOf('```');
    if (end >= 0) s = s.substring(0, end);
  }
  final start = s.indexOf('{');
  final end = s.lastIndexOf('}');
  try {
    if (start >= 0 && end > start) {
      final decoded = jsonDecode(s.substring(start, end + 1));
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    }
  } on FormatException catch (_) {}
  throw const AiImportException('AI 返回格式不正确，请重试', code: 'llm_failed');
}

String _str(Object? v) => (v ?? '').toString().trim();
List<Object?> _list(Object? v) => v is List ? v : const [];

/// 模型偶尔把数字写成字符串或小数。
double _num(Object? v) => v is num ? v.toDouble() : (double.tryParse(_str(v)) ?? 0);
int _cents(Object? v) {
  final n = _num(v);
  return n.isFinite ? n.round() : 0;
}

String normalizeCategoryPath(Object? raw) =>
    _str(raw).replaceAll('／', '/').split('/').map((p) => p.trim()).join('/');

/// 上下文里真实存在的名称。
class AllowedNames {
  AllowedNames(Map<String, dynamic> context)
    : categories = {
        for (final key in ['expense_categories', 'income_categories'])
          for (final node in _list(context[key]).whereType<Map>())
            if (_str(node['name']).isNotEmpty) ...[
              _str(node['name']),
              for (final c in _list(node['children']))
                if (_str(c).isNotEmpty) '${_str(node['name'])}/${_str(c)}',
            ],
      },
      tags = {
        for (final node in _list(context['tags']).whereType<Map>()) ...[
          if (_str(node['name']).isNotEmpty) _str(node['name']),
          for (final c in _list(node['children']))
            if (_str(c).isNotEmpty) _str(c),
        ],
      },
      accounts = {
        for (final a in _list(context['accounts']).whereType<Map>())
          if (_str(a['name']).isNotEmpty) _str(a['name']),
      },
      members = {
        for (final m in _list(context['members']))
          if (_str(m).isNotEmpty) _str(m),
      };

  final Set<String> categories;
  final Set<String> tags;
  final Set<String> accounts;
  final Set<String> members;

  static String? _pick(Set<String> allowed, String name) => allowed.contains(name) ? name : null;
  String? category(Object? raw) => _pick(categories, normalizeCategoryPath(raw));
  String? account(Object? raw) => _pick(accounts, _str(raw));
  String? member(Object? raw) => _pick(members, _str(raw));
  List<String> tagList(Object? raw) => {
    for (final t in _list(raw))
      if (tags.contains(_str(t))) _str(t),
  }.toList();
}

final _rfc3339 = RegExp(r'^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$');

String? normalizeOccurredAt(Object? raw) {
  final v = _str(raw);
  final m = _rfc3339.firstMatch(v);
  if (m == null) return null;
  // Dart 会把 13 月、25 点自动进位，这里要求原样有效。
  final local = m.group(1)!;
  final parsed = DateTime.tryParse('${local}Z');
  return parsed != null && parsed.toIso8601String().startsWith(local) ? v : null;
}

const _titleMax = 12;
String _compare(String s) => s.trim().split(RegExp(r'\s+')).join(' ').toLowerCase();

/// 去掉商户名里括号标注的分店名，例如「示例咖啡（滨江店）」→「示例咖啡」。
String _withoutBranch(String s) {
  final b = StringBuffer();
  var depth = 0;
  for (final r in s.runes) {
    final ch = String.fromCharCode(r);
    if ('(（[【{｛<〈'.contains(ch)) {
      depth++;
    } else if (')）]】}｝>〉'.contains(ch)) {
      if (depth > 0) depth--;
    } else if (depth == 0) {
      b.write(ch);
    }
  }
  return b.toString().trim();
}

bool _isMerchantName(String title, String merchant) {
  final t = _compare(title);
  final m = _compare(merchant);
  if (t.isEmpty || m.isEmpty) return false;
  final core = _compare(_withoutBranch(merchant));
  return t == m || (core.isNotEmpty && t.contains(core));
}

/// 标题最多 12 个字，不能是店名；不合格时用备注的第一个短语。
String normalizeTitle(Object? raw, String merchant, String note) {
  final title = clipRunes(_str(raw), _titleMax);
  if (title.isNotEmpty && !_isMerchantName(_str(raw), merchant) && !_isMerchantName(title, merchant)) {
    return title;
  }
  final phrase = note
      .split(RegExp(r'[，,。.；;：:！!？?、\n\r\t]'))
      .map((p) => p.trim())
      .firstWhere((p) => p.isNotEmpty, orElse: () => '');
  return clipRunes(phrase, _titleMax);
}

const _kinds = {'payment', 'order', 'refund', 'product_photo', 'receipt', 'other'};

/// 识别结果：返回和 [AiRecognizeResponse.fromJson] 对应的结构。
Map<String, dynamic> validateRecognizeOutput(
  Map<String, dynamic> model,
  Map<String, dynamic> context,
  List<String> texts,
) {
  final names = AllowedNames(context);
  final count = texts.length;
  final kinds = <int, String>{};
  for (final m in _list(model['images']).whereType<Map>()) {
    final kind = _str(m['kind']).toLowerCase();
    kinds[_cents(m['index'])] = _kinds.contains(kind) ? kind : 'other';
  }
  List<int> indexesOf(Object? raw) => {
    for (final v in _list(raw).whereType<num>())
      if (v >= 0 && v < count) v.toInt(),
  }.toList();

  final drafts = <Map<String, dynamic>>[];
  final refundOf = <int?>[];
  final newIndex = <int, int>{};
  var zeroAmount = 0;
  final checker = texts.any((t) => t.trim().isNotEmpty) ? AmountChecker(texts) : null;
  final raw = _list(model['drafts']).whereType<Map>().toList();
  // 不管像不像账单，都填好让用户自己定，不能一笔都没有。
  final usable = raw.any((d) => _cents(d['amount_cents']) > 0);
  if (raw.isEmpty) {
    if (checker?.onlyAmount case (:final ref, :final cents)?) {
      raw.add({
        'type': 'expense',
        'amount_cents': cents,
        'amount_lines': ['${ref.image}:${ref.line}'],
        'image_indexes': [ref.image],
        'not_bill': 'AI 没认出来，只填了金额',
      });
    }
  }
  for (var i = 0; i < raw.length; i++) {
    final d = raw[i];
    final type = _str(d['type']).toLowerCase();
    final amount = _cents(d['amount_cents']);
    if (!const {'expense', 'income', 'refund'}.contains(type)) continue;
    if (amount <= 0 && (usable || drafts.isNotEmpty || type == 'refund')) {
      zeroAmount++;
      continue;
    }
    final expense = type == 'expense';
    var original = expense ? _cents(d['original_amount_cents']) : 0;
    var discount = expense ? _cents(d['discount_cents']) : 0;
    // 核对要用模型原样报的数，下面一凑平就看不出对不对得上了。
    final reported = _Reported(
      original: original,
      discount: discount,
      lines: parseLineRefs(d['amount_lines']),
      doubts: clipRunes(_str(d['amount_doubts']), 60),
      notBill: clipRunes(_str(d['not_bill']), 30),
    );
    if (original > amount) {
      discount = original - amount;
    } else if (discount > 0 && original <= 0) {
      original = amount + discount;
    } else {
      original = discount = 0;
    }
    final refunded = expense ? _cents(d['refunded_cents']).clamp(0, amount) : 0;
    final refundedAt = refunded > 0 ? normalizeOccurredAt(d['refunded_at']) : null;
    final merchant = _str(d['merchant']);
    final note = _str(d['note']);
    final confidence = _num(d['confidence']);
    newIndex[i] = drafts.length;
    final target = d['refund_of'];
    refundOf.add(type == 'refund' && target is num ? target.toInt() : null);
    drafts.add({
      'type': type,
      'amount_cents': amount,
      'original_amount_cents': original,
      'discount_cents': discount,
      if (refunded > 0) 'refunded_cents': refunded,
      'refunded_at': ?refundedAt,
      'occurred_at': normalizeOccurredAt(d['occurred_at']),
      'merchant': merchant,
      'title': normalizeTitle(d['title'], merchant, note),
      'note': note,
      'category': names.category(d['category']),
      'tags': names.tagList(d['tags']),
      'account': names.account(d['account']),
      'member': names.member(d['member']),
      'image_indexes': indexesOf(d['image_indexes']),
      'refund_of': null,
      'confidence': confidence.isFinite ? confidence.clamp(0.0, 1.0) : 0.0,
      'reason': _str(d['reason']),
      _reportedKey: reported,
    });
  }
  for (var i = 0; i < drafts.length; i++) {
    final target = newIndex[refundOf[i]];
    if (target != null && target != i) drafts[i]['refund_of'] = target;
  }
  final used = {for (final d in drafts) ...d['image_indexes'] as List<int>};
  var unassigned = [for (var i = 0; i < count; i++) if (!used.contains(i)) i];
  var out = drafts;
  if (_str(context['mode']).toLowerCase() == 'single' && drafts.isNotEmpty) {
    out = [_mergeIntoOne(drafts, unassigned)];
    unassigned = [];
  }
  if (context['ai'] is Map && aiLevel((context['ai'] as Map)['level']) == 'simple') {
    for (final d in out) {
      d
        ..['merchant'] = ''
        ..['title'] = ''
        ..['tags'] = <String>[]
        ..['original_amount_cents'] = 0
        ..['discount_cents'] = 0
        ..['note'] = clipRunes((d['note'] as String).split(RegExp(r'[\r\n]')).first.trim(), 40);
    }
  }
  for (final d in out) {
    final reported = d.remove(_reportedKey) as _Reported;
    if (checker == null) continue;
    final simple = context['ai'] is Map && aiLevel((context['ai'] as Map)['level']) == 'simple';
    d['amount_check'] = checker
        .check(
          amount: d['amount_cents'] as int,
          // 极简档不记优惠，也就不提醒优惠对不上。
          original: simple ? 0 : reported.original,
          discount: simple ? 0 : reported.discount,
          amountLines: reported.lines,
          images: d['image_indexes'] as List<int>,
          onlyDraft: out.length == 1,
          mergedAmounts: reported.merged,
          doubts: reported.doubts,
          notBill: reported.notBill,
        )
        .toJson();
  }
  return {
    if (zeroAmount > 0) 'zero_amount_drafts': zeroAmount,
    'images': [
      for (var i = 0; i < count; i++)
        {
          'index': i,
          'kind': kinds[i] ?? 'other',
          'ocr_chars': texts[i].runes.length,
        },
    ],
    'drafts': out,
    'unassigned_image_indexes': unassigned,
  };
}

const _reportedKey = '_reported';

/// 模型原样报的数，只在核对金额时用。
class _Reported {
  const _Reported({
    required this.original,
    required this.discount,
    required this.lines,
    required this.doubts,
    required this.notBill,
    this.merged = const [],
  });

  final int original;
  final int discount;
  final List<LineRef> lines;
  final String doubts;
  final String notBill;
  final List<int> merged;

  _Reported withMerged(List<int> amounts) => _Reported(
    original: original,
    discount: discount,
    lines: lines,
    doubts: doubts,
    notBill: notBill,
    merged: amounts,
  );
}

/// 用户说了是同一笔，模型还是拆成几条：以第一条非退款的为主合并。
Map<String, dynamic> _mergeIntoOne(List<Map<String, dynamic>> drafts, List<int> unassigned) {
  final found = drafts.indexWhere((d) => d['type'] != 'refund');
  final primary = found < 0 ? 0 : found;
  final out = {...drafts[primary], 'refund_of': null};
  final others = [for (var i = 0; i < drafts.length; i++) if (i != primary) drafts[i]];
  final lines = <String, String>{};
  for (final d in [out, ...others]) {
    for (final line in (d['note'] as String).split('\n').map((l) => l.trim())) {
      if (line.isNotEmpty) lines.putIfAbsent(_compare(line), () => line);
    }
  }
  out['image_indexes'] = {
    for (final d in [out, ...others]) ...d['image_indexes'] as List<int>,
    ...unassigned,
  }.toList();
  out[_reportedKey] = (out[_reportedKey] as _Reported).withMerged([
    for (final d in others)
      if (d['type'] != 'refund') d['amount_cents'] as int,
  ]);
  out['note'] = lines.values.join('\n');
  out['tags'] = {for (final d in [out, ...others]) ...d['tags'] as List<String>}.toList();
  for (final d in others) {
    final refunded = (out['refunded_cents'] as int? ?? 0) + (d['amount_cents'] as int);
    if (d['type'] == 'refund' && out['type'] == 'expense' && refunded <= (out['amount_cents'] as int)) {
      out['refunded_cents'] = refunded;
      if (out['refunded_at'] == null && d['occurred_at'] != null) {
        out['refunded_at'] = d['occurred_at'];
      }
    }
    for (final key in ['merchant', 'title']) {
      if ((out[key] as String).isEmpty) out[key] = d[key];
    }
    if (out['discount_cents'] == 0 && (d['discount_cents'] as int) > 0) {
      out['original_amount_cents'] = d['original_amount_cents'];
      out['discount_cents'] = d['discount_cents'];
    }
  }
  return out;
}
