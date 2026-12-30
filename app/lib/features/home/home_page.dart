import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import 'first_steps.dart';
import '../assistant/assistant_page.dart';
import '../settings/settings_page.dart';
import '../../core/widgets/load_failure.dart';
import '../../data/cloud_backup/cloud_backup_controller.dart';
import '../../core/router/app_router.dart';
import '../../core/services/app_info_service.dart';
import '../../core/services/gallery_service.dart';
import '../../core/services/image_picker_service.dart';
import '../../core/services/screenshot_capture_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/theme/home_layout.dart';
import '../../core/utils/tag_style.dart';
import '../../core/utils/format.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/account_picker_sheet.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/option_sheet.dart';
import '../../core/widgets/tag_picker_sheet.dart';
import '../../core/theme/theme_controller.dart';
import '../../core/widgets/themed_svg.dart';
import '../../data/database/app_database.dart';
import '../../data/database/tables.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../data/providers.dart';
import '../../data/repositories/budget_repository.dart';
import '../../data/repositories/bill_repository.dart';
import '../../data/repositories/edit_conflict.dart';
import '../../data/repositories/models.dart';
import '../../data/repositories/savings_repository.dart';
import '../../sync/member_label.dart';
import '../../sync/sync_backend.dart';
import '../../sync/sync_providers.dart';
import '../../sync/sync_service.dart';
import '../../ai/ai_channel.dart';
import '../../ai/ai_import_job.dart';
import '../../ai/ai_server.dart';
import '../../ai/ai_trial.dart';
import '../about/news_strip.dart';
import '../ai_import/ai_import_page.dart';
import '../categories/category_grid_picker.dart';
import '../ai_import/ai_jobs_strip.dart';
import '../ai_import/background_capture.dart';
import '../image_viewer/fullscreen_image_viewer.dart';
import '../settings/ai_server_gate.dart';
import '../ledgers/ledger_widgets.dart';
import '../ledgers/ledger_writable.dart';
import '../ledgers/moved_ledger_banner.dart';
import '../time/time_page.dart';
import 'widgets/bill_card.dart';
import 'batch_more_actions.dart';
import 'month_bills.dart';

export 'month_bills.dart';

/// 金额带符号显示：负数写成「-¥12.00」而不是「¥-12.00」（结余为负很常见）。
String _money(int cents) => cents < 0
    ? '-${formatCents(-cents, withSymbol: true)}'
    : formatCents(cents, withSymbol: true);

enum HomeTab {
  bills, time, assistant, me;

  static HomeTab fromName(String? name) =>
      values.where((tab) => tab.name == name).firstOrNull ?? bills;
}

class HomePage extends ConsumerStatefulWidget {
  const HomePage({super.key, this.tab = HomeTab.bills});

  final HomeTab tab;

  @override
  ConsumerState<HomePage> createState() => _HomePageState();
}

