import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/services/gallery_service.dart';
import '../../core/services/screenshot_capture_service.dart';
import '../../core/theme/theme_controller.dart';
import '../../core/utils/format.dart';
import '../../core/utils/money.dart';
import '../../data/providers.dart';
import '../ledgers/ledger_writable.dart';
import '../../ai/agent_actions.dart';
import '../../ai/ai_channel.dart';
import '../../ai/ai_import_job.dart';
import '../../ai/ai_import_models.dart';
import '../../ai/ai_server.dart';
import '../../ai/bill_review.dart';
import '../../ai/brain/amount_check.dart';

/// 悬浮团子点了对勾以后：人留在原来的应用里，这里在后台识别，把进度告诉团子。
///
/// 不放在首页里：这时 App 可能没有界面，甚至刚被拉起来，首页还没建。
class BackgroundCapture {
  BackgroundCapture({required this.ledger});

  /// 正在记账的那本账，每次现取，用户可能切换过。
  final ({String id, ProviderContainer container}) Function() ledger;

  StreamSubscription<CaptureSignal>? _signals;
  bool _busy = false;

  /// 团子现在归哪一次截图；旧任务之后的进度和结果都不能再改团子。
  String? _ticket;

  /// 每次识别在卡片上给用户看的是什么；点「记下」时内容要还是这样才记。
  final Map<String, ({String title, CaptureBrief brief})> _shown = {};
  bool _confirming = false;

  void start() {
    final service = ledger().container.read(screenshotCaptureServiceProvider);
    _signals = service.signals.listen((s) {
      if (s == CaptureSignal.submitted) unawaited(check());
      if (s == CaptureSignal.confirmed) unawaited(confirm());
    });
    // 引擎是被对勾拉起来的：通知早就发过了，自己去问。
    unawaited(check());
  }

  void dispose() => unawaited(_signals?.cancel());

  Future<void> check() async {
    if (_busy) return;
    _busy = true;
    try {
      final now = ledger();
      final service = now.container.read(screenshotCaptureServiceProvider);
      if (!await service.isCaptureSubmitted()) return;
      final blocked = await _blocked(now.container);
      if (blocked != null) {
        // 截图先不取，等用户点开，由首页接着处理。
        _ticket = null;
        await service.reportCapture(CaptureProgress.attention, title: blocked);
        return;
      }
      final ids = [
        for (final group in await service.consumePendingCapture())
          if (group.where((p) => File(p).existsSync()).take(AiImportMode.maxImages).toList() case final paths
              when paths.isNotEmpty)
            now.container.read(aiJobsProvider.notifier).start(paths),
      ];
      if (ids.isEmpty) {
        _ticket = null;
        await service.reportCapture(CaptureProgress.attention, title: '截图打不开了，请重新截');
        return;
      }
      // 团子只有一个，跟着最后那一次；前面的在首页的待核对里。
      unawaited(_follow(service, now.container, ids.last, captureTicket(now.id, ids.last)));
    } finally {
      _busy = false;
    }
  }

  /// 现在不能直接识别的原因；能识别返回 null。
  Future<String?> _blocked(ProviderContainer c) async {
    if (c.read(ledgerReadOnlyReasonProvider) != null) return '这本账现在不能记账';
    if (AiChannelSettings.load(c.read(sharedPreferencesProvider)).isCustom) return null;
    try {
      await c.read(aiServerProvider).open();
      return null;
    } on AiImportException catch (e) {
      return switch (e.code) {
        'needs_consent' => '第一次用 AI，要你同意',
        _ => '要先登录才能识别',
      };
    }
  }

