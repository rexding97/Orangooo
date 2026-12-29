import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../ai/agent_icon_actions.dart';
import '../../ai/ai_server.dart';
import '../../ai/assistant_api.dart';
import '../../ai/assistant_bill_set.dart';
import '../../ai/assistant_controller.dart';
import '../../ai/import/import_file.dart';
import '../../ai/import/import_file_picker.dart';
import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/format.dart';
import '../../core/utils/tag_style.dart';
import '../../core/utils/money.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/database/tables.dart' show ReimburseStatus;
import '../add_bill/add_bill_page.dart';
import '../ai_import/ai_import_page.dart';
import '../bill_detail/duplicate_bills.dart';
import '../ledgers/ledger_writable.dart';
import '../settings/ai_server_gate.dart';
import 'bill_set_page.dart';
import 'import_preview_page.dart';

/// AI 助手：问账本（查账、对比、分析建议）+ 说话记账。
///
/// 请求在 [assistantProvider] 里后台进行，离开页面再回来能看到回答。
class AssistantPage extends ConsumerStatefulWidget {
  const AssistantPage({super.key, this.pickFile = false, this.onBack, this.active = true});

  final VoidCallback? onBack;
  final bool active;

  /// 进来就打开文件选择（从「导入账单文件」进入）。
  final bool pickFile;

  @override
  ConsumerState<AssistantPage> createState() => _AssistantPageState();
}

class _AssistantPageState extends ConsumerState<AssistantPage> {
  final TextEditingController _input = TextEditingController();
  final ScrollController _scroll = ScrollController();
  final GlobalKey _lastMessageKey = GlobalKey();
  late final AssistantController _ctrl = ref.read(assistantProvider.notifier);
  int _lastCount = 0;
  double _lastInset = 0;

  static const _askExamples = [
    '这个月花了多少？',
    '上个月和这个月比，钱多花在哪了？',
    '最近一个月奶茶喝了多少钱？',
    '帮我看看这个月哪里能省点钱',
  ];
  static const _editExamples = ['把没有分类的账单找出来', '上个月的打车都标成待报销'];
  static const _recordExamples = ['中午吃面 25 微信', '昨天打车回家 32.5'];

