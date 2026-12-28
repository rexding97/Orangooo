import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' show BooleanExpressionOperators;

import '../core/router/app_router.dart';
import '../core/services/gallery_service.dart';
import '../core/theme/theme_controller.dart';
import '../core/utils/money.dart';
import '../data/database/tables.dart';
import 'agent_actions.dart';
import 'agent_config_actions.dart';
import 'ai_import_job.dart';
import 'ai_time.dart';
import 'assistant_api.dart';
import 'bill_review.dart';

/// `app.run` 里处理「待核对」的事：截图认出来、还没记进账本的那些。
const Set<String> assistantPending = {
  'pending.update',
  'pending.merge',
  'pending.save',
  'pending.drop',
  'pending.open',
};

/// 跟着 `app.get` 的 pending 一起给 AI。
const assistantPendingHow =
    '这些还没记进账本，bill.query 查不到。都用 app.run，ids 写上面的 id，指全部就写 "all":true 代替 ids：\n'
    '{"do":"pending.update","ids":[1,2],"category":"一级/二级","account":"","member":"","add_tags":[],"remove_tags":[],"reimburse_status":"none|pending|done","skip":true} 直接改，只写要改的；skip 是记不记，true 不记、false 照样记。'
    '只改一笔时还能写 title、merchant、note、occurred_at、type（expense|income）、amount_cents，退款退到哪写 "refund_to":另一条的 id 或 "refund_bill_id":查到的账单 id。\n'
    '{"do":"pending.merge","ids":[1,2],"amount_cents":5800} 合成一笔，直接做；金额不写时手机会告诉你有哪几个可以用，问用户用哪个。\n'
    '{"do":"pending.save"} 记进账本，要用户确认；默认把能记的都记下、不记的丢掉、held 的留着；只记其中几笔就写 ids，其他的原样留着。\n'
    '{"do":"pending.drop","ids":[1]} 不要了，要用户确认。{"do":"pending.open"} 打开核对页让用户自己看。\n'
    '金额只能照用户说的写：held 说金额要核对的，把看到的几个数告诉用户，问清是哪个，再写 amount_cents（没错也要写一次才算核对过）；不要自己替用户定。'
    '用户让你改完就记下，这一轮就把 pending.update 和 pending.save 一起给，按顺序写。';

/// 能撤销的只在这次打开 App 期间；从时间起头，重开以后不会和以前的编号对上。
int _next = 1000 + DateTime.now().millisecondsSinceEpoch ~/ 1000 % 90000 * 10;
final _ids = Expando<int>();
final _undos = <int, Future<String> Function()>{};

int _idOf(AiDraftState d) => _ids[d] ??= _next++;

int _remember(Future<String> Function() undo) {
  _undos[_next] = undo;
  return _next++;
}

String _names(Iterable<ReviewEntry> list) {
  final names = [for (final e in list) e.title];
  return names.length <= 4 ? names.join('、') : '${names.take(3).join('、')} 等 ${names.length} 笔';
}

String _day(DateTime? t) => t == null ? '' : '${t.month}月${t.day}日';

String _held(BillReview review, ReviewEntry e) => switch (review.issueOf(e)) {
  ReviewIssue.amount => '金额要核对',
  ReviewIssue.category => '还没选分类',
  ReviewIssue.refundTarget => '还不知道退的是哪笔',
  ReviewIssue.refundTooMuch => '退得比原来那笔还多',
  null => '要退到的那笔还没弄好',
};

extension AssistantPending on AgentActionExecutor {
  Future<BillReview> _review() async {
    final ref = app?.ref ?? (throw const AgentActionException('现在看不到待核对的账'));
    await ref.read(aiJobsProvider.notifier).restored;
    final review = ref.read(billReviewProvider)([
      for (final job in ref.read(aiJobsProvider))
        if (job.reviewable) job,
    ]);
    if (review.jobs.isEmpty) throw const AgentActionException('现在没有待核对的账');
    await review.refresh();
    return review;
  }