class _HomePageState extends ConsumerState<HomePage>
    with WidgetsBindingObserver {
  // 只在第一次进入时构建；切页保留滚动位置、输入框和待发送的文件。
  late final _visited = {HomeTab.bills, widget.tab};

  void _showTab(HomeTab tab) {
    if (tab == widget.tab) return;
    FocusScope.of(context).unfocus();
    context.go(tab == HomeTab.bills
        ? AppRoutes.home
        : '${AppRoutes.home}?tab=${tab.name}');
  }

  void _backToBills() => _showTab(HomeTab.bills);

  @override
  void didUpdateWidget(HomePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    _visited.add(widget.tab);
    if (oldWidget.tab == HomeTab.me && widget.tab != HomeTab.me) {
      unawaited(_checkCaptureStopped());
    }
  }

  Widget _pages(Widget bills) {
    return IndexedStack(
      index: widget.tab.index,
      children: [
        for (final tab in HomeTab.values)
          if (!_visited.contains(tab))
            const SizedBox.shrink()
          else
            TickerMode(
              enabled: widget.tab == tab,
              child: switch (tab) {
                HomeTab.bills => bills,
                HomeTab.time => const TimePage(),
                HomeTab.assistant => Padding(
                  padding: const EdgeInsets.only(bottom: 24),
                  child: AssistantPage(
                    onBack: _backToBills,
                    active: widget.tab == HomeTab.assistant,
                  ),
                ),
                HomeTab.me => SettingsPage(onBack: _backToBills),
              },
            ),
      ],
    );
  }

  int? _memberId;
  int? _tagId;
  bool _pendingReimburseOnly = false;
  bool _selecting = false;

  /// 主页正在看的月份（当月 1 日）；为空表示跟随当前月。
  DateTime? _viewMonth;

  DateTime get _currentMonth {
    final now = DateTime.now();
    return DateTime(now.year, now.month);
  }

  DateTime get _shownMonth => _viewMonth ?? _currentMonth;

  bool get _isCurrentMonth {
    final m = _shownMonth;
    final c = _currentMonth;
    return m.year == c.year && m.month == c.month;
  }

  void _setMonth(DateTime month) {
    final m = DateTime(month.year, month.month);
    final c = _currentMonth;
    setState(() {
      _viewMonth = (m.year == c.year && m.month == c.month) ? null : m;
      _selecting = false;
      _selectedIds.clear();
    });
  }

  void _shiftMonth(int delta) {
    final m = _shownMonth;
    _setMonth(DateTime(m.year, m.month + delta));
  }

  String _monthLabel(DateTime m) =>
      m.year == DateTime.now().year ? '${m.month}月' : '${m.year}年${m.month}月';

  Future<void> _pickMonth() async {
    final c = context.colors;
    final cur = _currentMonth;
    // 一直列到最早那笔账单的月份，导入过老账本的也翻得到；至少一年。
    final first = await ref.read(billRepositoryProvider).getFirstBillDate();
    if (!mounted) return;
    final count = first == null ? 12 : (cur.year - first.year) * 12 + cur.month - first.month + 1;
    final months = [
      for (var i = 0; i < (count < 12 ? 12 : count); i++) DateTime(cur.year, cur.month - i),
    ];
    final at = months.indexOf(_shownMonth);
    const rowHeight = 52.0;
    // 打开时就停在正在看的月份附近。
    final scroll = ScrollController(initialScrollOffset: at < 4 ? 0 : (at - 3) * rowHeight);
    final picked = await showModalBottomSheet<DateTime>(
      context: context,
      backgroundColor: c.surface,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: SizedBox(
          height: 420,
          child: ListView.builder(
            controller: scroll,
            itemExtent: rowHeight,
            itemCount: months.length,
            itemBuilder: (_, i) {
              final m = months[i];
              return ListTile(
                key: ValueKey('month-option-${m.year}-${m.month}'),
                title: Text(
                  m == cur ? '${_monthLabel(m)}（本月）' : '${m.year}年${m.month}月',
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    color: i == at ? c.pInk : c.text,
                  ),
                ),
                onTap: () => Navigator.of(ctx).pop(m),
              );
            },
          ),
        ),
      ),
    );
    if (picked != null && mounted) _setMonth(picked);
  }

  BillRepository? _shownRepo;
  AsyncValue<List<BillListItem>>? _shown;

  /// 换月份、换筛选时，新的一份读好之前（几毫秒）先留着原来的，
  /// 不然会闪一下 ¥0.00 和转圈。换了账本就不留。
  AsyncValue<List<BillListItem>> _keepShown(BillRepository repo, AsyncValue<List<BillListItem>> bills) {
    final kept = identical(repo, _shownRepo) ? _shown : null;
    if (kept != null && kept.hasValue && !kept.hasError &&
        bills.isLoading && !bills.hasValue && !bills.hasError) {
      return kept;
    }
    _shownRepo = repo;
    return _shown = bills;
  }

  final Set<int> _selectedIds = <int>{};

  StreamSubscription<AiJobEvent>? _aiEventsSub;

  /// AI 保存后「跳转」：等目标账单滚到可视区域并短暂高亮。
  final ScrollController _scrollController = ScrollController();

  /// 已经往下翻了一段：顶栏提示可以点回最上面。
  final ValueNotifier<bool> _scrolledDown = ValueNotifier(false);

  void _onScroll() => _scrolledDown.value = _scrollController.offset > 400;

  void _scrollToTop() {
    if (!_scrollController.hasClients) return;
    // 离得很远时先跳近一点再滚，不用把中间几百张卡片都画一遍。
    final near = _scrollController.position.viewportDimension * 2;
    if (_scrollController.offset > near) _scrollController.jumpTo(near);
    _scrollController.animateTo(
      0,
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
    );
  }

  final GlobalKey _jumpBillKey = GlobalKey();
  int? _pendingJumpBillId;

  /// 估得不够远，没排到那一笔：这次把整个月都排出来。
  bool _jumpWide = false;

  /// 要跳到的那笔可能还没排版：先往下多排一段，够到它为止。刚记的多半就在最上面，
  /// 不用把整个月几百张卡片都排一遍。
  ScrollCacheExtent? _jumpExtent(List<_FeedRow> rows) {
    final id = _pendingJumpBillId;
    if (id == null) return null;
    final at = rows.indexWhere((r) => r.item?.bill.id == id);
    if (at < 0) return null;
    return ScrollCacheExtent.pixels(_jumpWide ? 100000 : (at + 2) * 300);
  }

  int? _highlightBillId;
  Timer? _highlightTimer;

  /// 截屏记账：原生侧点「确定」后拉起 App 时的待处理截图路径。
  StreamSubscription<CaptureSignal>? _captureSignals;
  bool _checkingCapture = false;
  /// 截屏记账开着却用不了：系统里的无障碍关了（不少手机会在后台关掉），或者开着但服务没在运行。
  _CaptureTrouble? _captureTrouble;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scrollController.addListener(_onScroll);
    _aiEventsSub = ref
        .read(aiJobsProvider.notifier)
        .events
        .listen(_onAiJobEvent);
    final captureService = ref.read(screenshotCaptureServiceProvider);
    _captureSignals = captureService.signals.listen((s) {
      if (s == CaptureSignal.opened) unawaited(_checkPendingScreenshotCapture());
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_checkCaptureStopped());
      unawaited(_checkPendingScreenshotCapture());
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_captureSignals?.cancel());
    _aiEventsSub?.cancel();
    _highlightTimer?.cancel();
    _scrollController.dispose();
    _scrolledDown.dispose();
    super.dispose();
  }

  /// 从通知「跳转」回到首页对应账单：切换月份/清除筛选，滚动到卡片并高亮。
  Future<void> _jumpToBill(int billId) async {
    final bill = await ref.read(billRepositoryProvider).getBill(billId);
    if (!mounted || bill == null) return;
    // 若用户已经离开首页，先回到根路由（首页实例仍在栈底，保留状态）。
    if (ModalRoute.of(context)?.isCurrent != true) {
      Navigator.of(context).popUntil((route) => route.isFirst);
    }
    _backToBills();
    final t = bill.occurredAt;
    final targetMonth = DateTime(t.year, t.month);
    final cMonth = _currentMonth;
    _highlightTimer?.cancel();
    setState(() {
      _viewMonth =
          (targetMonth.year == cMonth.year && targetMonth.month == cMonth.month)
          ? null
          : targetMonth;
      _memberId = null;
      _tagId = null;
      _pendingReimburseOnly = false;
      _selecting = false;
      _selectedIds.clear();
      _pendingJumpBillId = billId;
      _jumpWide = false;
      _highlightBillId = null;
    });
    // 目标月份的数据可能还在加载；等卡片挂上 key 后滚到可见位置。
    for (var attempt = 0; attempt < 120; attempt++) {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || _pendingJumpBillId != billId) return;
      final ctx = _jumpBillKey.currentContext;
      if (ctx == null || !ctx.mounted) {
        if (attempt == 30) setState(() => _jumpWide = true);
        await Future<void>.delayed(const Duration(milliseconds: 16));
        continue;
      }
      await Scrollable.ensureVisible(
        ctx,
        alignment: 0.25,
        duration: const Duration(milliseconds: 280),
        curve: Curves.easeOutCubic,
      );
      if (!mounted || _pendingJumpBillId != billId) return;
      setState(() {
        _pendingJumpBillId = null;
        _highlightBillId = billId;
      });
      _highlightTimer?.cancel();
      _highlightTimer = Timer(const Duration(milliseconds: 2400), () {
        if (mounted && _highlightBillId == billId) {
          setState(() => _highlightBillId = null);
        }
      });
      return;
    }
    if (mounted && _pendingJumpBillId == billId) {
      setState(() => _pendingJumpBillId = null);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_checkCaptureStopped());
      unawaited(_checkPendingScreenshotCapture());
      // 可能刚去腾了空间。
      ref.read(aiJobsProvider.notifier).retryUnsaved();
    }
  }

  /// 点了首页那条提示：要在系统里弄的去系统设置，要在应用里弄的去截屏记账的设置页，回来再看一次。
  Future<void> _fixCaptureTrouble(_CaptureTrouble trouble) async {
    if (trouble == _CaptureTrouble.off || trouble == _CaptureTrouble.otherEdition) {
      return ref.read(screenshotCaptureServiceProvider).openAccessibilitySettings();
    }
    await context.push(AppRoutes.settingsScreenshotCapture);
    if (mounted) await _checkCaptureStopped();
  }

  Future<void> _checkCaptureStopped() async {
    final service = ref.read(screenshotCaptureServiceProvider);
    Future<_CaptureTrouble?> look() async {
      final a11y = await service.getAccessibilityState();
      if (await service.isCaptureEnabled()) {
        if (!a11y.enabled) return _CaptureTrouble.off;
        if (a11y.stalled) return _CaptureTrouble.stalled;
      } else if (a11y.enabled && !a11y.chosen && !a11y.otherEdition) {
        // 系统里的无障碍开好了，应用里的开关却从没动过（换安装包后是全新的）：团子不会弹。
        return _CaptureTrouble.oneStepLeft;
      }
      // 旧版的无障碍还开着：到了账单页弹出来的是旧版的团子，截了也记不进这里。新版开没开截屏记账都要说。
      return a11y.otherEdition ? _CaptureTrouble.otherEdition : null;
    }

    var now = await look();
    if (now == _CaptureTrouble.stalled) {
      // App 刚起来、刚在系统里打开的那一两秒服务还在连，等一下再看一次才算数。
      await Future<void>.delayed(const Duration(seconds: 2));
      if (!mounted) return;
      now = await look();
    }
    if (mounted && now != _captureTrouble) setState(() => _captureTrouble = now);
  }

  /// 检查悬浮截屏和从其他应用分享进来的图片；AI 可用时自动开始识别。
  Future<void> _checkPendingScreenshotCapture() async {
    // 引擎可能是在后台拉起来的，首页建好了却没人在看：等真的显示出来再处理。
    if (_checkingCapture || WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
    final service = ref.read(screenshotCaptureServiceProvider);
    final ticket = await service.takeOpenCapture();
    // 点过对勾的由 BackgroundCapture 在后台识别；它处理不了时会放手，再从这里接着。
    if (ticket == null && await service.isCaptureSubmitted()) return;
    if (!mounted) return;
    if (parseCaptureTicket(ticket ?? '') case final open?) return _openCapture(open.ledgerId, open.jobId);
    if (_checkingCapture) return;
    // 不能记账时先不取，截图留在系统那边；换到能记账的账本后再识别。
    if (ref.read(ledgerReadOnlyReasonProvider) != null) return;
    _checkingCapture = true;
    try {
      final groups = await service.consumePendingCapture();
      if (!mounted) return;
      if (groups.isEmpty) {
        // 不等它：系统可能弹窗问，这时又来了截图也要能接着处理。
        final navigator = Navigator.of(context);
        unawaited(TrashOriginals.flushLater(ref.read(galleryServiceProvider), navigator, ref.read(sharedPreferencesProvider)));
        return;
      }
      await _recognizeCaptures(groups, goBack: ticket != null);
    } finally {
      _checkingCapture = false;
    }
  }

  /// 在悬浮团子上点开的那一笔：确认完回到刚才的应用。
  Future<void> _openCapture(String ledgerId, int jobId) async {
    if (ref.read(appDatabaseProvider).localId != ledgerId) {
      final ledgers = ref.read(ledgerManagerProvider).ledgers;
      final name = ledgers.where((l) => l.localId == ledgerId).firstOrNull?.name;
      return showAppSnack(context, name == null ? '这笔所在的账本已经不在了' : '这笔在「$name」里，切回那本账就能确认');
    }
    if (ref.read(aiJobsProvider.notifier).byId(jobId) == null) {
      return showAppSnack(context, '这次识别已经处理过了');
    }
    await _openAiJob(jobId, goBack: true);
  }

  /// 取出来的截图先记到本机，再去问同意、登录：中途取消或进程被杀都不丢。
  Future<void> _recognizeCaptures(List<List<String>> groups, {required bool goBack}) async {
    final jobs = ref.read(aiJobsProvider.notifier);
    final ids = [
      for (final group in groups)
        if (group.where((p) => File(p).existsSync()).take(AiImportMode.maxImages).toList() case final paths
            when paths.isNotEmpty)
          jobs.start(paths, hold: true),
    ];
    if (ids.isEmpty) return showAppSnack(context, '图片打不开了，请重新选');
    final ok = await _ensureAiReady();
    if (!mounted) return;
    if (!ok) return showAppSnack(context, '这次没有识别，图片没有发出去；截图留在首页，随时能重试');
    ids.forEach(jobs.retry);
    await _openAiJob(ids.last, goBack: goBack);
  }

  /// 后台识别完成：如果草稿页没开着，弹个提示，点「去确认」直接打开。
  void _onAiJobEvent(AiJobEvent e) {
    if (!mounted) return;
    final job = ref.read(aiJobsProvider.notifier).byId(e.jobId);
    if (job == null || job.viewing) return;
    final c = context.colors;
    final ok = e.status == AiJobStatus.ready;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          key: const ValueKey('ai-job-done-snack'),
          behavior: SnackBarBehavior.floating,
          backgroundColor: c.text,
          elevation: 0,
          duration: const Duration(seconds: 6),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          margin: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          content: Text(
            ok ? 'AI 识别好了，去确认一下吧' : 'AI 识别失败了',
            style: TextStyle(
              color: c.bg,
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
            ),
          ),
          persist: false,
          action: SnackBarAction(
            label: ok ? '去确认' : '查看',
            textColor: c.primary,
            onPressed: () => _openAiJob(e.jobId),
          ),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    final readOnly = ref.watch(ledgerReadOnlyReasonProvider);
    final c = context.colors;
    final now = DateTime.now();
    final range = monthRange(_shownMonth);
    final tagState = ref.watch(tagsProvider);
    final tags = tagState.value ?? const <Tag>[];
    final layout = ref.watch(homeLayoutProvider);
    // 哪一排筛选不显示了，它选过的条件也不算数，免得少了账单又看不出原因。
    // 只有成功读取后才能判断已选标签是否被删除。
    final keepTag = tagState.hasError || tagState.isLoading || tags.any((t) => t.id == _tagId);
    final effectiveTagId = layout.shows(HomeBlock.tags) && keepTag ? _tagId : null;
    final byMember = layout.shows(HomeBlock.members);
    final arg = (
      start: range.$1,
      end: range.$2,
      memberId: byMember ? _memberId : null,
      tagId: effectiveTagId,
    );
    final request = monthBillsProvider(arg);
    final current = ref.watch(request);
    final billsAsync = _keepShown(ref.watch(billRepositoryProvider), current);
    final pending = !identical(billsAsync, current);
    final ready = current.hasValue && !current.hasError;
    final members = ref.watch(membersProvider).value ?? const <Member>[];
    final categories =
        ref.watch(categoriesProvider).value ?? const <Category>[];
    final categoryById = {for (final cat in categories) cat.id: cat};

    final baseItems = billsAsync.hasError ? const <BillListItem>[] : billsAsync.value ?? const <BillListItem>[];
    final pendingItems = baseItems
        .where((it) => it.bill.reimburseStatus == ReimburseStatus.pending)
        .toList();
    final pendingReimburseTotal = pendingItems.fold<int>(
      0,
      (sum, it) => sum + it.bill.amount,
    );
    final items = byMember && _pendingReimburseOnly ? pendingItems : baseItems;
    final summary = summarizeBillItems(items);
    final rows = _buildRows(items);

    // 多选时按系统返回键先退出多选，而不是直接离开主页。
    return PopScope(
      canPop: !_selecting && widget.tab == HomeTab.bills,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_selecting) {
          _exitSelection();
        } else {
          _backToBills();
        }
      },
      child: Scaffold(
        backgroundColor: c.bg,
        body: _pages(SafeArea(
          bottom: false,
          child: Column(
            children: [
              // 顶栏固定：翻到哪里都能搜索、记一笔；点标题回到最上面。
              _buildHeader(context, now),
              Expanded(
                child: CustomScrollView(
                  controller: _scrollController,
                  scrollCacheExtent: _jumpExtent(rows),
                  slivers: [
                    const SliverToBoxAdapter(
                      child: MovedLedgerBanner(padding: EdgeInsets.fromLTRB(16, 4, 16, 8)),
                    ),
                    if ((ref.watch(legacyInstalledProvider).value ?? false) &&
                        !(ref.watch(sharedPreferencesProvider).getBool('legacy_imported_v1') ?? false))
                      SliverToBoxAdapter(
                        child: ListTile(
                          leading: const Icon(Icons.drive_file_move_outline),
                          title: const Text('从旧版导入账本和图片'),
                          trailing: const Icon(Icons.chevron_right_rounded),
                          onTap: () => context.push(AppRoutes.legacyImport),
                        ),
                      ),
                    if (readOnly != null)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                          child: NoticeBox(
                            readOnly,
                            key: const ValueKey('home-read-only'),
                            tone: NoticeTone.warning,
                          ),
                        ),
                      ),
                    if (ref.watch(cloudBackupProvider).overdue(DateTime.now()))
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                          child: GestureDetector(
                            key: const ValueKey('home-backup-overdue'),
                            onTap: () => context.push(AppRoutes.settingsCloudBackup),
                            child: const NoticeBox('网盘备份超过 3 天没成功，点这里看看', tone: NoticeTone.warning),
                          ),
                        ),
                      ),
                    ..._reviewNotices(context),
                    if (_captureTrouble case final trouble?)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              GestureDetector(
                                key: const ValueKey('home-capture-stopped'),
                                onTap: () => _fixCaptureTrouble(trouble),
                                child: NoticeBox(
                                  switch (trouble) {
                                    _CaptureTrouble.off => '截屏记账被系统关掉了，点这里重新打开无障碍',
                                    _CaptureTrouble.stalled => '截屏记账没在运行，团子不会弹；点这里看怎么恢复',
                                    _CaptureTrouble.oneStepLeft =>
                                      '无障碍已经开好了，截屏记账还差一步：点这里，打开「启用截屏记账」',
                                    _CaptureTrouble.otherEdition =>
                                      '旧版橙团的截屏记账还开着，弹出来的是旧版的团子，记不进这里。'
                                          '点这里，把名单里不带「新版」的那个关掉',
                                  },
                                  tone: NoticeTone.warning,
                                ),
                              ),
                              if (trouble != _CaptureTrouble.otherEdition)
                              TextButton(
                                key: const ValueKey('home-capture-stopped-off'),
                                style: TextButton.styleFrom(
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                                  minimumSize: Size.zero,
                                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                ),
                                onPressed: () async {
                                  await ref.read(screenshotCaptureServiceProvider).setCaptureEnabled(false);
                                  await _checkCaptureStopped();
                                },
                                child: const Text('不用截屏记账了', style: TextStyle(fontSize: 11.5)),
                              ),
                            ],
                          ),
                        ),
                      ),
                    const SliverToBoxAdapter(child: NewsStrip()),
                    SliverToBoxAdapter(child: AiJobsStrip(onOpen: _openAiJob, onReview: _openPending)),
                    // 多选时概览和筛选照常显示（「已选 N 笔」条放到底部操作栏上），
                    // 避免列表上方内容高度突变、刚长按的那张卡片被顶出屏幕。
                    if (!layout.shows(HomeBlock.summary) || (!ready && !pending))
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                          child: _monthNav(),
                        ),
                      ),
                    if (current.hasError)
                      SliverToBoxAdapter(
                        child: LoadFailure(
                          message: '${_monthLabel(_shownMonth)}账单加载失败',
                          onRetry: () => ref.invalidate(request),
                        ),
                      )
                    else if (pending && !layout.shows(HomeBlock.summary))
                      const SliverToBoxAdapter(child: Center(child: Text('更新中，暂时显示上次结果'))),
                    if (ready && layout.shows(HomeBlock.summary) &&
                        layout.stats.contains(HomeStat.budget) && ref.watch(budgetsProvider).hasError)
                      SliverToBoxAdapter(
                        child: LoadFailure(
                          message: '预算加载失败',
                          onRetry: () => ref.invalidate(budgetsProvider),
                        ),
                      ),
                    for (final (i, block) in layout.blocks.indexed)
                      switch (block) {
                        HomeBlock.summary when !ready && !pending => const SliverToBoxAdapter(),
                        HomeBlock.summary => SliverToBoxAdapter(
                          child: Padding(
                            padding: EdgeInsets.only(top: i > 0 && layout.blocks[i - 1] != HomeBlock.bills ? 11 : 0),
                            child: _SummaryCard(
                              summary: summary,
                              pending: pending,
                              monthLabel: _monthLabel(_shownMonth),
                              isCurrentMonth: _isCurrentMonth,
                              monthNav: _monthNav(),
                              jar: layout.jar,
                              stats: [
                                if (!pending) for (final s in layout.stats)
                                  (s.label, _statText(s, summary, items, pendingReimburseTotal, filtered: items != baseItems || arg.memberId != null || arg.tagId != null)),
                              ],
                            ),
                          ),
                        ),
                        HomeBlock.members => SliverToBoxAdapter(
                          child: Padding(
                            padding: EdgeInsets.only(top: _filterGap(layout, i)),
                            child: _memberFilters(context, members, ready ? items.length : null, ready ? pendingReimburseTotal : 0),
                          ),
                        ),
                        HomeBlock.tags => SliverToBoxAdapter(
                          child: Padding(
                            padding: EdgeInsets.only(top: _filterGap(layout, i)),
                            child: tagState.hasError
                                ? LoadFailure(
                                    message: '标签筛选加载失败',
                                    onRetry: () => ref.invalidate(tagsProvider),
                                  )
                                : _tagFilters(context, tags, effectiveTagId),
                          ),
                        ),
                        HomeBlock.bills when current.hasError => const SliverToBoxAdapter(),
                        HomeBlock.bills => SliverIgnorePointer(
                          ignoring: pending,
                          sliver: _billsSliver(context, billsAsync, items, rows, categoryById, layout, readOnly),
                        ),
                      },
                    const SliverToBoxAdapter(child: SizedBox(height: 18)),
                  ],
                ),
              ),
            ],
          ),
        )),
        bottomNavigationBar: _selecting && ready
            ? _buildBatchBar(context, items)
            : _HomeBottomBar(
                onAdd: readOnly == null ? _startAiImport : null,
                tab: widget.tab,
                onSelect: _showTab,
              ),
      ),
    );
  }

  /// 「待核对」提示：整本账（不限正在看的月份）里退超了的账单、取超了的存钱目标。
  List<Widget> _reviewNotices(BuildContext context) {
    final bills = ref.watch(overBillsProvider).value ?? const <BillListItem>[];
    final goals = ref.watch(overdrawnGoalsProvider).value ?? const <SavingsGoalDetail>[];
    Widget notice(String key, String text, VoidCallback onTap) => SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
        child: GestureDetector(
          key: ValueKey(key),
          onTap: onTap,
          child: NoticeBox(text, tone: NoticeTone.warning),
        ),
      ),
    );
    String over(SavingsGoalDetail g) => formatCents(g.overdrawnCents, withSymbol: true);
    return [
      if (bills.isNotEmpty)
        notice('home-over-bills', '有 ${bills.length} 笔账单退的钱比原价多，待核对', () => _openOverBills(bills)),
      if (goals.isNotEmpty)
        notice(
          'home-overdrawn-goals',
          goals.length == 1
              ? '「${goals.single.goal.name}」取出的比存入的多 ${over(goals.single)}，点这里核对'
              : '${goals.length} 个存钱目标取出的比存入的多：'
                    '${[for (final g in goals) '「${g.goal.name}」${over(g)}'].join('、')}，点这里核对',
          () => context.push(AppRoutes.settingsSavings),
        ),
    ];
  }

  /// 只有一笔直接进详情，多笔列出来让人选。
  Future<void> _openOverBills(List<BillListItem> bills) async {
    final id = bills.length == 1
        ? bills.single.bill.id
        : await showCandySheet<int>(
            context,
            builder: (ctx) => ConstrainedBox(
              constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.6),
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final it in bills)
                    ListTile(
                      key: ValueKey('home-over-bill-${it.bill.id}'),
                      title: Text(billDisplayTitle(it.bill, it.category)),
                      subtitle: Text(
                        '${fullDateLabel(it.bill.occurredAt)} · 原价 ${formatCents(it.bill.amount, withSymbol: true)}'
                        ' · 多 ${formatCents(it.overCents, withSymbol: true)}',
                      ),
                      onTap: () => Navigator.of(ctx).pop(it.bill.id),
                    ),
                ],
              ),
            ),
          );
    if (id != null && mounted) context.push(AppRoutes.billDetailPath(id));
  }

  /// 用自己的 AI 渠道不用登录（没填完整时由识别任务提示去补）；用服务器的要先登录账号。
  Future<bool> _ensureAiReady() async =>
      AiChannelSettings.load(ref.read(sharedPreferencesProvider)).isCustom ||
      await openAiServer(context, ref) != null;

  Future<void> _startAiImport() async {
    if (!await _ensureAiReady() || !mounted) return;
    try {
      final picked = await ref.read(galleryServiceProvider).pick(limit: AiImportMode.maxImages);
      if (!mounted) return;
      final paths = picked?.paths ?? [
        for (final f in await ref
            .read(imagePickerServiceProvider)
            .pickMultiple(limit: AiImportMode.maxImages))
          f.path,
      ];
      if (!mounted || paths.isEmpty) return;
      if (picked != null && picked.skipped > 0) showAppSnack(context, '有 ${picked.skipped} 张图片打不开，没有识别');
      await _launchAiImport(paths);
    } catch (e) {
      if (mounted) showAppSnack(context, '选择图片失败：$e');
    }
  }

  /// 用已有的图片路径启动一次 AI 识别并打开确认页（选图和截屏记账共用）。
  Future<void> _launchAiImport(List<String> paths, {bool goBack = false}) async {
    final usable = <String>[];
    for (final path in paths) {
      if (usable.length >= AiImportMode.maxImages) break;
      try {
        if (File(path).existsSync()) usable.add(path);
      } catch (_) {
        // 路径失效的跳过。
      }
    }
    if (usable.isEmpty) {
      if (mounted) showAppSnack(context, '图片打不开了，请重新选');
      return;
    }
    final id = ref.read(aiJobsProvider.notifier).start(usable);
    await _openAiJob(id, goBack: goBack);
  }

  /// 打开某个识别任务的草稿页；保存后提示并在需要时跳到账单所在月份。
  /// [goBack] 从别的应用里点悬浮团子过来的，确认完送回去，不留在这里。
  Future<void> _openAiJob(int jobId, {bool goBack = false}) async {
    if (ref.read(aiJobsProvider.notifier).byId(jobId) == null) return;
    await _review(AiImportPage(jobId: jobId), goBack: goBack);
  }

  /// 所有待核对的放到一起看。
  Future<void> _openPending() => _review(const AiImportPage.pending());

  Future<void> _review(AiImportPage page, {bool goBack = false}) async {
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    final result = await Navigator.of(context).push<AiImportSaveResult>(MaterialPageRoute(builder: (_) => page));
    if (!mounted) return;
    if (goBack) {
      await TrashOriginals.running;
      if (!mounted) return;
      final saved = result?.count ?? 0;
      final service = ref.read(screenshotCaptureServiceProvider);
      if (await service.returnToPreviousApp(saved > 0 ? '记好了 $saved 笔' : null)) return;
      if (!mounted) return;
    }
    if (result == null) return;
    final dupNote = result.skippedDuplicates > 0
        ? '，${result.skippedDuplicates} 笔记过的没再记'
        : '';
    final note = '$dupNote${result.held > 0 ? '，还有 ${result.held} 笔待核对' : ''}'
        '${ref.read(aiServerProvider).onTrial ? AiTrial.lowNote : ''}';
    if (result.count == 0) {
      showAppSnack(
        context,
        result.held > 0
            ? '还有 ${result.held} 笔待核对'
            : result.skippedDuplicates > 0
            ? '都是已经记过的，没有再记'
            : '没有保存账单',
      );
      return;
    }
    // AI 按截图上的交易时间入账，可能不在正在看的月份：自动切过去，避免「保存了却看不到」。
    final shown = _shownMonth;
    final outside =
        result.billDates
            .where((d) => d.year != shown.year || d.month != shown.month)
            .toList()
          ..sort((a, b) => b.compareTo(a));
    final savedBillId = result.billIds.isEmpty ? null : result.billIds.last;
    // 好几笔一起记的给整批撤销，一笔的给直接打开。
    final undo = result.undo;
    final label = undo == null ? '跳转' : '撤销';
    final action = undo != null
        ? () => result.undoWithFeedback(context, onSuccess: _openPending)
        : savedBillId == null
        ? null
        : () => _jumpToBill(savedBillId);

    if (outside.isEmpty) {
      showAppSnack(context, '记好了 ${result.count} 笔$note', actionLabel: label, onAction: action);
    } else {
      final target = outside.first;
      _setMonth(target);
      showAppSnack(
        context,
        '记好了 ${result.count} 笔，日期在 ${target.month}月${target.day}日，已切到${_monthLabel(target)}$note',
        actionLabel: label,
        onAction: action,
      );
    }
  }

  // ---------------------------------------------------------------------------
  // 多选批量编辑
  // ---------------------------------------------------------------------------

  void _enterSelection(int billId) {
    setState(() {
      _selecting = true;
      _selectedIds
        ..clear()
        ..add(billId);
    });
  }

  void _exitSelection() {
    if (!_selecting && _selectedIds.isEmpty) return;
    setState(() {
      _selecting = false;
      _selectedIds.clear();
    });
  }

  /// 改筛选条件：同时退出多选，免得批量操作作用到已经看不见的账单上。
  void _setFilter(VoidCallback change) {
    setState(() {
      change();
      _selecting = false;
      _selectedIds.clear();
    });
  }

  void _toggleSelected(int billId) {
    setState(() {
      if (!_selectedIds.remove(billId)) _selectedIds.add(billId);
    });
  }

  void _toggleSelectAll(List<BillListItem> items) {
    final allIds = {for (final it in items) it.bill.id};
    setState(() {
      if (allIds.isNotEmpty && allIds.every(_selectedIds.contains)) {
        _selectedIds.clear();
      } else {
        _selectedIds.addAll(allIds);
      }
    });
  }

  List<int> _requireSelection() {
    final ids = _selectedIds.toList();
    if (ids.isEmpty) {
      showAppSnack(context, '请先选择账单');
      return const [];
    }
    return ids;
  }

  Widget _buildSelectionBar(BuildContext context, List<BillListItem> items) {
    final c = context.colors;
    final allSelected =
        items.isNotEmpty &&
        items.every((it) => _selectedIds.contains(it.bill.id));
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 0, 0, 6),
      child: Row(
        children: [
          Icon(Icons.check_circle_rounded, size: 18, color: c.primary),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              '已选 ${_selectedIds.length} / 共 ${items.length} 笔',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w800,
                color: c.text,
              ),
            ),
          ),
          TextButton(
            key: const ValueKey('batch-select-all'),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
            onPressed: items.isEmpty ? null : () => _toggleSelectAll(items),
            child: Text(
              allSelected ? '取消全选' : '全选',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w800,
                color: c.pInk,
              ),
            ),
          ),
          TextButton(
            key: const ValueKey('batch-cancel'),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
            onPressed: _exitSelection,
            child: Text(
              '取消',
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                color: c.text2,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _batchAction({
    required String keyName,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool danger = false,
  }) {
    final c = context.colors;
    final fg = danger ? c.dangerInk : c.text;
    return Material(
      key: ValueKey(keyName),
      color: danger ? c.dangerTint : c.surface2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: danger ? c.danger.withValues(alpha: 0.3) : c.border,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15, color: fg),
              const SizedBox(width: 4),
              Text(
                label,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                  color: fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBatchBar(BuildContext context, List<BillListItem> items) {
    final c = context.colors;
    return SafeArea(
      top: false,
      child: Container(
        decoration: BoxDecoration(
          color: c.surface,
          border: Border(top: BorderSide(color: c.border)),
          boxShadow: c.shadow1,
        ),
        padding: const EdgeInsets.fromLTRB(10, 4, 10, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildSelectionBar(context, items),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                _batchAction(
                  keyName: 'batch-action-add-tag',
                  icon: Icons.label_outline_rounded,
                  label: '加标签',
                  onTap: () => _batchPickTags(add: true),
                ),
                _batchAction(
                  keyName: 'batch-action-remove-tag',
                  icon: Icons.label_off_outlined,
                  label: '去标签',
                  onTap: () => _batchPickTags(add: false),
                ),
                _batchAction(
                  keyName: 'batch-action-category',
                  icon: Icons.category_outlined,
                  label: '改分类',
                  onTap: _batchPickCategory,
                ),
                _batchAction(
                  keyName: 'batch-action-account',
                  icon: Icons.account_balance_wallet_outlined,
                  label: '改账户',
                  onTap: _batchPickAccount,
                ),
                _batchAction(
                  keyName: 'batch-action-member',
                  icon: Icons.person_outline_rounded,
                  label: '改成员',
                  onTap: _batchPickMember,
                ),
                _batchAction(
                  keyName: 'batch-action-reimburse',
                  icon: Icons.receipt_long_outlined,
                  label: '改报销',
                  onTap: _batchPickReimburse,
                ),
                _batchAction(
                  keyName: 'batch-action-counting',
                  icon: Icons.calculate_outlined,
                  label: '计不计入',
                  onTap: () => _batchMore(batchSetCounting, items),
                ),
                _batchAction(
                  keyName: 'batch-action-merge',
                  icon: Icons.call_merge_rounded,
                  label: '合并',
                  onTap: () => _batchMore(batchMerge, items),
                ),
                _batchAction(
                  keyName: 'batch-action-link',
                  icon: Icons.account_tree_outlined,
                  label: '设主从',
                  onTap: () => _batchMore(batchLink, items),
                ),
                _batchAction(
                  keyName: 'batch-action-delete',
                  icon: Icons.delete_outline_rounded,
                  label: '删除',
                  danger: true,
                  onTap: _batchDelete,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 不计入收支、合并、设主从：选中的账单按列表里的顺序交过去，做成了退出多选。
  Future<void> _batchMore(
    Future<void> Function(BuildContext, WidgetRef, List<BillListItem>, VoidCallback) action,
    List<BillListItem> items,
  ) async {
    if (_requireSelection().isEmpty) return;
    await action(context, ref, [for (final it in items) if (_selectedIds.contains(it.bill.id)) it], _exitSelection);
  }

  Future<void> _batchPickTags({required bool add}) async {
    final ids = _requireSelection();
    if (ids.isEmpty) return;
    final tags = ref.read(tagsProvider).value ?? const <Tag>[];
    if (tags.isEmpty) {
      showAppSnack(context, '还没有标签，可先到「我的 › 标签」新建');
      return;
    }
    final picked = await showTagPickerSheet(
      context,
      initialSelected: const <int>{},
      keyPrefix: 'batch-tag',
      confirmKey: 'batch-tag-confirm',
      title: add ? '给选中的 ${ids.length} 笔账单加标签' : '把选中的 ${ids.length} 笔账单去掉标签',
      confirmLabel: add ? '加上' : '去掉',
      allowEmptyConfirm: false,
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    try {
      final repo = ref.read(billRepositoryProvider);
      if (add) {
        await repo.batchAddTags(ids, picked.toList());
      } else {
        await repo.batchRemoveTags(ids, picked.toList());
      }
      if (!mounted) return;
      _exitSelection();
      showAppSnack(
        context,
        add ? '已为 ${ids.length} 笔账单加上标签' : '已从 ${ids.length} 笔账单去掉标签',
      );
    } catch (e) {
      if (mounted) showAppSnack(context, '批量操作失败：$e');
    }
  }

  Future<void> _batchPickCategory() async {
    final ids = _requireSelection();
    if (ids.isEmpty) return;
    final all = ref.read(categoriesProvider).value ?? const <Category>[];
    // 选中的都是收入就默认显示收入分类。
    final bills = await ref.read(billRepositoryProvider).getBillsByIds(ids);
    if (!mounted) return;
    final allIncome =
        bills.isNotEmpty && bills.every((b) => b.type == BillType.income);
    final picked = await showCategoryPickSheet(
      context,
      title: '把 ${ids.length} 笔账单改到分类',
      categories: all,
      kind: allIncome ? CategoryKind.income : CategoryKind.expense,
      allowKindSwitch: true,
      confirmLabel: '改到这里',
      keyPrefix: 'batch-category',
    );
    if (picked == null || !mounted) return;
    try {
      await ref.read(billRepositoryProvider).batchSetCategory(ids, picked.id);
      if (!mounted) return;
      _exitSelection();
      showAppSnack(
        context,
        '已把 ${ids.length} 笔账单改到「${categoryPathName(picked, all)}」',
      );
    } catch (e) {
      if (mounted) showAppSnack(context, '批量改分类失败：$e');
    }
  }

  Future<void> _batchPickAccount() async {
    final ids = _requireSelection();
    if (ids.isEmpty) return;
    final accounts = await ref
        .read(accountRepositoryProvider)
        .getAccounts(includeArchived: false);
    if (!mounted) return;
    if (accounts.isEmpty) {
      showAppSnack(context, '没有可用账户，请先到「我的 › 资产账户」新建');
      return;
    }
    final pickedId = await showAccountPicker(
      context,
      title: '把 ${ids.length} 笔账单改到账户…',
      accounts: accounts,
      keyPrefix: 'batch-account-',
    );
    if (pickedId == null || !mounted) return;
    final picked = accounts.firstWhere((a) => a.id == pickedId);
    try {
      await ref.read(billRepositoryProvider).batchSetAccount(ids, picked.id);
      if (!mounted) return;
      _exitSelection();
      showAppSnack(context, '已把 ${ids.length} 笔账单改到账户「${picked.name}」');
    } catch (e) {
      if (mounted) showAppSnack(context, '批量改账户失败：$e');
    }
  }

  Future<void> _batchPickMember() async {
    final ids = _requireSelection();
    if (ids.isEmpty) return;
    final members = ref.read(membersProvider).value ?? const <Member>[];
    if (members.isEmpty) {
      showAppSnack(context, '还没有成员');
      return;
    }
    final myMemberUuid = ref.read(ledgerIdentityProvider).memberUuid;
    final picked = await showOptionSheet<Member>(
      context,
      title: '把 ${ids.length} 笔账单改到成员…',
      options: members,
      keyOf: (m) => 'batch-member-${m.id}',
      labelOf: (m) => memberDisplayName(m, myMemberUuid),
      subtitleOf: (m) => memberRecorderLabel(m, myMemberUuid),
      leadingOf: (m, c) => MiniAvatar(
        name: memberAvatarName(m, myMemberUuid),
        slot: m.colorSlot,
        size: 20,
      ),
    );
    if (picked == null || !mounted) return;
    try {
      await ref.read(billRepositoryProvider).batchSetMember(ids, picked.id);
      if (!mounted) return;
      _exitSelection();
      showAppSnack(
        context,
        '已把 ${ids.length} 笔账单改到「${memberRecorderLabel(picked, myMemberUuid)}」名下',
      );
    } catch (e) {
      if (mounted) showAppSnack(context, '批量改成员失败：$e');
    }
  }

  Future<void> _batchPickReimburse() async {
    final ids = _requireSelection();
    if (ids.isEmpty) return;
    final picked = await showOptionSheet<ReimburseStatus>(
      context,
      title: '把 ${ids.length} 笔账单的报销状态改为…',
      options: const [
        ReimburseStatus.none,
        ReimburseStatus.pending,
        ReimburseStatus.done,
      ],
      keyOf: (s) => 'batch-reimburse-${s.name}',
      labelOf: (s) => switch (s) {
        ReimburseStatus.none => '不报销',
        ReimburseStatus.pending => '待报销',
        ReimburseStatus.done => '已报销（按全额）',
      },
      subtitleOf: (s) => switch (s) {
        ReimburseStatus.none => '清除报销状态和金额',
        ReimburseStatus.pending => '只标记，不从净额里扣除',
        ReimburseStatus.done => '每笔按原金额记为已报销，可在详情里改金额',
      },
    );
    if (picked == null || !mounted) return;
    try {
      await ref.read(billRepositoryProvider).batchSetReimbursement(ids, picked);
      if (!mounted) return;
      _exitSelection();
      showAppSnack(context, '已更新 ${ids.length} 笔账单的报销状态');
    } catch (e) {
      if (mounted) showAppSnack(context, '批量改报销失败：$e');
    }
  }

  Future<void> _batchDelete() async {
    final ids = _requireSelection();
    if (ids.isEmpty) return;
    final Set<Object> shown;
    try {
      shown = await ref.read(billRepositoryProvider).getDeletionPreview(ids);
    } catch (_) {
      if (mounted) showAppSnack(context, '读取账单失败，请重试');
      return;
    }
    if (!mounted) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final c = ctx.colors;
        return AlertDialog(
          backgroundColor: c.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          title: Text(
            '删除选中的 ${ids.length} 笔账单？',
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w800,
              color: c.text,
            ),
          ),
          content: Text(
            '账单的退款和图片也会一起删除；同步后对方手机上也会消失。',
            style: TextStyle(fontSize: 12, color: c.text2, height: 1.5),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text('取消', style: TextStyle(color: c.text2)),
            ),
            TextButton(
              key: const ValueKey('batch-delete-confirm'),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text(
                '删除',
                style: TextStyle(
                  color: c.dangerInk,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
          ],
        );
      },
    );
    if (ok != true || !mounted) return;
    try {
      final repo = ref.read(billRepositoryProvider);
      final deleted = await repo.batchDeleteBills(ids, expected: shown);
      if (!mounted) return;
      _exitSelection();
      if (deleted.isEmpty) {
        showAppSnack(context, '这些账单已被删除');
        return;
      }
      showAppSnack(
        context,
        '已删除 ${deleted.length} 笔账单',
        actionLabel: '撤销',
        onAction: () async {
          try {
            final n = await repo.restoreDeletions(deleted);
            if (mounted && n < deleted.length) showAppSnack(context, '已恢复 $n 笔，其他账单有变化，未恢复');
          } catch (_) {
            if (mounted) showAppSnack(context, '撤销失败，请检查账单');
          }
        },
      );
    } on EditConflict {
      if (mounted) showAppSnack(context, '账单、标签、退款或图片已有变化，请重新确认');
    } catch (e) {
      if (mounted) showAppSnack(context, '批量删除失败：$e');
    }
  }

  Widget _billsSliver(
    BuildContext context,
    AsyncValue<List<BillListItem>> billsAsync,
    List<BillListItem> items,
    List<_FeedRow> rows,
    Map<int, Category> categoryById,
    HomeLayout layout,
    String? readOnly,
  ) {
    final c = context.colors;
    if (items.isEmpty && billsAsync.isLoading) {
      return SliverFillRemaining(
        hasScrollBody: false,
        child: Center(
          child: SizedBox(
            width: 26,
            height: 26,
            child: CircularProgressIndicator(
              strokeWidth: 3,
              color: c.primary,
            ),
          ),
        ),
      );
    }
    if (items.isEmpty && readOnly == null && ref.watch(hasBillsProvider).value == false) {
      return SliverToBoxAdapter(
        child: FirstSteps(
          onPick: _startAiImport,
          onManual: () => context.push(AppRoutes.billNew),
        ),
      );
    }
    if (items.isEmpty) {
      return SliverFillRemaining(
        hasScrollBody: false,
        child: _EmptyState(
          onAiAdd: readOnly == null ? _startAiImport : null,
          onManualAdd: readOnly == null
              ? () => context.push(AppRoutes.billNew)
              : null,
        ),
      );
    }
    return SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        sliver: SliverList.builder(
          itemCount: rows.length,
          itemBuilder: (context, index) {
            final row = rows[index];
            if (row.isHeader) {
              return _DayHeader(
                day: row.day!,
                expenseCents: row.dayExpense!,
                incomeCents: row.dayIncome,
              );
            }
            final item = row.item!;
            final highlighted =
                _highlightBillId == item.bill.id;
            final card = BillCard(
              key: ValueKey('bill-${item.bill.id}'),
              item: item,
              images: layout.images,
              showTags: layout.cardTags,
              categoryPath: _categoryPath(item, categoryById),
              selected:
                  (_selecting &&
                      _selectedIds.contains(item.bill.id)) ||
                  highlighted,
              selectionMode: _selecting,
              onTap: () => _selecting
                  ? _toggleSelected(item.bill.id)
                  : context.push(
                      AppRoutes.billDetailPath(item.bill.id),
                    ),
              onLongPress: _selecting
                  ? null
                  : () => _enterSelection(item.bill.id),
              onThumbTap: _selecting
                  ? null
                  : (i) => openImageViewer(
                      context,
                      attachments: item.attachments,
                      mediaStore: ref.read(mediaStoreProvider),
                      initialIndex: i,
                    ),
            );
            if (_pendingJumpBillId == item.bill.id ||
                highlighted) {
              return KeyedSubtree(
                key: _jumpBillKey,
                child: card,
              );
            }
            return card;
          },
        ),
      );
  }

  /// 两排筛选挨着时留一点空。
  double _filterGap(HomeLayout layout, int i) => switch (i == 0 ? null : layout.blocks[i - 1]) {
    HomeBlock.members || HomeBlock.tags => 6,
    _ => 0,
  };

  Widget _monthNav() => _MonthNav(
    label: _monthLabel(_shownMonth),
    onPick: _pickMonth,
    onPrev: () => _shiftMonth(-1),
    onNext: _isCurrentMonth ? null : () => _shiftMonth(1),
  );

  String _statText(HomeStat stat, MonthSummary summary, List<BillListItem> items, int pendingReimburse, {required bool filtered}) {
    final now = DateTime.now();
    switch (stat) {
      case HomeStat.income:
        return formatCents(summary.incomeCents, withSymbol: true);
      case HomeStat.refunded:
        return '+${formatCents(summary.refundedCents, withSymbol: true)}';
      case HomeStat.balance:
        return _money(summary.balanceCents);
      case HomeStat.count:
        return '${summary.billCount} 笔';
      case HomeStat.reimburse:
        return formatCents(pendingReimburse, withSymbol: true);
      case HomeStat.today:
        if (!_isCurrentMonth) return '—';
        return _money(
          budgetSpentCents(items.where((it) => DateUtils.isSameDay(it.bill.occurredAt, now)), null, const []),
        );
      case HomeStat.daily:
        final days = _isCurrentMonth ? now.day : DateUtils.getDaysInMonth(_shownMonth.year, _shownMonth.month);
        return _money((summary.expenseNetCents / days).round());
      case HomeStat.budget:
        // 只看某个人、某个标签时，和总预算对不上。
        final budgets = ref.watch(budgetsProvider);
        if (budgets.hasError || !budgets.hasValue) return '—';
        final budget = budgets.requireValue
            .where((b) => b.categoryId == null && budgetPeriodFrom(b.period) == BudgetPeriod.monthly)
            .firstOrNull;
        if (budget == null) return '没设预算';
        return filtered ? '—' : _money(budget.amount - summary.expenseNetCents);
    }
  }

  Widget _buildHeader(BuildContext context, DateTime now) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Row(
        children: [
          Expanded(
            child: GestureDetector(
              key: const ValueKey('home-scroll-top'),
              behavior: HitTestBehavior.opaque,
              onTap: _scrollToTop,
              child: Row(
                children: [
                  const ChengtuanLogo(size: 36),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // 顶栏按钮多，窄屏 / 大字号时标题缩小、副标题截断，不折行把顶栏撑高。
                        FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: Text(
                            ref.watch(homeLayoutProvider).title,
                            maxLines: 1,
                            style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w800,
                              color: c.text,
                              height: 1.1,
                              letterSpacing: 0.4,
                            ),
                          ),
                        ),
                        const SizedBox(height: 3),
                        ValueListenableBuilder<bool>(
                          valueListenable: _scrolledDown,
                          builder: (context, down, _) => Text(
                            down
                                ? '点这里回到最上面 ↑'
                                : [
                                    friendlyDate(now),
                                    if (ref.watch(homeLayoutProvider).greeting case final g when g.isNotEmpty) g,
                                  ].join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: down
                                  ? FontWeight.w800
                                  : FontWeight.w600,
                              color: down ? c.pInk : c.text2,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          CandyIconButton(
            key: const ValueKey('home-search-button'),
            icon: Icons.search_rounded,
            tooltip: '搜索账单',
            size: 32,
            onTap: () => context.push(AppRoutes.search),
          ),
          const SizedBox(width: 4),
          CandyIconButton(
            key: const ValueKey('nav-stats'),
            icon: Icons.bar_chart_rounded,
            tooltip: '统计',
            size: 32,
            onTap: () => context.push(AppRoutes.stats),
          ),
          const _SyncDot(),
          const SizedBox(width: 4),
          Material(
            color: c.surface,
            shape: StadiumBorder(side: BorderSide(color: c.pLine, width: 1.5)),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: const ValueKey('home-manual-button'),
              onTap: ref.watch(ledgerReadOnlyReasonProvider) == null
                  ? () => context.push(AppRoutes.billNew)
                  : null,
              child: SizedBox(
                height: 32,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.add_rounded, size: 16, color: c.pInk),
                      const SizedBox(width: 2),
                      Text(
                        '记一笔',
                        // 按钮高度固定，字号再大也放不下，还会把顶栏挤溢出。
                        textScaler: MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.5),
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w800,
                          color: c.pInk,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _memberFilters(BuildContext context, List<Member> members, int? count, int pendingReimburseTotal) {
    final c = context.colors;
    final myMemberUuid = ref.watch(ledgerIdentityProvider).memberUuid;
    return SizedBox(
          height: 30,
          child: Row(
            children: [
              Expanded(
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.only(left: 16, right: 8),
                  children: [
                    _FilterPill(
                      label: '全部成员',
                      active: _memberId == null,
                      onTap: () => _setFilter(() => _memberId = null),
                    ),
                    for (final member in members) ...[
                      const SizedBox(width: 6),
                      _FilterPill(
                        label: memberDisplayName(member, myMemberUuid),
                        avatar: MiniAvatar(
                          name: memberAvatarName(member, myMemberUuid),
                          slot: member.colorSlot,
                          size: 18,
                        ),
                        active: _memberId == member.id,
                        onTap: () => _setFilter(() => _memberId = member.id),
                      ),
                    ],
                    const SizedBox(width: 6),
                    _FilterPill(
                      key: const ValueKey('reimburse-pending-filter'),
                      label: pendingReimburseTotal > 0
                          ? '待报销 ${formatCents(pendingReimburseTotal, withSymbol: true)}'
                          : '待报销',
                      active: _pendingReimburseOnly,
                      onTap: () => _setFilter(
                        () => _pendingReimburseOnly = !_pendingReimburseOnly,
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(left: 6, right: 16),
                child: Text(
                  count == null ? '' : '共 $count 笔 · ${_isCurrentMonth ? '本月' : _monthLabel(_shownMonth)}',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    color: c.text2,
                  ),
                ),
              ),
            ],
          ),
        );
  }

  Widget _tagFilters(BuildContext context, List<Tag> tags, int? selectedTagId) {
    final c = context.colors;
    final idSet = {for (final t in tags) t.id};
    final tops = tags
        .where((t) => t.parentId == null || !idSet.contains(t.parentId))
        .toList();
    Tag? selectedTag;
    for (final t in tags) {
      if (t.id == selectedTagId) {
        selectedTag = t;
        break;
      }
    }
    Tag? activeTop;
    final selected = selectedTag;
    if (selected != null) {
      if (selected.parentId == null) {
        activeTop = selected;
      } else {
        for (final t in tops) {
          if (t.id == selected.parentId) {
            activeTop = t;
            break;
          }
        }
      }
    }
    final top = activeTop;
    final topChildren = top == null
        ? const <Tag>[]
        : tags.where((t) => t.parentId == top.id).toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (tops.isNotEmpty)
          SizedBox(
            height: 30,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.only(left: 16, right: 8),
              children: [
                _FilterPill(
                  key: const ValueKey('tag-filter-all'),
                  label: '全部标签',
                  active: selectedTagId == null,
                  onTap: () => _setFilter(() => _tagId = null),
                ),
                for (final t in tops) ...[
                  const SizedBox(width: 6),
                  _FilterPill(
                    key: ValueKey('tag-filter-${t.id}'),
                    label: tagLabel(t.name, emoji: t.emoji),
                    background: tagBackground(c, t.name, color: t.color),
                    foreground: tagForeground(c, t.name, color: t.color),
                    borderColor: tagBorderColor(c, t.name, color: t.color),
                    active: selectedTagId == t.id || selected?.parentId == t.id,
                    onTap: () => _setFilter(() => _tagId = t.id),
                  ),
                ],
              ],
            ),
          ),
        if (top != null && topChildren.isNotEmpty) ...[
          const SizedBox(height: 6),
          SizedBox(
            height: 30,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.only(left: 16, right: 8),
              children: [
                _FilterPill(
                  key: ValueKey('tag-filter-parent-all-${top.id}'),
                  label: '含二级标签',
                  active: selectedTagId == top.id,
                  onTap: () => _setFilter(() => _tagId = top.id),
                ),
                for (final child in topChildren) ...[
                  const SizedBox(width: 6),
                  _FilterPill(
                    key: ValueKey('tag-filter-${child.id}'),
                    label: tagLabel(
                      child.name,
                      parentName: top.name,
                      emoji: child.emoji,
                    ),
                    background: tagBackground(
                      c,
                      child.name,
                      color: child.color,
                    ),
                    foreground: tagForeground(
                      c,
                      child.name,
                      color: child.color,
                    ),
                    borderColor: tagBorderColor(
                      c,
                      child.name,
                      color: child.color,
                    ),
                    active: selectedTagId == child.id,
                    onTap: () => _setFilter(() => _tagId = child.id),
                  ),
                ],
              ],
            ),
          ),
        ],
      ],
    );
  }

  List<_FeedRow> _buildRows(List<BillListItem> items) {
    final buckets = <DateTime, List<BillListItem>>{};
    for (final item in items) {
      final t = item.bill.occurredAt;
      final day = DateTime(t.year, t.month, t.day);
      buckets.putIfAbsent(day, () => []).add(item);
    }
    final rows = <_FeedRow>[];
    buckets.forEach((day, dayItems) {
      var expense = 0;
      var income = 0;
      for (final item in dayItems) {
        if (item.bill.type == BillType.expense) expense += item.countedCents;
        if (item.bill.type == BillType.income) income += item.countedCents;
      }
      rows.add(_FeedRow.header(day, expense, income));
      for (final item in dayItems) {
        rows.add(_FeedRow.bill(item));
      }
    });
    return rows;
  }

  String _categoryPath(BillListItem item, Map<int, Category> byId) {
    final cat = item.category;
    if (cat == null) return '未分类';
    final parent = cat.parentId == null ? null : byId[cat.parentId];
    return parent == null ? cat.name : '${parent.name} / ${cat.name}';
  }
}

class _FeedRow {
  _FeedRow.header(DateTime this.day, int this.dayExpense, this.dayIncome)
    : item = null;
  _FeedRow.bill(BillListItem this.item)
    : day = null,
      dayExpense = 0,
      dayIncome = 0;

  final DateTime? day;
  final int? dayExpense;
  final int dayIncome;
  final BillListItem? item;

  bool get isHeader => day != null;
}

class _DayHeader extends StatelessWidget {
  const _DayHeader({
    required this.day,
    required this.expenseCents,
    this.incomeCents = 0,
  });

  final DateTime day;
  final int expenseCents;
  final int incomeCents;

  /// 只有收入的一天（如发工资）显示「当日收入」，不再显示「当日支出 ¥0.00」。
  String get _totals {
    if (incomeCents == 0) return '当日支出 ${_money(expenseCents)}';
    if (expenseCents == 0) return '当日收入 ${_money(incomeCents)}';
    return '支出 ${_money(expenseCents)} · 收入 ${_money(incomeCents)}';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 4, 2, 6),
      child: Row(
        children: [
          Text(
            dayLabel(day),
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w800,
              color: c.text,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _totals,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.right,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
                color: c.text2,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _FilterPill extends StatelessWidget {
  const _FilterPill({
    super.key,
    required this.label,
    required this.active,
    required this.onTap,
    this.avatar,
    this.background,
    this.foreground,
    this.borderColor,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;
  final Widget? avatar;
  final Color? background;
  final Color? foreground;
  final Color? borderColor;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Material(
      color: active ? c.text : (background ?? c.surface),
      shape: StadiumBorder(
        side: BorderSide(color: active ? c.text : (borderColor ?? c.border)),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          height: 30,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (avatar != null) ...[avatar!, const SizedBox(width: 5)],
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: active ? c.bg : (foreground ?? c.text2),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DecoCircle extends StatelessWidget {
  const _DecoCircle({required this.size, required this.color});

  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    );
  }
}

class _SummaryCard extends StatelessWidget {
  const _SummaryCard({
    required this.summary,
    required this.pending,
    required this.monthLabel,
    required this.isCurrentMonth,
    required this.monthNav,
    required this.stats,
    required this.jar,
  });

  final MonthSummary summary;
  final bool pending;
  final String monthLabel;
  final bool isCurrentMonth;
  final Widget monthNav;
  final List<(String, String)> stats;

  /// 右边的存钱罐。
  final bool jar;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 11),
      padding: const EdgeInsets.fromLTRB(16, 7, 16, 12),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(20),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [c.pTint, c.pTint2],
        ),
        border: Border.all(color: c.pLine),
        boxShadow: [
          BoxShadow(
            color: c.primary.withValues(alpha: 0.15),
            blurRadius: 18,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      clipBehavior: Clip.hardEdge,
      child: Stack(
        clipBehavior: Clip.hardEdge,
        children: [
          Positioned(
            right: -34,
            top: -44,
            child: _DecoCircle(
              size: 120,
              color: c.surface.withValues(alpha: 0.42),
            ),
          ),
          Positioned(
            right: 38,
            top: -30,
            child: _DecoCircle(
              size: 60,
              color: c.surface.withValues(alpha: 0.30),
            ),
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              monthNav,
              const SizedBox(height: 2),
              Text(
                pending ? '支出更新中，暂时显示上次结果' : '${isCurrentMonth ? '本月' : monthLabel}支出（已扣退款/报销）',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: c.text2,
                  letterSpacing: 0.3,
                ),
              ),
              Text(
                _money(summary.expenseNetCents),
                key: const ValueKey('home-expense'),
                style: TextStyle(
                  fontSize: 33,
                  fontWeight: FontWeight.w800,
                  height: 1.12,
                  letterSpacing: -0.3,
                  color: c.text,
                ),
              ),
              if (stats.isNotEmpty) ...[
                const SizedBox(height: 7),
                Padding(
                  padding: EdgeInsets.only(right: jar ? 78 : 0),
                  child: Row(
                    children: [
                      for (final (i, (label, value)) in stats.indexed) ...[
                        if (i > 0) const SizedBox(width: 8),
                        Expanded(child: _SummaryStat(label: label, value: value)),
                      ],
                    ],
                  ),
                ),
              ],
            ],
          ),
          if (jar)
            Positioned(
              right: 10,
              top: 34,
              child: IgnorePointer(child: JarIllustration(size: 86)),
            ),
        ],
      ),
    );
  }
}

/// 换月份：前一月、点月份挑、后一月。
class _MonthNav extends StatelessWidget {
  const _MonthNav({required this.label, required this.onPick, required this.onPrev, required this.onNext});

  final String label;
  final VoidCallback onPick;
  final VoidCallback onPrev;
  final VoidCallback? onNext;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _MonthArrow(
          key: const ValueKey('home-prev-month'),
          icon: Icons.chevron_left_rounded,
          alignment: Alignment.centerLeft,
          onTap: onPrev,
        ),
        // 箭头和月份胶囊看起来小，点击区域放大到 36dp 高。
        GestureDetector(
          key: const ValueKey('home-month-pill'),
          behavior: HitTestBehavior.opaque,
          onTap: onPick,
          child: Container(
            height: 36,
            alignment: Alignment.center,
            child: Container(
              height: 26,
              padding: const EdgeInsets.symmetric(horizontal: 9),
              decoration: BoxDecoration(
                color: c.surface.withValues(alpha: 0.72),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: c.pLine),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w800,
                      color: c.text2,
                    ),
                  ),
                  Icon(
                    Icons.expand_more_rounded,
                    size: 14,
                    color: c.text2,
                  ),
                ],
              ),
            ),
          ),
        ),
        _MonthArrow(
          key: const ValueKey('home-next-month'),
          icon: Icons.chevron_right_rounded,
          onTap: onNext,
        ),
      ],
    );
  }
}

class _SummaryStat extends StatelessWidget {
  const _SummaryStat({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 9.5,
            fontWeight: FontWeight.w700,
            color: c.text2,
          ),
        ),
        const SizedBox(height: 1),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(
            value,
            maxLines: 1,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w800,
              color: c.text,
            ),
          ),
        ),
      ],
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.onAiAdd, required this.onManualAdd});

  /// 当前账本不能记账时为 null。
  final VoidCallback? onAiAdd;
  final VoidCallback? onManualAdd;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 84,
              height: 84,
              decoration: BoxDecoration(color: c.pTint, shape: BoxShape.circle),
              child: Icon(Icons.savings_outlined, size: 40, color: c.primary),
            ),
            const SizedBox(height: 14),
            Text(
              '还没有账单',
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w800,
                color: c.text,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              '点下面的「图记」，选张付款截图就能记',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: c.text2,
              ),
            ),
            const SizedBox(height: 12),
            CandyPillButton(
              label: '选截图记账',
              icon: Icons.photo_library_rounded,
              height: 36,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              onTap: onAiAdd,
            ),
            const SizedBox(height: 4),
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onManualAdd,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                child: Text(
                  '手动记一笔',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: c.pInk,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _HomeBottomBar extends StatelessWidget {
  const _HomeBottomBar({
    required this.onAdd,
    required this.tab,
    required this.onSelect,
  });

  final VoidCallback? onAdd;
  final HomeTab tab;
  final ValueChanged<HomeTab> onSelect;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      decoration: BoxDecoration(
        color: c.glass,
        border: Border(top: BorderSide(color: c.border)),
        boxShadow: [
          BoxShadow(
            color: c.text.withValues(alpha: 0.06),
            blurRadius: 18,
            offset: const Offset(0, -6),
          ),
        ],
      ),
      child: SafeArea(
        top: false,
        // 导航栏高度固定：字号放大时标签最多放大到 1.15 倍，避免「AI 助手」被裁掉。
        child: MediaQuery.withClampedTextScaling(
          maxScaleFactor: 1.15,
          child: SizedBox(
            height: 72,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                _NavItem(
                  key: const ValueKey('nav-bills'),
                  icon: Icons.receipt_long_outlined,
                  label: '账单',
                  active: tab == HomeTab.bills,
                  onTap: () => onSelect(HomeTab.bills),
                ),
                _NavItem(
                  key: const ValueKey('nav-time'),
                  icon: Icons.auto_stories_outlined,
                  label: '时光',
                  active: tab == HomeTab.time,
                  onTap: () => onSelect(HomeTab.time),
                ),
                _NavFab(onTap: onAdd),
                _NavItem(
                  key: const ValueKey('nav-assistant'),
                  icon: Icons.chat_bubble_outline_rounded,
                  label: 'AI 助手',
                  active: tab == HomeTab.assistant,
                  onTap: () => onSelect(HomeTab.assistant),
                ),
                _NavItem(
                  key: const ValueKey('nav-me'),
                  icon: Icons.person_outline_rounded,
                  label: '我的',
                  active: tab == HomeTab.me,
                  onTap: () => onSelect(HomeTab.me),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _NavItem extends StatelessWidget {
  const _NavItem({
    super.key,
    required this.icon,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final color = active ? c.pInk : c.text2;
    return Semantics(
      selected: active,
      button: true,
      child: InkResponse(
        onTap: onTap,
        radius: 32,
        child: SizedBox(
          width: 60,
          height: 56,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                width: 46, height: 30,
                decoration: BoxDecoration(
                  color: active ? c.pTint2 : null,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Icon(icon, size: 22, color: color),
              ),
              const SizedBox(height: 3),
              Text(
                label,
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w800,
                  color: color,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 底部正中的「图记」：选截图，AI 照着图记账。
class _NavFab extends StatefulWidget {
  const _NavFab({required this.onTap});

  /// 当前账本不能记账时为 null。
  final VoidCallback? onTap;

  @override
  State<_NavFab> createState() => _NavFabState();
}

class _NavFabState extends State<_NavFab> {
  static const _size = 60.0;
  bool _pressed = false;

  void _press(bool value) => setState(() => _pressed = value);

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final enabled = widget.onTap != null;
    return Semantics(
      button: true,
      enabled: enabled,
      label: '图记，选截图记账',
      excludeSemantics: true,
      child: GestureDetector(
        key: const ValueKey('home-ai-button'),
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        onTapDown: enabled ? (_) => _press(true) : null,
        onTapUp: (_) => _press(false),
        onTapCancel: () => _press(false),
        child: Opacity(
          opacity: enabled ? 1 : 0.45,
          child: SizedBox(
            width: _size + 8,
            height: 72,
            child: Stack(
              clipBehavior: Clip.none,
              alignment: Alignment.topCenter,
              children: [
                // 图标比导航栏高出一截，更显眼。
                Positioned(
                  top: -22,
                  child: AnimatedScale(
                    scale: _pressed ? 0.9 : 1,
                    duration: const Duration(milliseconds: 110),
                    child: Container(
                      width: _size + 6,
                      height: _size + 6,
                      padding: const EdgeInsets.all(3),
                      decoration: BoxDecoration(
                        color: c.surface,
                        shape: BoxShape.circle,
                        boxShadow: c.shadowPrimary,
                      ),
                      child: const TujiIcon(size: _size),
                    ),
                  ),
                ),
                Positioned(
                  bottom: 6,
                  child: Text(
                    '图记',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      color: c.pInk,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SyncDot extends ConsumerWidget {
  const _SyncDot();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    if (ref.watch(p2pLedgerServiceProvider) != null) {
      final backend = ref.watch(syncBackendProvider);
      return ListenableBuilder(
        listenable: backend,
        builder: (context, _) {
          final SyncStatus(:phase, :pendingCount) = backend.status;
          return _dot(
            context,
            color: syncPhaseColor(c, phase),
            label:
                '设备直连：${syncPhaseLabel(phase)}'
                '${pendingCount > 0 ? ' · 还有 $pendingCount 条没同步' : ''}',
            route: AppRoutes.ledgerSyncMode,
          );
        },
      );
    }
    final service = ref.watch(syncServiceProvider);
    return ListenableBuilder(
      listenable: service,
      builder: (context, _) => _dot(
        context,
        color: switch (service.state) {
          SyncState.idle => c.success,
          SyncState.syncing => c.primary,
          SyncState.offline => c.text2,
          SyncState.error || SyncState.unauthorized => c.danger,
          SyncState.notLoggedIn => c.text2.withValues(alpha: 0.35),
        },
        label:
            '服务器同步：${service.stateLabel}'
            '${service.pendingCount > 0 ? ' · 待推送 ${service.pendingCount} 条' : ''}',
        route: AppRoutes.ledgerSyncMode,
      ),
    );
  }

  Widget _dot(
    BuildContext context, {
    required Color color,
    required String label,
    required String route,
  }) => Tooltip(
    message: label,
    child: Semantics(
      label: label,
      button: true,
      child: GestureDetector(
        key: const ValueKey('home-sync-dot'),
        behavior: HitTestBehavior.opaque,
        onTap: () => context.push(route),
        child: SizedBox(
          width: 32,
          height: 32,
          child: Center(
            child: Container(
              width: 9,
              height: 9,
              decoration: BoxDecoration(
                color: color,
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(
                    color: color.withValues(alpha: 0.35),
                    blurRadius: 4,
                    spreadRadius: 1,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

class _MonthArrow extends StatelessWidget {
  const _MonthArrow({
    super.key,
    required this.icon,
    required this.onTap,
    this.alignment = Alignment.center,
  });

  final IconData icon;
  final VoidCallback? onTap;
  final Alignment alignment;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final enabled = onTap != null;
    return Semantics(
      button: true,
      enabled: enabled,
      label: icon == Icons.chevron_left_rounded ? '上个月' : '下个月',
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        // 圆钮 26dp，点击区域 36dp。
        child: Container(
          width: 36,
          height: 36,
          alignment: alignment,
          child: Container(
            width: 26,
            height: 26,
            decoration: BoxDecoration(
              color: c.surface.withValues(alpha: enabled ? 0.72 : 0.3),
              shape: BoxShape.circle,
              border: Border.all(color: c.pLine),
            ),
            child: Icon(
              icon,
              size: 17,
              color: enabled ? c.text2 : c.text2.withValues(alpha: 0.35),
            ),
          ),
        ),
      ),
    );
  }
}

/// 截屏记账想用却用不了的几种情况。
enum _CaptureTrouble {
  /// 系统里的无障碍被关掉了。
  off,

  /// 无障碍开着，服务却没在运行。
  stalled,

  /// 无障碍开好了，应用里的「启用截屏记账」还没动过。
  oneStepLeft,

  /// 换包名前的旧版橙团，它的无障碍还开着。
  otherEdition,
}