  @override
  void initState() {
    super.initState();
    // 离开页面前没发出去的话，回来接着写。
    _input.text = _ctrl.inputDraft;
    _input.addListener(_rememberInput);
    _ctrl.syncWithStorage();
    _ctrl.openPage
      ..value = ''
      ..addListener(_openPage);
    if (widget.pickFile) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _pickFile());
    }
  }

  @override
  void didUpdateWidget(AssistantPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.active && widget.active) {
      // 切走时完成的请求只留卡片，避免下次去同一页面时通知被去重。
      _ctrl.openPage.value = '';
      _ctrl.syncWithStorage();
      if (_input.text != _ctrl.inputDraft) _input.text = _ctrl.inputDraft;
    }
  }

  /// 助手要打开页面：人还在这一页才跳，已经去别处了就不打扰，卡片上还有按钮。
  void _openPage() {
    if (!widget.active || !mounted || ModalRoute.of(context)?.isCurrent != true) return;
    final location = _ctrl.openPage.value;
    if (location.isEmpty) return;
    _ctrl.openPage.value = '';
    _goTo(location);
  }

  /// 首页在最底下，回到那里；其他的叠在对话上面，按返回还能接着说。
  void _goTo(String location) {
    FocusScope.of(context).unfocus();
    if (location == AppRoutes.home) {
      context.go(location);
    } else if (location == AppRoutes.pending) {
      unawaited(_openPending());
    } else {
      context.push(location);
    }
  }

  Future<void> _openPending() async {
    final saved = await context.push<AiImportSaveResult>(AppRoutes.pending);
    if (saved == null || saved.count == 0 || !mounted) return;
    final undo = saved.undo;
    showAppSnack(
      context,
      '记好了 ${saved.count} 笔${saved.held > 0 ? '，还有 ${saved.held} 笔待核对' : ''}',
      actionLabel: undo == null ? null : '撤销',
      onAction: undo == null ? null : () => saved.undoWithFeedback(context),
    );
  }

  /// 选好、还没发出去的账单文件。
  ImportFile? _file;
  bool _opening = false;

  /// 选账单文件 → 打开；有密码就问，密码只在手机上用。
  Future<void> _pickFile() async {
    if (_opening) return;
    final picker = ref.read(importFilePickerProvider);
    try {
      setState(() => _opening = true);
      final picked = await picker.pick();
      if (picked == null || !mounted) return;
      String? password;
      while (true) {
        try {
          final file = await openImportFile(
            picked.path,
            name: picked.name,
            password: password,
            decodeLegacy: picker.decodeLegacyText,
          );
          if (!mounted) return file.close();
          _file?.close();
          setState(() => _file = file);
          return;
        } on ImportFileException catch (e) {
          if (!e.needPassword || !mounted) rethrow;
          password = await _askPassword(picked.name, wrong: password != null);
          if (password == null) return;
        }
      }
    } on ImportFileException catch (e) {
      if (mounted) showAppSnack(context, e.message);
    } catch (e) {
      if (mounted) showAppSnack(context, '文件打不开：$e');
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  Future<String?> _askPassword(String name, {required bool wrong}) async {
    final ctrl = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: ctx.colors.surface,
        title: Text(wrong ? '密码不对，再试一次' : '这个压缩包有密码'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '微信、支付宝会把密码发在官方消息里。密码只在手机上用来打开这个文件，不会发给 AI。',
              style: TextStyle(fontSize: 12, color: ctx.colors.text2, height: 1.5),
            ),
            const SizedBox(height: 10),
            TextField(
              key: const ValueKey('import-password'),
              controller: ctrl,
              autofocus: true,
              decoration: InputDecoration(hintText: name),
              onSubmitted: (v) => Navigator.of(ctx).pop(v),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('取消')),
          TextButton(
            key: const ValueKey('import-password-ok'),
            onPressed: () => Navigator.of(ctx).pop(ctrl.text),
            child: const Text('打开'),
          ),
        ],
      ),
    );
    final password = text?.trim() ?? '';
    return password.isEmpty ? null : password;
  }

  void _rememberInput() => _ctrl.inputDraft = _input.text;

  @override
  void dispose() {
    _file?.close();
    _ctrl.openPage.removeListener(_openPage);
    _input.removeListener(_rememberInput);
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _send([String? preset]) {
    final text = (preset ?? _input.text).trim();
    final file = _file;
    if (text.isEmpty && file == null) return;
    final ctrl = ref.read(assistantProvider.notifier);
    if (ctrl.busy) {
      showAppSnack(context, '上一句还在处理，稍等一下～');
      return;
    }
    if (preset == null) _input.clear();
    FocusScope.of(context).unfocus();
    if (file != null) setState(() => _file = null);
    ctrl.send(text, file: file);
  }

  /// 记账示例只填进输入框，改成自己的金额再发。
  void _fillExample(String text) {
    _input.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }

  /// 滚到底；如果最后一条回答很长，停在它的开头，方便从头读。
  void _scrollToEndSoon({bool revealLastTop = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!_scroll.hasClients) return;
      await _scroll.animateTo(
        _scroll.position.maxScrollExtent,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
      );
      if (!revealLastTop || !mounted) return;
      final ctx = _lastMessageKey.currentContext;
      if (ctx == null || !ctx.mounted) return;
      await Scrollable.ensureVisible(
        ctx,
        alignment: 0,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOut,
      );
    });
  }

  Future<void> _confirmClear() async {
    final c = context.colors;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: c.surface,
        title: const Text('清空对话？'),
        content: const Text('只清空聊天记录，已经保存和修改的账单不受影响；之后就不能在这里撤销以前的修改了。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          TextButton(
            key: const ValueKey('assistant-clear-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('清空', style: TextStyle(color: c.dangerInk)),
          ),
        ],
      ),
    );
    if (ok == true) ref.read(assistantProvider.notifier).clear();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final messages = ref.watch(assistantProvider);
    final busy = assistantBusy(messages);
    final signature = messages.fold<int>(
      messages.length,
      (s, m) => s * 31 + m.status.index + m.text.length,
    );
    if (signature != _lastCount) {
      _lastCount = signature;
      final last = messages.isEmpty ? null : messages.last;
      _scrollToEndSoon(
        revealLastTop:
            last != null &&
            !last.fromUser &&
            last.status != AssistantMsgStatus.pending,
      );
    }
    // 键盘弹起时把最新的消息顶上来，不被挡住。
    final inset = MediaQuery.viewInsetsOf(context).bottom;
    if (inset > _lastInset && messages.isNotEmpty) _scrollToEndSoon();
    _lastInset = inset;
    return Scaffold(
      backgroundColor: c.bg,
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: SizedBox(
                height: 46,
                child: Row(
                  children: [
                    CandyIconButton(
                      icon: Icons.chevron_left_rounded,
                      tooltip: '返回',
                      onTap: widget.onBack ?? () => context.pop(),
                    ),
                    Expanded(
                      child: Center(
                        child: Text(
                          'AI 助手',
                          style: TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w800,
                            color: c.text,
                          ),
                        ),
                      ),
                    ),
                    if (messages.isEmpty)
                      const SizedBox(width: 36)
                    else
                      CandyIconButton(
                        key: const ValueKey('assistant-clear'),
                        icon: Icons.delete_sweep_outlined,
                        tooltip: '清空对话',
                        onTap: _confirmClear,
                      ),
                  ],
                ),
              ),
            ),
            Expanded(
              child: messages.isEmpty
                  ? _buildWelcome(c)
                  : ListView.builder(
                      key: const ValueKey('assistant-list'),
                      controller: _scroll,
                      padding: const EdgeInsets.fromLTRB(14, 6, 14, 14),
                      itemCount: messages.length,
                      itemBuilder: (context, i) {
                        final m = messages[i];
                        final showTime = i == 0 ||
                            m.createdAt.difference(messages[i - 1].createdAt).inMinutes >= 60;
                        final last = i == messages.length - 1;
                        return Column(
                          key: last ? _lastMessageKey : null,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (showTime)
                              Padding(
                                padding: const EdgeInsets.only(top: 4, bottom: 10),
                                child: Text(
                                  shortDateTime(m.createdAt),
                                  textAlign: TextAlign.center,
                                  style: TextStyle(fontSize: 10, color: c.text2),
                                ),
                              ),
                            _buildMessage(c, m),
                            if (last && m.suggestions.isNotEmpty) _buildSuggestions(c, m),
                          ],
                        );
                      },
                    ),
            ),
            _buildInput(c, busy),
          ],
        ),
      ),
    );
  }

  Widget _buildWelcome(AppColors c) {
    Widget chip(String text, IconData icon, {bool fill = false}) => Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: c.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: c.border),
        ),
        child: InkWell(
          key: ValueKey('assistant-example-$text'),
          borderRadius: BorderRadius.circular(14),
          onTap: () => fill ? _fillExample(text) : _send(text),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Row(
              children: [
                Icon(icon, size: 16, color: c.pInk),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    text,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: c.text,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    Widget label(String text) => Padding(
      padding: const EdgeInsets.only(bottom: 8, top: 6),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w800,
          color: c.text2,
        ),
      ),
    );
    return ListView(
      padding: const EdgeInsets.fromLTRB(18, 10, 18, 18),
      children: [
        Icon(Icons.auto_awesome_rounded, size: 34, color: c.primary),
        const SizedBox(height: 10),
        Text(
          '你好，我是橙团记账的 AI 助手',
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w800,
            color: c.text,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '问账、批量整理、导入文件，或者说一句话记账',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 11.5, color: c.text2),
        ),
        const SizedBox(height: 16),
        label('问账本'),
        for (final t in _askExamples) chip(t, Icons.query_stats_rounded),
        label('批量整理（改之前会先给你看清单）'),
        chip(_editExamples[0], Icons.checklist_rounded),
        chip(_editExamples[1], Icons.checklist_rounded, fill: true),
        label('导入账单'),
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: OutlinedButton.icon(
            key: const ValueKey('assistant-import'),
            onPressed: _opening ? null : _pickFile,
            icon: const Icon(Icons.attach_file_rounded, size: 17),
            label: const Text('选微信、支付宝或其他软件导出的文件'),
          ),
        ),
        label('说话记账（点一下填进输入框，改好再发）'),
        for (final t in _recordExamples)
          chip(t, Icons.edit_note_rounded, fill: true),
        const SizedBox(height: 10),
        Text(
          '查账时，和问题相关的账单（金额、分类、标题、备注，会按规则遮挡手机号、卡号和详细地址，可能有遗漏）会发给 AI 用来回答。',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 10, color: c.text2, height: 1.5),
        ),
      ],
    );
  }

  Widget _buildMessage(AppColors c, AssistantMessage m) {
    if (m.fromUser) {
      return Align(
        alignment: Alignment.centerRight,
        child: Container(
          key: ValueKey('assistant-msg-${m.id}'),
          constraints: BoxConstraints(
            maxWidth: MediaQuery.sizeOf(context).width * 0.78,
          ),
          margin: const EdgeInsets.only(bottom: 10, left: 40),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          decoration: BoxDecoration(
            color: c.primary,
            borderRadius: const BorderRadius.only(
              topLeft: Radius.circular(16),
              topRight: Radius.circular(16),
              bottomLeft: Radius.circular(16),
              bottomRight: Radius.circular(4),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (m.fileName.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 3),
                  child: Text.rich(
                    TextSpan(
                      children: [
                        WidgetSpan(
                          alignment: PlaceholderAlignment.middle,
                          child: Icon(Icons.description_outlined, size: 15, color: c.onPrimary),
                        ),
                        TextSpan(text: ' ${m.fileName}'),
                      ],
                    ),
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: c.onPrimary),
                  ),
                ),
              Text(
                m.text,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: c.onPrimary,
                  height: 1.45,
                ),
              ),
            ],
          ),
        ),
      );
    }
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        key: ValueKey('assistant-msg-${m.id}'),
        constraints: BoxConstraints(
          maxWidth: MediaQuery.sizeOf(context).width * 0.88,
        ),
        margin: const EdgeInsets.only(bottom: 10, right: 20),
        padding: const EdgeInsets.fromLTRB(12, 9, 12, 10),
        decoration: BoxDecoration(
          color: m.status == AssistantMsgStatus.error
              ? c.dangerTint
              : c.surface,
          border: Border.all(color: c.border),
          borderRadius: const BorderRadius.only(
            topLeft: Radius.circular(16),
            topRight: Radius.circular(16),
            bottomLeft: Radius.circular(4),
            bottomRight: Radius.circular(16),
          ),
          boxShadow: c.shadow1,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (m.status == AssistantMsgStatus.pending)
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: c.primary,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    m.pendingHint,
                    key: const ValueKey('assistant-pending'),
                    style: TextStyle(fontSize: 12, color: c.text2),
                  ),
                ],
              )
            else
              _LinkedText(
                key: ValueKey('assistant-reply-${m.id}'),
                text: m.text,
                links: m.links,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: m.status == AssistantMsgStatus.error
                      ? c.dangerInk
                      : c.text,
                  height: 1.55,
                ),
                linkColor: c.pInk,
                onTap: (link) => link.billId != null
                    ? context.push(AppRoutes.billDetailPath(link.billId!))
                    : _openBills(link.query!, link.billIds),
              ),
            if (m.status == AssistantMsgStatus.error) ...[
              const SizedBox(height: 6),
              Wrap(
                spacing: 4,
                children: [
                  if (m.errorCode == 'not_logged_in' || isTrialEnded(m.errorCode))
                    TextButton.icon(
                      key: ValueKey('assistant-login-${m.id}'),
                      style: TextButton.styleFrom(foregroundColor: c.dangerInk),
                      onPressed: () => context.push(AppRoutes.account),
                      icon: const Icon(Icons.login_rounded, size: 16),
                      label: const Text('去登录'),
                    ),
                  if (isTrialEnded(m.errorCode))
                    TextButton.icon(
                      key: ValueKey('assistant-own-ai-${m.id}'),
                      style: TextButton.styleFrom(foregroundColor: c.dangerInk),
                      onPressed: () => context.push(AppRoutes.settingsAiChannel),
                      icon: const Icon(Icons.key_outlined, size: 16),
                      label: const Text('填自己的 AI'),
                    ),
                  if (m.errorCode == 'needs_consent')
                    TextButton.icon(
                      key: ValueKey('assistant-consent-${m.id}'),
                      style: TextButton.styleFrom(foregroundColor: c.dangerInk),
                      onPressed: () async {
                        await ref.read(aiServerProvider).allow();
                        if (mounted) await ref.read(assistantProvider.notifier).retry(m.id);
                      },
                      icon: const Icon(Icons.check_rounded, size: 16),
                      label: const Text('同意并继续'),
                    )
                  else
                  TextButton.icon(
                    key: ValueKey('assistant-retry-${m.id}'),
                    style: TextButton.styleFrom(foregroundColor: c.dangerInk),
                    onPressed: () =>
                        ref.read(assistantProvider.notifier).retry(m.id),
                    icon: const Icon(Icons.refresh_rounded, size: 16),
                    label: const Text('重试'),
                  ),
                ],
              ),
            ],
            for (var i = 0; i < m.cardSetIds.length; i++) _buildSetCard(c, m, i),
            for (final a in m.actions) _buildActionCard(c, m, a),
            for (var i = 0; i < m.drafts.length; i++) _buildDraft(c, m, i),
          ],
        ),
      ),
    );
  }

  Widget _buildSuggestions(AppColors c, AssistantMessage m) => Wrap(
    spacing: 6,
    runSpacing: 6,
    children: [
      for (final text in m.suggestions)
        ActionChip(
          key: ValueKey('assistant-suggest-$text'),
          backgroundColor: c.surface,
          side: BorderSide(color: c.pLine),
          shape: const StadiumBorder(),
          labelStyle: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: c.pInk),
          label: Text(text),
          onPressed: () => _send(text),
        ),
    ],
  );

  Widget _buildActionCard(AppColors c, AssistantMessage m, AssistantAction a) {
    final spec = a.preview;
    if (spec.location.isNotEmpty && a.status == AgentCardStatus.done) {
      return Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          key: ValueKey('assistant-open-${m.id}-${a.action.id}'),
          style: TextButton.styleFrom(foregroundColor: c.pInk, padding: const EdgeInsets.symmetric(horizontal: 4)),
          onPressed: () => _goTo(spec.location),
          icon: const Icon(Icons.open_in_new_rounded, size: 16),
          label: Text(spec.summary),
        ),
      );
    }
    final statusText = switch (a.status) {
      AgentCardStatus.pending => '等待确认',
      AgentCardStatus.executing => '执行中…',
      AgentCardStatus.done => a.resultText.isEmpty ? '已执行' : a.resultText,
      AgentCardStatus.failed => a.error.isEmpty ? '执行失败' : a.error,
      AgentCardStatus.undone => a.resultText.isEmpty ? '已撤销' : a.resultText,
      AgentCardStatus.cancelled => a.resultText.isEmpty ? '已取消' : a.resultText,
    };
    final done = a.status == AgentCardStatus.done;
    final pending = a.status == AgentCardStatus.pending;
    final keyBase = 'assistant-action-${m.id}-${a.action.id}';
    final drawn = a.action.arguments['do'] == assistantIconTask;
    return Container(
      key: ValueKey('$keyBase-card'),
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: c.bg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: a.status == AgentCardStatus.failed
              ? c.dangerInk
              : (done ? c.pLine : c.border),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                done ? Icons.check_circle_outline_rounded : Icons.edit_note_rounded,
                size: 17,
                color: done ? c.pInk : c.text,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  spec.summary.isNotEmpty ? spec.summary : a.action.name,
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.text),
                ),
              ),
            ],
          ),
          if (spec.preview.isNotEmpty) ...[
            const SizedBox(height: 5),
            Text(spec.preview, style: TextStyle(fontSize: 11.5, color: c.text2, height: 1.4)),
          ],
          for (final d in spec.diff) ...[
            const SizedBox(height: 5),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 68,
                  child: Text(d.label, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: c.text2)),
                ),
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      children: [
                        // 没有「原来」的是说明，不是改动，不画箭头。
                        if (d.before.isNotEmpty) ...[
                          TextSpan(text: d.before, style: TextStyle(color: c.text2)),
                          TextSpan(text: '  →  ', style: TextStyle(color: c.text2, fontWeight: FontWeight.w700)),
                        ],
                        TextSpan(text: d.after, style: TextStyle(color: c.text, fontWeight: FontWeight.w700)),
                      ],
                    ),
                    style: const TextStyle(fontSize: 11.5, height: 1.4),
                  ),
                ),
              ],
            ),
          ],
          if (pending && a.action.name == 'import.preview')
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                key: ValueKey('$keyBase-preview'),
                style: TextButton.styleFrom(
                  foregroundColor: c.pInk,
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                ),
                onPressed: () => _previewImport(m, a),
                icon: const Icon(Icons.checklist_rounded, size: 16),
                label: const Text('逐笔看看，勾选或改分类'),
              ),
            ),
          if (pending && a.action.arguments['do'] == 'pending.save')
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                key: ValueKey('$keyBase-review'),
                style: TextButton.styleFrom(
                  foregroundColor: c.pInk,
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                ),
                onPressed: _openPending,
                icon: const Icon(Icons.checklist_rounded, size: 16),
                label: const Text('逐笔看看，自己改'),
              ),
            ),
          if (pending && a.candidates.length > 1)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                key: ValueKey('$keyBase-pick'),
                style: TextButton.styleFrom(
                  foregroundColor: c.pInk,
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                ),
                onPressed: () => _pickBills(m, a),
                icon: const Icon(Icons.checklist_rounded, size: 16),
                label: Text(
                  a.preview.billIds.length == a.candidates.length
                      ? '看看是哪 ${a.candidates.length} 笔，可以去掉几笔'
                      : '已去掉 ${a.candidates.length - a.preview.billIds.length} 笔，再挑一下',
                ),
              ),
            ),
          ..._iconChoices(c, m, a),
          if (spec.warning.isNotEmpty) ...[
            const SizedBox(height: 5),
            Text('⚠ ${spec.warning}', style: TextStyle(fontSize: 11.5, color: c.dangerInk, fontWeight: FontWeight.w600)),
          ],
          if (a.status != AgentCardStatus.pending) ...[
            const SizedBox(height: 7),
            Text(
              statusText,
              key: ValueKey('$keyBase-status'),
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: a.status == AgentCardStatus.failed ? c.dangerInk : c.text,
              ),
            ),
          ],
          // 撤销没成功：还是「已完成」，原因另起一行。
          if (done && a.error.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              a.error,
              key: ValueKey('$keyBase-error'),
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.dangerInk),
            ),
          ],
          if (pending || a.canUndo || a.status == AgentCardStatus.executing) const SizedBox(height: 4),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              if (pending) ...[
                TextButton(
                  key: ValueKey('$keyBase-cancel'),
                  onPressed: () => ref.read(assistantProvider.notifier).cancelAction(m.id, a.action.id),
                  child: Text(drawn ? '都不要' : '取消'),
                ),
                const SizedBox(width: 4),
                FilledButton(
                  key: ValueKey('$keyBase-confirm'),
                  onPressed: () => ref.read(assistantProvider.notifier).confirmAction(m.id, a.action.id),
                  child: Text(
                    drawn
                        ? '换上'
                        : a.action.name == 'import.preview'
                        ? '确认导入'
                        : switch (a.action.arguments['do']) {
                            'pending.save' => '记下',
                            'pending.drop' => '不要了',
                            _ => '确认执行',
                          },
                  ),
                ),
              ],
              if (a.status == AgentCardStatus.executing)
                const Padding(
                  padding: EdgeInsets.only(right: 8),
                  child: SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
                ),
              if (a.canUndo)
                TextButton.icon(
                  key: ValueKey('$keyBase-undo'),
                  onPressed: () => ref.read(assistantProvider.notifier).undoAction(m.id, a.action.id),
                  icon: const Icon(Icons.undo_rounded, size: 16),
                  label: const Text('撤销'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  /// 助手画的图标：每个分类一排，点中的带圈；再点一下就是这个分类不换。
  List<Widget> _iconChoices(AppColors c, AssistantMessage m, AssistantAction a) {
    final List<IconChoice> choices;
    try {
      choices = IconChoice.of(a.action.arguments);
    } on FormatException {
      return const [];
    }
    final pending = a.status == AgentCardStatus.pending;
    void pick(int row, int i) => _ctrl.pickIcons(m.id, a.action.id, [
      for (final (r, choice) in choices.indexed) r != row ? choice.picked : (choice.picked == i ? null : i),
    ]);
    return [
      for (final (row, choice) in choices.indexed) ...[
        const SizedBox(height: 10),
        if (choices.length > 1)
          Text(choice.title, style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: c.text2)),
        const SizedBox(height: 4),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final (i, idea) in choice.ideas.indexed)
              Semantics(
                button: pending,
                selected: choice.picked == i,
                label: idea.name,
                excludeSemantics: true,
                child: InkWell(
                  key: ValueKey('assistant-icon-${a.action.id}-$row-$i'),
                  borderRadius: BorderRadius.circular(14),
                  onTap: pending ? () => pick(row, i) : null,
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 150),
                    opacity: pending || choice.picked == i ? 1 : 0.4,
                    child: Container(
                      width: 78,
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      decoration: BoxDecoration(
                        color: choice.picked == i ? c.pTint : c.surface,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: choice.picked == i ? c.pInk : c.border, width: 1.5),
                      ),
                      child: Column(
                        children: [
                          idea.icon.widget(c, size: 48),
                          const SizedBox(height: 4),
                          Text(
                            idea.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.text),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ],
    ];
  }

  /// 一组账单的卡片：笔数、合计，点开看明细；只有几笔时直接列出来。
  Widget _buildSetCard(AppColors c, AssistantMessage m, int index) {
    final set = m.sets.firstWhere((s) => s.id == m.cardSetIds[index]);
    final amounts = [
      if (set.expenseNet != 0 || set.income == 0)
        formatCents(set.expenseNet, withSymbol: true),
      if (set.income != 0) '收入 ${formatCents(set.income, withSymbol: true)}',
    ].join(' · ');
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Material(
        color: c.surface2,
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey('assistant-query-${m.id}-$index'),
          onTap: () => _openBills(set.query, set.billIds),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(11, 8, 6, 8),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${set.label.isEmpty ? assistantRangeText(set.query.ranges.first) : set.label}'
                        ' · ${set.billIds.length} 笔 · $amounts',
                        style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: c.text),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        set.filtersText,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 10.5, color: c.text2),
                      ),
                    ],
                  ),
                ),
                Icon(Icons.chevron_right_rounded, size: 18, color: c.text2),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _openBills(AssistantQuery query, List<int> billIds) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => AssistantBillSetPage(query: query, billIds: billIds),
      ),
    );
  }

  Future<void> _previewImport(AssistantMessage m, AssistantAction a) async {
    final file = _ctrl.fileById('${a.action.arguments['file']}');
    if (file == null) return;
    final go = await Navigator.of(context).push(
      MaterialPageRoute<bool>(builder: (_) => ImportPreviewPage(file: file)),
    );
    await _ctrl.refreshAction(m.id, a.action.id);
    if (go == true) await _ctrl.confirmAction(m.id, a.action.id);
  }

  Future<void> _pickBills(AssistantMessage m, AssistantAction a) async {
    final keep = await Navigator.of(context).push(
      MaterialPageRoute<Set<int>>(
        builder: (_) => AssistantBillPickPage(
          title: a.action.name == 'bill.delete' ? '要删除的账单' : '要修改的账单',
          billIds: a.candidates,
          selected: a.preview.billIds.toSet(),
        ),
      ),
    );
    if (keep == null || !mounted) return;
    try {
      await _ctrl.pickActionBills(m.id, a.action.id, keep);
    } catch (e) {
      if (mounted) showAppSnack(context, '$e');
    }
  }

  Widget _buildDraft(AppColors c, AssistantMessage m, int i) {
    final item = m.drafts[i];
    final d = item.draft;
    final dup = d.duplicate;
    final saved = item.savedBillId != null;
    final typeText = d.type == 'income' ? '收入' : '支出';
    final time = d.occurredAt;
    final meta = <String>[
      d.categoryPath ?? '未选分类',
      if (d.accountName != null) d.accountName!,
      if (d.memberName != null) d.memberName!,
      time == null
          ? '现在'
          : '${time.month}-${time.day} ${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}',
      for (final t in d.tagNames) tagLabel(t),
      if (d.discountCents > 0) '优惠 ${formatCents(d.discountCents, withSymbol: true)}',
      if (d.refundedCents > 0) '已退 ${formatCents(d.refundedCents, withSymbol: true)}',
      if (item.reimburse == ReimburseStatus.pending) '待报销',
      if (item.reimburse == ReimburseStatus.done) '已报销',
      ?item.recurring?.label,
    ];
    return Opacity(
      opacity: item.discarded ? 0.45 : 1,
      child: Container(
        key: ValueKey('assistant-draft-${m.id}-$i'),
        margin: const EdgeInsets.only(top: 8),
        padding: const EdgeInsets.fromLTRB(10, 9, 10, 8),
        decoration: BoxDecoration(
          color: c.surface2,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: saved ? c.success : c.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            InkWell(
              key: ValueKey('assistant-edit-${m.id}-$i'),
              borderRadius: BorderRadius.circular(8),
              onTap: (saved || item.discarded || item.saving)
                  ? null
                  : () => _editDraft(m, i),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: d.type == 'income'
                            ? c.successTint
                            : c.primarySoft,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        typeText,
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w800,
                          color: d.type == 'income' ? c.successInk : c.pInk,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        d.title.trim().isNotEmpty
                            ? d.title.trim()
                            : (d.categoryPath ?? typeText),
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w800,
                          color: c.text,
                        ),
                      ),
                    ),
                    Text(
                      formatCents(d.amountCents, withSymbol: true),
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w800,
                        color: c.text,
                      ),
                    ),
                    if (!saved && !item.discarded) ...[
                      const SizedBox(width: 4),
                      Icon(Icons.edit_rounded, size: 14, color: c.text2),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 2),
            Text(
              meta.join(' · '),
              style: TextStyle(fontSize: 10.5, color: c.text2),
            ),
            if (d.note.trim().isNotEmpty) ...[
              const SizedBox(height: 3),
              Text(
                d.note.trim(),
                style: TextStyle(fontSize: 11, color: c.text2, height: 1.4),
              ),
            ],
            if (dup != null && !saved && !item.discarded) ...[
              const SizedBox(height: 6),
              DuplicateBills(
                key: ValueKey('assistant-dup-${m.id}-$i'),
                matches: d.duplicates,
                onClosed: () => ref.read(assistantProvider.notifier).draftEdited(m.id, i),
                ),
            ],
            const SizedBox(height: 4),
            if (saved)
              Row(
                children: [
                  Icon(Icons.check_circle_rounded, size: 15, color: c.success),
                  const SizedBox(width: 4),
                  Text(
                    '已保存',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      color: c.successInk,
                    ),
                  ),
                  const Spacer(),
                  TextButton(
                    key: ValueKey('assistant-view-${m.id}-$i'),
                    onPressed: () => context.push(
                      AppRoutes.billDetailPath(item.savedBillId!),
                    ),
                    child: const Text('查看'),
                  ),
                ],
              )
            else if (item.discarded)
              Row(
                children: [
                  Text('已放弃', style: TextStyle(fontSize: 11, color: c.text2)),
                  const Spacer(),
                  TextButton(
                    key: ValueKey('assistant-restore-${m.id}-$i'),
                    onPressed: () => ref
                        .read(assistantProvider.notifier)
                        .restoreDraft(m.id, i),
                    child: const Text('撤销'),
                  ),
                ],
              )
            else
              SizedBox(
                width: double.infinity,
                child: Wrap(
                  alignment: WrapAlignment.end,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 2,
                  runSpacing: 2,
                  children: [
                    TextButton(
                      key: ValueKey('assistant-discard-${m.id}-$i'),
                      onPressed: () => ref
                          .read(assistantProvider.notifier)
                          .discardDraft(m.id, i),
                      child: Text('不要了', style: TextStyle(color: c.text2)),
                    ),
                    TextButton(
                      key: ValueKey('assistant-save-edit-${m.id}-$i'),
                      onPressed: item.saving ? null : () => _openInAddBill(m, i),
                      child: const Text('改一改再存'),
                    ),
                    FilledButton(
                      key: ValueKey('assistant-save-${m.id}-$i'),
                      onPressed: item.saving || ref.watch(ledgerReadOnlyReasonProvider) != null
                          ? null
                          : () => _save(m, i),
                      child: Text(
                        item.saving
                            ? '保存中…'
                            : (dup != null && dup.strong ? '仍要保存' : '保存'),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 保存前直接改金额、标题、备注（AI 听错数字时最常用）；其他项用「改一改再存」。
  Future<void> _editDraft(AssistantMessage m, int i) async {
    final d = m.drafts[i].draft;
    final result =
        await showDialog<({String amount, String title, String note})>(
          context: context,
          builder: (_) => _DraftEditDialog(
            amount: formatCents(d.amountCents),
            title: d.title,
            note: d.note,
          ),
        );
    if (result == null || !mounted) return;
    final cents = parseYuanToCents(result.amount);
    if (cents == null || cents <= 0) {
      showAppSnack(context, '请输入正确的金额');
      return;
    }
    d
      ..amountCents = cents
      ..originalAmountCents = d.discountCents > 0 ? cents + d.discountCents : 0
      ..refundedCents = d.refundedCents > cents ? cents : d.refundedCents
      ..title = result.title.trim()
      ..note = result.note.trim();
    await ref.read(assistantProvider.notifier).draftEdited(m.id, i);
  }

  /// 打开预先填好的「记一笔」页面：在那里改分类、账户、时间、标签、图片等，
  /// 点保存才真正记账；直接返回则什么都不写。
  Future<void> _openInAddBill(AssistantMessage m, int i) async {
    final d = m.drafts[i].draft;
    final ctrl = ref.read(assistantProvider.notifier);
    await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => AddBillPage(
          prefill: BillPrefill(
            isIncome: d.type == 'income',
            amountCents: d.amountCents,
            originalAmountCents: d.originalAmountCents,
            discountAmountCents: d.discountCents,
            refundedCents: d.refundedCents,
            refundedAt: d.refundedAt,
            reimburse: m.drafts[i].reimburse,
            recurring: m.drafts[i].recurring,
            categoryId: d.categoryId,
            accountId: d.accountId,
            accountName: d.accountName ?? '',
            memberId: d.memberId,
            occurredAt: d.occurredAt,
            title: d.title,
            note: d.note,
            merchant: d.merchant,
            tagIds: d.tagIds,
            draftId: d.id,
          ),
          onCreated: (billId) => ctrl.markSaved(m.id, i, billId),
        ),
      ),
    );
  }

  Future<void> _save(AssistantMessage m, int i) async {
    try {
      final id = await ref.read(assistantProvider.notifier).saveDraft(m.id, i);
      if (!mounted || id == null) return;
      final router = GoRouter.of(context);
      showAppSnack(
        context,
        '已记好一笔',
        actionLabel: '查看账单',
        onAction: () => router.push(AppRoutes.billDetailPath(id)),
      );
    } catch (e) {
      if (mounted) showAppSnack(context, '保存失败：$e');
    }
  }

  Widget _buildInput(AppColors c, bool busy) {
    return Container(
      padding: const EdgeInsets.fromLTRB(6, 8, 8, 8),
      decoration: BoxDecoration(
        color: c.surface,
        border: Border(top: BorderSide(color: c.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ValueListenableBuilder<String>(
            valueListenable: _ctrl.importProgress,
            builder: (context, text, _) => text.isEmpty
                ? const SizedBox.shrink()
                : Padding(
                    padding: const EdgeInsets.fromLTRB(10, 0, 0, 8),
                    child: Text(text, style: TextStyle(fontSize: 11.5, color: c.pInk)),
                  ),
          ),
          if (_opening || _file != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 0, 8),
              child: InputChip(
                key: const ValueKey('assistant-file'),
                avatar: Icon(Icons.description_outlined, size: 16, color: c.pInk),
                backgroundColor: c.primarySoft,
                side: BorderSide.none,
                label: Text(
                  _file == null
                      ? '正在打开文件…'
                      : '${_file!.name} · ${_file!.tables.fold(0, (n, t) => n + t.rows.length)} 行'
                            '${_file!.images.isEmpty ? '' : ' · ${_file!.images.length} 张图'}',
                  style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: c.pInk),
                ),
                onDeleted: _file == null
                    ? null
                    : () => setState(() {
                        _file!.close();
                        _file = null;
                      }),
              ),
            ),
          _buildInputRow(c, busy),
        ],
      ),
    );
  }

  Widget _buildInputRow(AppColors c, bool busy) {
    return Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          IconButton(
            key: const ValueKey('assistant-attach'),
            tooltip: '发账单文件',
            onPressed: busy || _opening ? null : _pickFile,
            icon: Icon(Icons.attach_file_rounded, color: c.pInk),
          ),
          Expanded(
            child: TextField(
              key: const ValueKey('assistant-input'),
              controller: _input,
              minLines: 1,
              maxLines: 4,
              textInputAction: TextInputAction.send,
              onSubmitted: (_) => _send(),
              style: TextStyle(fontSize: 13.5, color: c.text),
              decoration: InputDecoration(
                isDense: true,
                hintText: _file == null ? '问问账本，或说一句话记账…' : '可以补充要求，或直接发送',
                hintStyle: TextStyle(fontSize: 12.5, color: c.text2),
                filled: true,
                fillColor: c.surface2,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(18),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: _input,
            builder: (context, value, _) => IconButton.filled(
              key: const ValueKey('assistant-send'),
              tooltip: busy ? '停止' : '发送',
              onPressed: busy
                  ? _ctrl.stop
                  : (value.text.trim().isEmpty && _file == null ? null : _send),
              icon: Icon(busy ? Icons.stop_rounded : Icons.arrow_upward_rounded),
            ),
          ),
        ],
    );
  }
}

/// 助手的回答：带链接的部分可以点，其他文字能长按选中复制。
class _LinkedText extends StatefulWidget {
  const _LinkedText({
    super.key,
    required this.text,
    required this.links,
    required this.style,
    required this.linkColor,
    required this.onTap,
  });

  final String text;
  final List<AssistantLink> links;
  final TextStyle style;
  final Color linkColor;
  final void Function(AssistantLink link) onTap;

  @override
  State<_LinkedText> createState() => _LinkedTextState();
}

class _LinkedTextState extends State<_LinkedText> {
  final List<TapGestureRecognizer> _taps = [];

  void _disposeTaps() {
    for (final t in _taps) {
      t.dispose();
    }
    _taps.clear();
  }

  @override
  void dispose() {
    _disposeTaps();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.links.isEmpty) return SelectableText(widget.text, style: widget.style);
    _disposeTaps();
    final spans = <TextSpan>[];
    var last = 0;
    for (final link in widget.links) {
      if (link.start < last || link.end > widget.text.length) continue;
      final tap = TapGestureRecognizer()..onTap = () => widget.onTap(link);
      _taps.add(tap);
      spans
        ..add(TextSpan(text: widget.text.substring(last, link.start)))
        ..add(
          TextSpan(
            text: widget.text.substring(link.start, link.end),
            recognizer: tap,
            style: TextStyle(
              color: widget.linkColor,
              fontWeight: FontWeight.w800,
              decoration: TextDecoration.underline,
              decorationColor: widget.linkColor.withValues(alpha: 0.4),
            ),
          ),
        );
      last = link.end;
    }
    spans.add(TextSpan(text: widget.text.substring(last)));
    return SelectableText.rich(TextSpan(children: spans), style: widget.style);
  }
}