  Future<void> _follow(ScreenshotCaptureService service, ProviderContainer c, int id, String ticket) async {
    _ticket = ticket;
    Future<void> report(CaptureProgress state, {String title = '', bool keep = true}) async {
      if (_ticket != ticket) return;
      await service.reportCapture(state, title: title, ticket: keep ? ticket : '');
    }

    Future<void> working() => report(CaptureProgress.working);
    await working();
    final end = Completer<AiJob?>();
    // 图多时要好一会儿：隔一阵报个平安，团子才不会当成没动静。
    final alive = Timer.periodic(const Duration(minutes: 1), (_) => unawaited(working()));
    final watch = c.listen(aiJobsProvider, (_, jobs) {
      final job = jobs.where((j) => j.id == id).firstOrNull;
      if (!end.isCompleted && !(job?.active ?? false)) end.complete(job);
    }, fireImmediately: true);
    final job = await end.future;
    watch.close();
    alive.cancel();
    if (job == null) return report(CaptureProgress.none, keep: false);
    final ready = job.status == AiJobStatus.ready;
    final title = ready ? captureTitle(job.drafts ?? const []) : null;
    if (title == null) {
      return report(
        CaptureProgress.attention,
        title: ready ? (job.drafts?.isEmpty ?? true ? '没找到账单' : '没认出金额，点我填') : '这次没认出来',
      );
    }
    CaptureBrief? brief;
    try {
      brief = (await _look(c, job)).brief;
    } catch (_) {
      // 查重没做成：不给直接记，点开还能核对。
    }
    if (_ticket != ticket) return;
    // 查的时候在 App 里处理掉了。
    if (!identical(c.read(aiJobsProvider.notifier).byId(id), job)) return report(CaptureProgress.none, keep: false);
    if (brief != null) _shown[ticket] = (title: title, brief: brief);
    await service.reportCapture(CaptureProgress.ready, title: title, ticket: ticket, brief: brief);
  }

  /// 查一遍重复和还缺什么，排成卡片上的内容。
  Future<({BillReview review, CaptureBrief brief})> _look(ProviderContainer c, AiJob job) async {
    final review = c.read(billReviewProvider)([job]);
    await review.refresh();
    // 单笔点开是「记一笔」，没认出账户时会带上默认的；直接记下也要一样，还要写在卡片上。
    if (review.entries case [final only] when !only.isRefund && only.draft.accountId == null) {
      final account = AgentActionExecutor.defaultAccountOf(
        c.read(sharedPreferencesProvider),
        await c.read(accountRepositoryProvider).getAccounts(includeArchived: false),
      );
      if (account != null) review.setAccount([only], account);
    }
    return (review: review, brief: _briefNow(c, review, job));
  }

  CaptureBrief _briefNow(ProviderContainer c, BillReview review, AiJob job) =>
      captureBrief(review, job, readOnly: c.read(ledgerReadOnlyReasonProvider) != null);

  /// 用户在悬浮卡片上点了「记下」：再查一遍，和卡片上写的一样才入账。
  Future<void> confirm() async {
    if (_confirming) return;
    _confirming = true;
    try {
      // 记着的时候又点了一次的，记完接着取。
      while (true) {
        final now = ledger();
        final service = now.container.read(screenshotCaptureServiceProvider);
        final ticket = await service.takeConfirmCapture();
        if (ticket == null) return;
        try {
          await _confirm(service, now.id, now.container, ticket);
        } catch (_) {
          // 没记进去，草稿还在待核对里。
          await service.answerConfirm(ticket, saved: false, title: '没记成，点开看看');
        }
      }
    } finally {
      _confirming = false;
    }
  }

  Future<void> _confirm(ScreenshotCaptureService service, String ledgerId, ProviderContainer c, String ticket) async {
    Future<void> refuse(String title, [CaptureBrief? brief]) =>
        service.answerConfirm(ticket, saved: false, title: title, brief: brief);

    final at = parseCaptureTicket(ticket);
    final shown = _shown[ticket];
    if (at == null || at.ledgerId != ledgerId) return refuse('换过账本了，点开看看');
    final jobs = c.read(aiJobsProvider.notifier);
    final job = jobs.byId(at.jobId);
    if (job == null) return refuse('这笔已经处理过了');
    if (job.viewing) return refuse('正在 App 里核对这笔');
    final (:review, :brief) = await _look(c, job);
    final title = captureTitle(job.drafts ?? const []) ?? '';
    if (shown == null || !brief.confirm || title != shown.title || !brief.sameAs(shown.brief)) {
      _shown[ticket] = (title: title, brief: brief);
      return refuse(title, brief);
    }
    final saved = await review.save(
      checkPreview: () {
        final same = ledger().id == ledgerId &&
            identical(jobs.byId(at.jobId), job) &&
            !job.viewing &&
            captureTitle(job.drafts ?? const []) == title &&
            _briefNow(c, review, job).sameAs(brief);
        if (!same) throw StateError('内容变了');
      },
    );
    _shown.remove(ticket);
    // 账已经记好了，后面的事没做成也不能说没记成。
    try {
      final prefs = c.read(sharedPreferencesProvider);
      await TrashOriginals.later(prefs, TrashOriginals.pick(prefs, saved.originals, null));
    } catch (_) {}
    await service.answerConfirm(ticket, saved: true, title: '已记下 $title');
  }
}