  Future<Map<String, dynamic>> pendingBills() async {
    final BillReview review;
    try {
      review = await _review();
    } on AgentActionException catch (e) {
      return {'bills': const <Object>[], 'note': e.message};
    }
    return {
      'bills': [
        for (final e in review.entries)
          if (e.draft case final d)
            {
              'id': _idOf(d),
              'type': d.type,
              'title': e.title,
              'amount': formatCents(d.amountCents),
              if (d.discountCents > 0) 'discount': formatCents(d.discountCents),
              if (d.refundedCents > 0) 'refunded': formatCents(d.refundedCents),
              if (d.merchant.isNotEmpty) 'merchant': d.merchant,
              if (d.note.isNotEmpty) 'note': d.note,
              'time': ?d.occurredAt?.toIso8601String().substring(0, 16),
              'category': ?d.categoryPath,
              'account': ?d.accountName,
              'member': ?d.memberName,
              if (d.tagNames.isNotEmpty) 'tags': d.tagNames,
              if (d.reimbursement case final r?) 'reimburse_status': r.status.name,
              if (e.isRefund) 'refund_to': ?review.refundTargetOf(e)?.title,
              if (d.skip)
                'skip': d.duplicate != null || d.twin != null ? '像是记过了，不记' : '用户说不记'
              else if (review.isHeld(e))
                'held': [
                  _held(review, e),
                  if (d.needsAmountConfirm)
                    for (final i in d.amountCheck!.issues) i.message,
                ].join('；')
              else if (d.duplicate case final dup?)
                'maybe_recorded': dup.reason,
              if (!d.skip && !d.amountConfirmed) 'not_bill': ?d.amountCheck?.notBill?.message,
            },
      ],
      'how': assistantPendingHow,
    };
  }

  List<ReviewEntry> _pick(BillReview review, Map<String, dynamic> args) {
    final all = review.entries;
    final raw = args['ids'];
    if (raw is! List || raw.isEmpty) {
      if (args['all'] == true) return all;
      throw const AgentActionException('要写 ids，或者 "all":true');
    }
    final ids = <int>[];
    for (final rawId in raw) {
      final id = readAgentInt(rawId);
      if (id == null) throw const AgentActionException('ids 里只能是整数编号');
      if (!ids.contains(id)) ids.add(id);
    }
    return [
      for (final id in ids)
        all.where((e) => _ids[e.draft] == id).firstOrNull ??
            (throw AgentActionException('待核对里没有 $id 这条，先用 app.get 看 pending')),
    ];
  }