class _DraftEditDialog extends StatefulWidget {
  const _DraftEditDialog({
    required this.amount,
    required this.title,
    required this.note,
  });

  final String amount;
  final String title;
  final String note;

  @override
  State<_DraftEditDialog> createState() => _DraftEditDialogState();
}

class _DraftEditDialogState extends State<_DraftEditDialog> {
  late final TextEditingController _amount = TextEditingController(
    text: widget.amount,
  );
  late final TextEditingController _title = TextEditingController(
    text: widget.title,
  );
  late final TextEditingController _note = TextEditingController(
    text: widget.note,
  );

  @override
  void dispose() {
    _amount.dispose();
    _title.dispose();
    _note.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return AlertDialog(
      backgroundColor: c.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      title: Text(
        '改一下再保存',
        style: TextStyle(
          fontSize: 15,
          fontWeight: FontWeight.w800,
          color: c.text,
        ),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              key: const ValueKey('assistant-edit-amount'),
              controller: _amount,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w800,
                color: c.text,
              ),
              decoration: const InputDecoration(labelText: '金额（元）'),
            ),
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey('assistant-edit-title'),
              controller: _title,
              maxLength: 20,
              style: TextStyle(fontSize: 13, color: c.text),
              decoration: const InputDecoration(
                labelText: '标题（简短，如：牛肉面）',
                counterText: '',
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey('assistant-edit-note'),
              controller: _note,
              minLines: 2,
              maxLines: 6,
              keyboardType: TextInputType.multiline,
              style: TextStyle(fontSize: 13, color: c.text, height: 1.4),
              decoration: const InputDecoration(labelText: '备注'),
            ),
            const SizedBox(height: 6),
            Text(
              '分类、账户、时间等可以点「改一改再存」',
              style: TextStyle(fontSize: 10.5, color: c.text2),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text('取消', style: TextStyle(color: c.text2)),
        ),
        TextButton(
          key: const ValueKey('assistant-edit-save'),
          onPressed: () => Navigator.of(context).pop((
            amount: _amount.text.trim(),
            title: _title.text,
            note: _note.text,
          )),
          child: Text(
            '确定',
            style: TextStyle(color: c.pInk, fontWeight: FontWeight.w800),
          ),
        ),
      ],
    );
  }
}
