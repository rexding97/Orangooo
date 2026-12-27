import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/services/screenshot_capture_service.dart';
import '../../core/theme/theme_controller.dart';
import '../../core/utils/money.dart';
import '../ledgers/ledger_writable.dart';
import '../../ai/ai_channel.dart';
import '../../ai/ai_import_job.dart';
import '../../ai/ai_import_models.dart';
import '../../ai/ai_server.dart';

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

  void start() {
    final service = ledger().container.read(screenshotCaptureServiceProvider);
    _signals = service.signals.listen((s) {
      if (s == CaptureSignal.submitted) unawaited(check());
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
    await report(
      title == null ? CaptureProgress.attention : CaptureProgress.ready,
      title: title ?? (ready ? (job.drafts?.isEmpty ?? true ? '没找到账单' : '没认出金额，点我填') : '这次没认出来'),
    );
  }
}

/// 团子上带着的编号：任务号每本账各数各的，要连账本一起记。
String captureTicket(String ledgerId, int jobId) => '$ledgerId#$jobId';

({String ledgerId, int jobId})? parseCaptureTicket(String ticket) {
  final at = ticket.lastIndexOf('#');
  final id = at < 0 ? null : int.tryParse(ticket.substring(at + 1));
  return id == null ? null : (ledgerId: ticket.substring(0, at), jobId: id);
}

/// 团子上的一行字；一笔都没有返回 null。
String? captureTitle(List<AiDraftState> drafts) {
  final bills = [for (final d in drafts) if (d.type != 'refund') d];
  // 一笔里连金额都没有，要用户点开自己填。
  if (drafts.every((d) => d.amountCents <= 0)) return null;
  if (bills.length != 1) return '记好了 ${drafts.length} 笔';
  final d = bills.single;
  final name = d.merchant.trim().isNotEmpty ? d.merchant.trim() : d.title.trim();
  return ['¥${formatCents(d.amountCents)}', if (name.isNotEmpty) name].join(' ');
}