  Future<AgentPreparedAction> preparePending(AgentAction action, String what) async {
    final args = action.arguments;
    final review = await _review();
    AgentPreparedAction card(
      String summary, {
      String preview = '',
      List<AgentDiffLine> diff = const [],
      Map<String, dynamic> data = const {},
      bool direct = false,
      bool canUndo = true,
      String location = '',
    }) => AgentPreparedAction(
      action: action,
      summary: summary,
      preview: preview,
      diff: diff,
      normalized: {'do': what, ...data},
      direct: direct,
      canUndo: canUndo,
      location: location,
    );
    List<int> ids(Iterable<ReviewEntry> list) => [for (final e in list) _idOf(e.draft)];

    switch (what) {
      case 'pending.open':
        return card('打开待核对', direct: true, canUndo: false, location: AppRoutes.pending);
      case 'pending.update':
        final list = _pick(review, args);
        final (:diff, :data) = await _patch(review, list, args);
        return card(
          list.length == 1 ? '修改待核对的「${list.single.title}」' : '修改待核对的 ${list.length} 笔',
          preview: list.length == 1 ? '' : _names(list),
          diff: diff,
          data: {'ids': ids(list), ...data},
          direct: true,
        );
      case 'pending.merge':
        final list = _pick(review, args);
        if (list.length < 2) throw const AgentActionException('至少两条才能合成一笔');
        if (!BillReview.canMerge(list)) throw const AgentActionException('支出和收入不能合成一笔');
        final amounts = BillReview.mergeAmounts(list);
        final cents = args['amount_cents'] == null ? null : readAgentInt(args['amount_cents']);
        if (args['amount_cents'] != null && cents == null) {
          throw const AgentActionException('amount_cents 必须是整数（分）');
        }
        final amount = cents == null && amounts.length == 1
            ? amounts.single
            : amounts.where((a) => a.cents == cents).firstOrNull;
        if (amount == null) {
          throw AgentActionException('合成一笔用哪个金额要问用户：${[
            for (final a in amounts) '${formatCents(a.cents)}${a.sum ? '（加起来）' : ''}',
          ].join('、')}');
        }
        return card(
          '把 ${list.length} 笔合成一笔',
          preview: _names(list),
          diff: [AgentDiffLine('金额', '', formatCents(amount.cents, withSymbol: true))],
          data: {'ids': ids(list), 'cents': amount.cents, 'sum': amount.sum, 'seen': _seen(review, list)},
          direct: true,
        );
      case 'pending.drop':
        final list = _pick(review, args);
        return card(
          list.length == 1 ? '不要「${list.single.title}」了' : '这 ${list.length} 笔都不要了',
          preview: '还没记到账本里，从待核对里去掉。',
          diff: _lines(list),
          data: {'ids': ids(list), 'seen': _seen(review, list)},
        );
      default:
        final some = args['ids'] is List && (args['ids'] as List).isNotEmpty;
        final list = some ? _pick(review, args) : review.entries;
        final go = review.readyIn(list);
        final skipped = [for (final e in list) if (e.draft.skip) e];
        final held = [for (final e in list) if (!e.draft.skip && !go.any((g) => g.draft == e.draft)) e];
        if (go.isEmpty) {
          throw AgentActionException([
            '没有能记的',
            for (final e in held) '「${e.title}」${_held(review, e)}',
            if (skipped.isNotEmpty) '${_names(skipped)}标着不记，确定要记就先把 skip 改成 false',
          ].join('；'));
        }
        final total = {
          for (final (type, name) in [('expense', '支出'), ('income', '收入'), ('refund', '退款')])
            name: go.where((e) => e.draft.type == type).fold(0, (sum, e) => sum + e.draft.amountCents),
        };
        return card(
          '记下 ${go.length} 笔',
          preview: [
            [
              for (final MapEntry(key: name, value: cents) in total.entries)
                if (cents > 0) '$name ${formatCents(cents, withSymbol: true)}',
            ].join('，'),
            if (skipped.isNotEmpty) '不记：${_names(skipped)}',
            for (final e in held) '「${e.title}」${_held(review, e)}，先留着',
          ].join('\n'),
          diff: _lines(go),
          data: {if (some) 'ids': ids(list), 'seen': _seen(review, list, ready: go)},
        );
    }
  }

  /// 确认卡上逐笔列出来；太多了只列前面的，核对页里能看全。
  static List<AgentDiffLine> _lines(List<ReviewEntry> list) {
    const most = 12;
    return [
      for (final e in list.take(most))
        AgentDiffLine(
          '${switch (e.draft.type) { 'income' => '+', 'refund' => '退 ', _ => '' }}${formatCents(e.draft.amountCents)}',
          '',
          [e.title, ?e.draft.categoryPath, _day(e.draft.occurredAt)].where((s) => s.isNotEmpty).join(' · '),
        ),
      if (list.length > most) AgentDiffLine('', '', '还有 ${list.length - most} 笔，点下面逐笔看'),
    ];
  }

  /// 确认前后要是同一批、同样的内容。
  static String _seen(BillReview review, List<ReviewEntry> list, {List<ReviewEntry>? ready}) {
    final rows = <Object>[];
    for (final e in list) {
      final d = e.draft;
      final to = e.isRefund ? review.refundTargetOf(e) : null;
      rows.add([
        _idOf(d), d.toJson(const []), d.skip, d.memberId, d.accountId, d.categoryId, d.tagIds,
        e.imagePaths, if (d.refundTo != null) _idOf(d.refundTo!),
        to?.billId, to?.leftCents, if (to?.draft != null) _idOf(to!.draft!),
      ]);
    }
    return jsonEncode([rows, if (ready != null) [for (final e in ready) _idOf(e.draft)]]);
  }

  /// 把要改的对上本地的分类、账户等，记成可以直接写进草稿的样子。
  Future<({List<AgentDiffLine> diff, Map<String, dynamic> data})> _patch(
    BillReview review,
    List<ReviewEntry> list,
    Map<String, dynamic> args,
  ) async {
    final diff = <AgentDiffLine>[];
    final data = <String, dynamic>{};
    final one = list.length == 1 ? list.single : null;
    String text(String key) => '${args[key] ?? ''}'.trim();
    void put(String label, String? before, String after, Map<String, dynamic> change) {
      diff.add(AgentDiffLine(label, one == null ? '' : before ?? '', after.isEmpty ? '（空）' : after));
      data.addAll(change);
    }

    const single = ['title', 'merchant', 'note', 'occurred_at', 'type', 'amount_cents', 'refund_to', 'refund_bill_id'];
    if (one == null) {
      final extra = single.where((k) => args[k] != null).firstOrNull;
      if (extra != null) throw AgentActionException('$extra 一次只能改一笔');
    }
    if (text('type') case final type when type.isNotEmpty) {
      if (type != 'expense' && type != 'income') throw const AgentActionException('type 写 expense 或 income');
      if (one!.isRefund) throw const AgentActionException('这条是退款，不能改成别的');
      if (type != one.draft.type) {
        final name = {'expense': '支出', 'income': '收入'};
        put('收支', name[one.draft.type], name[type]!, {'type': type});
      }
    }
    final type = data['type'] ?? one?.draft.type;
    if (text('category') case final name when name.isNotEmpty) {
      final kinds = {
        for (final e in list)
          if (!e.isRefund) (type ?? e.draft.type) as String,
      };
      if (kinds.isEmpty) throw const AgentActionException('退款不用选分类');
      final kind = kinds.length == 1 ? kinds.single : null;
      final found =
          await findCategoryByName(name, kind: kind) ??
          (throw AgentActionException('${kind == 'income' ? '收入' : '支出'}分类里没有「$name」'));
      put('分类', one?.draft.categoryPath, found.path, {
        'category_id': found.category.id,
        'category_path': found.path,
        'category_kind': found.category.kind.name,
      });
      final left = list.where((e) => !e.isRefund && (type ?? e.draft.type) != found.category.kind.name).length;
      if (left > 0) diff.add(AgentDiffLine('没改', '', '$left 笔收支类型对不上'));
    }
    if (text('account') case final name when name.isNotEmpty) {
      final found = await findAccountByName(name) ?? (throw AgentActionException('找不到账户「$name」'));
      put('账户', one?.draft.accountName, found.name, {'account_id': found.id, 'account_name': found.name});
    }
    if (text('member') case final name when name.isNotEmpty) {
      final members = await (db.select(db.members)..where((m) => m.deletedAt.isNull() & m.name.equals(name))).get();
      final found = members.firstOrNull ?? (throw AgentActionException('找不到成员「$name」'));
      put('成员', one?.draft.memberName, found.name, {'member_id': found.id, 'member_name': found.name});
    }
    for (final (key, label) in [('add_tags', '加标签'), ('remove_tags', '去掉标签')]) {
      final raw = args[key];
      if (raw is! List || raw.isEmpty) continue;
      final tags = [
        for (final name in raw) await findTagByName('$name') ?? (throw AgentActionException('找不到标签「$name」')),
      ];
      diff.add(AgentDiffLine(label, '', tags.map((t) => t.name).join('、')));
      data[key] = [for (final t in tags) {'id': t.id, 'name': t.name}];
    }
    if (text('reimburse_status') case final raw when raw.isNotEmpty) {
      final status = ReimburseStatus.values.asNameMap()[raw];
      if (status == null) throw const AgentActionException('reimburse_status 只能是 none、pending、done');
      if (!list.any((e) => e.draft.type == 'expense')) throw const AgentActionException('只有支出能报销');
      put('报销', null, const {'none': '不报销', 'pending': '待报销', 'done': '已报销'}[raw]!, {'reimburse_status': raw});
    }
    if (args['skip'] case final bool skip) put('记不记', null, skip ? '不记' : '照样记', {'skip': skip});
    if (one != null) {
      final d = one.draft;
      for (final (key, label, now) in [('title', '标题', d.title), ('merchant', '商户', d.merchant), ('note', '备注', d.note)]) {
        if (args[key] is String) put(label, now, text(key), {key: text(key)});
      }
      if (args['occurred_at'] != null) {
        final at = parseAiTime(args['occurred_at']) ?? (throw const AgentActionException('occurred_at 写带时区的 ISO-8601'));
        String show(DateTime? t) => t == null ? '' : t.toString().substring(0, 16);
        put('时间', show(d.occurredAt), show(at), {'occurred_at': at.toIso8601String()});
      }
      if (args['amount_cents'] case final Object raw) {
        final cents = readAgentInt(raw);
        if (cents == null) throw const AgentActionException('amount_cents 必须是整数（分）');
        if (cents <= 0) throw const AgentActionException('amount_cents 要大于 0，单位是分');
        final same = cents == d.amountCents;
        put('金额', same ? null : formatCents(d.amountCents, withSymbol: true),
            '${formatCents(cents, withSymbol: true)}${same ? '，没错' : ''}', {'amount_cents': cents});
      }
      if (args['refund_to'] != null || args['refund_bill_id'] != null) {
        if (!one.isRefund) throw const AgentActionException('这条不是退款');
        if (args['refund_to'] != null) {
          final to = _pick(review, {'ids': [args['refund_to']]}).single;
          if (to.draft.type != 'expense') throw const AgentActionException('只能退到支出上');
          put('退的是', null, to.title, {'refund_to': _idOf(to.draft)});
        } else {
          final id = readAgentInt(args['refund_bill_id']);
          final bill = id == null
              ? null
              : await (db.select(db.bills)..where((b) => b.id.equals(id) & b.deletedAt.isNull())).getSingleOrNull();
          if (bill == null || bill.type != BillType.expense) {
            throw const AgentActionException('refund_bill_id 要写查到过的一笔支出');
          }
          put('退的是', null, bill.title.isNotEmpty ? bill.title : bill.merchant, {'refund_bill_id': bill.id});
        }
      }
    }
    if (data.isEmpty) throw const AgentActionException('没有写要改什么');
    return (diff: diff, data: data);
  }

  Future<AgentExecution> executePending(Map<String, dynamic> v) async {
    final review = await _review();
    final what = v['do'] as String;
    AgentExecution done(String text, [Future<String> Function()? undo]) => AgentExecution(
      cardSummary: text,
      observationSummary: text,
      undo: undo == null ? const {} : {'action': 'app.run', 'pending': _remember(undo)},
    );
    if (what == 'pending.open') return done('');
    final list = _pick(review, v['ids'] == null ? const {'all': true} : v);
    void checkPreview() {
      final current = v['ids'] == null ? review.entries : _pick(review, v);
      final ready = what == 'pending.save' ? review.readyIn(current) : null;
      if (_seen(review, current, ready: ready) != v['seen']) {
        throw const AgentActionException('待核对的账刚才变了，请再说一次');
      }
    }
    if (v.containsKey('seen')) checkPreview();

    switch (what) {
      case 'pending.update':
        final before = {for (final e in list) e.draft: e.draft.copy()};
        review.edit(() {
          for (final e in list) {
            _write(review, e.draft, v);
          }
        });
        await review.refresh();
        final after = {for (final d in before.keys) d: _shape(d)};
        final left = [for (final e in list) if (review.isHeld(e)) '「${e.title}」${_held(review, e)}'];
        return done(['已改好', ...left.take(3), if (left.length > 3) '还有 ${left.length - 3} 笔也没弄好'].join('；'), () async {
          final now = await _review();
          final mine = {
            for (final e in now.entries)
              if (after[e.draft] == _shape(e.draft)) e.draft,
          };
          final back = before.keys.where(mine.contains).toList();
          now.edit(() {
            for (final d in back) {
              d.restore(before[d]!);
            }
          });
          await now.refresh();
          final kept = before.length - back.length;
          if (back.isEmpty) throw const AgentActionException('后来又改过，或者已经记下了，没有动');
          return kept == 0 ? '已改回原样' : '已改回 ${back.length} 笔，$kept 笔后来又改过，没有动';
        });
      case 'pending.merge':
        final back = review.snapshot();
        final ReviewEntry to;
        try {
          to = await review.merge(list, (cents: v['cents'] as int, sum: v['sum'] as bool));
        } on StateError catch (e) {
          throw AgentActionException(e.message);
        }
        // 顺序和内容都没再变过才能拆回去，不然会把后来记下的又放回来。
        List<String> look(BillReview r) => [for (final e in r.entries) '${_idOf(e.draft)}${_shape(e.draft)}'];
        final after = look(review);
        return done('已合成一笔「${to.title}」', () async {
          final now = app!.ref.read(billReviewProvider)(review.jobs);
          if (look(now).join() != after.join()) throw const AgentActionException('后来又改过，或者已经记下了，拆不回去了');
          back();
          await now.refresh();
          return '已拆回原来的 ${list.length} 笔';
        });
      default:
        final drop = what == 'pending.drop';
        final skips = [for (final e in list) (e.draft, e.draft.skip, e.draft.skipChosen)];
        if (drop) review.setSkip(list, true);
        final ReviewSaved saved;
        try {
          saved = await review.save(only: v['ids'] == null ? null : list, checkPreview: drop ? null : checkPreview);
        } on AgentActionException {
          rethrow;
        } catch (e) {
          throw AgentActionException(BillReview.errorText(e));
        }
        final ref = app!.ref;
        final trash = TrashOriginals.pick(ref.read(sharedPreferencesProvider), saved.originals, null);
        if (trash.isNotEmpty) {
          unawaited(ref.read(galleryServiceProvider).trash([...trash]).catchError((Object _) => false));
        }
        return done(
          drop ? '已去掉 ${list.length} 笔' : '已记下 ${saved.count} 笔${saved.held > 0 ? '，还有 ${saved.held} 笔待核对' : ''}',
          () async {
            if (!saved.canUndo) throw const AgentActionException('后来又处理过别的待核对，放不回去了。要改的话到账单里改');
            try {
              await saved.undo();
            } on ReviewUndoConflict catch (e) {
              throw AgentActionException(e.toString());
            }
            if (drop) {
              for (final (d, skip, chosen) in skips) {
                d
                  ..skip = skip
                  ..skipChosen = chosen;
              }
            }
            await (await _review()).refresh();
            return drop ? '已放回待核对' : '已从账本里去掉，放回待核对';
          },
        );
    }
  }

  static void _write(BillReview review, AiDraftState d, Map<String, dynamic> v) {
    if (v['type'] case final String type when type != d.type) {
      d
        ..type = type
        ..categoryId = null
        ..categoryPath = null;
      if (type == 'income') {
        d
          ..originalAmountCents = 0
          ..discountCents = 0
          ..refundedCents = 0
          ..reimbursement = null;
      }
    }
    if (v['category_id'] case final int id when d.type == v['category_kind']) {
      d
        ..categoryId = id
        ..categoryPath = v['category_path'] as String;
    }
    if (v['account_id'] case final int id) {
      d
        ..accountId = id
        ..accountName = v['account_name'] as String;
    }
    if (v['member_id'] case final int id) {
      d
        ..memberId = id
        ..memberName = v['member_name'] as String;
    }
    final tags = {for (final (i, id) in d.tagIds.indexed) id: d.tagNames[i]};
    for (final t in v['add_tags'] as List? ?? const []) {
      tags[(t as Map)['id'] as int] = t['name'] as String;
    }
    for (final t in v['remove_tags'] as List? ?? const []) {
      tags.remove((t as Map)['id']);
    }
    d
      ..tagIds = [...tags.keys]
      ..tagNames = [...tags.values];
    if (v['reimburse_status'] case final String raw when d.type == 'expense') {
      final status = ReimburseStatus.values.byName(raw);
      d.reimbursement = status == ReimburseStatus.none ? null : DraftReimbursement(status: status);
    }
    if (v['skip'] case final bool skip) {
      d
        ..skip = skip
        ..skipChosen = true;
    }
    if (v['title'] case final String s) d.title = s;
    if (v['merchant'] case final String s) d.merchant = s;
    if (v['note'] case final String s) d.note = s;
    if (v['occurred_at'] case final String s) d.occurredAt = DateTime.parse(s);
    if (v['amount_cents'] case final int cents) d.setAmount(cents);
    if (v['refund_to'] case final int id) {
      d
        ..refundBillId = null
        ..refundTo = review.entries.firstWhere((e) => _ids[e.draft] == id).draft;
    }
    if (v['refund_bill_id'] case final int id) {
      d
        ..refundTo = null
        ..refundBillId = id;
    }
  }

  /// 用户看得到、改得到的内容；重新查重带来的变化不算改过。
  static String _shape(AiDraftState d) => '${d.toJson(const [])}${d.refundTo == null ? '' : _idOf(d.refundTo!)}';

  Future<String> undoPending(Map<String, dynamic> undo) async {
    final key = undo['pending'] as int;
    final back = _undos[key];
    if (back == null) throw const AgentActionException('重新打开过 App，这一步撤销不了了');
    final text = await back();
    _undos.remove(key);
    return text;
  }
}