/// 卡片上最多摆几笔；再多看不全，要点开核对。
const _briefMax = 3;

/// 悬浮卡片上的内容。有一点拿不准就不给直接记，写明为什么要点开。
CaptureBrief captureBrief(BillReview review, AiJob job, {bool readOnly = false, DateTime? now}) {
  final all = review.entries;
  final today = now ?? DateTime.now();
  final lines = all.length == 1
      ? [_briefLine(all.single.draft, today)]
      : [
          for (final e in all.take(_briefMax))
            [
              '${e.isRefund ? '退款 ' : e.draft.type == 'income' ? '收入 ' : ''}¥${formatCents(e.draft.amountCents)}',
              e.title,
              if (e.draft.categoryPath case final path? when path.isNotEmpty) path,
            ].join(' · '),
          if (all.length > _briefMax) '还有 ${all.length - _briefMax} 笔',
        ];
  final hint = _briefHint(review, job, all, readOnly);
  return CaptureBrief(lines: [for (final l in lines) if (l.isNotEmpty) l], hint: hint, confirm: hint.isEmpty && all.isNotEmpty);
}

String _briefLine(AiDraftState d, DateTime now) {
  final merchant = d.merchant.trim(), title = d.title.trim();
  final at = d.occurredAt;
  return [
    if (d.type == 'income') '收入',
    if (merchant.isNotEmpty && title.isNotEmpty && title != merchant) title,
    if (d.categoryPath case final path? when path.isNotEmpty) path,
    if (d.accountName case final name? when name.isNotEmpty) name,
    at == null
        ? '没认出时间，按现在记'
        : at.year == now.year && at.month == now.month && at.day == now.day
        ? '今天 ${timeLabel(at)}'
        : '${at.year == now.year ? '' : '${at.year}年'}${at.month}月${at.day}日 ${timeLabel(at)}',
    if (d.refundedCents > 0) '已退 ¥${formatCents(d.refundedCents)}',
  ].join(' · ');
}

/// 为什么不能直接记；没有问题返回空的。
String _briefHint(BillReview review, AiJob job, List<ReviewEntry> all, bool readOnly) {
  if (readOnly) return '这本账现在不能记账';
  if (all.any((e) => e.isRefund)) return '里面有退款，点开看看退到哪笔';
  if (job.unreadNotice case final n when n.isNotEmpty) return '$n，点开看看';
  if (job.zeroAmountDrafts > 0) return '有 ${job.zeroAmountDrafts} 笔没认出金额，点开看看';
  if (job.unassigned?.isNotEmpty ?? false) return '有截图没对上账单，点开看看';
  for (final e in all) {
    final d = e.draft;
    if (d.duplicates.isNotEmpty || d.twin != null || d.skip) return '像是已经记过了，点开看看';
    if (!d.amountConfirmed && d.amountCheck != null && d.amountCheck!.level != AmountCheckLevel.ok) {
      final issues = d.amountCheck!.issues;
      return '${issues.firstWhere((i) => i.level == d.amountCheck!.level).message}，点开核对';
    }
    switch (review.issueOf(e)) {
      case ReviewIssue.amount:
        return '有一笔没认出金额，点开填';
      case ReviewIssue.category:
        return '没认出分类，点开选';
      case _?:
        return '点开核对一下';
      case null:
    }
  }
  return all.length > _briefMax ? '笔数比较多，点开核对' : '';
}

/// 团子上带着的编号：任务号每本账各数各的，要连账本一起记。
String captureTicket(String ledgerId, int jobId) => '$ledgerId#$jobId';

({String ledgerId, int jobId})? parseCaptureTicket(String ticket) {
  final at = ticket.lastIndexOf('#');
  final id = at < 0 ? null : int.tryParse(ticket.substring(at + 1));
  return id == null ? null : (ledgerId: ticket.substring(0, at), jobId: id);
}

/// 团子上的一行字，这时还没入账；一笔都没有返回 null。
String? captureTitle(List<AiDraftState> drafts) {
  final bills = [for (final d in drafts) if (d.type != 'refund') d];
  // 一笔里连金额都没有，要用户点开自己填。
  if (drafts.every((d) => d.amountCents <= 0)) return null;
  if (bills.length != 1) return '认出 ${drafts.length} 笔';
  final d = bills.single;
  final name = d.merchant.trim().isNotEmpty ? d.merchant.trim() : d.title.trim();
  return ['¥${formatCents(d.amountCents)}', if (name.isNotEmpty) name].join(' ');
}
