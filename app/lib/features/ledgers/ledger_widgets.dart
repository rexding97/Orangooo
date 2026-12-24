import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/router/app_router.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/format.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/backup/backup_time.dart';
import '../../data/database/ledger_lock.dart';
import '../../data/ledgers/ledger_contracts.dart';
import '../../p2p/p2p_contracts.dart';
import '../../sync/convert/convert_contracts.dart';
import '../../sync/sync_backend.dart';
import '../../sync/sync_models.dart';

// 「我的账本」「同步方式」和设备直连各页共用的样式与文案。

String ledgerModeLabel(LedgerMode mode) => switch (mode) {
  LedgerMode.local => '仅本机',
  LedgerMode.server => '服务器同步',
  LedgerMode.p2p => '设备直连',
};

String ledgerModeDescription(LedgerMode mode) => switch (mode) {
  LedgerMode.local => '账单和图片只在这台手机上，不同步。',
  LedgerMode.server => '通过服务器同步，换手机登录账号就能找回。',
  LedgerMode.p2p => '不用账号和服务器，账单和图片只在配对过的手机之间直接传。',
};

IconData ledgerModeIcon(LedgerMode mode) => switch (mode) {
  LedgerMode.local => Icons.phone_android_rounded,
  LedgerMode.server => Icons.dns_outlined,
  LedgerMode.p2p => Icons.devices_rounded,
};

/// 正常可用时不用特别说明，返回 null。
String? ledgerStateLabel(LedgerState state) => switch (state) {
  LedgerState.ready => null,
  LedgerState.joining => '正在加入',
  LedgerState.converting => '转化没有完成',
  LedgerState.archived => '只能查看',
};

String syncPhaseLabel(SyncPhase phase) => switch (phase) {
  SyncPhase.off => '没有同步',
  SyncPhase.idle => '已同步',
  SyncPhase.syncing => '同步中…',
  SyncPhase.waitingPeer => '等待对方上线',
  SyncPhase.directUnavailable => '无法直连',
  SyncPhase.offline => '离线',
  SyncPhase.unauthorized => '需要登录账号',
  SyncPhase.error => '同步出错',
};

Color syncPhaseColor(AppColors c, SyncPhase phase) => switch (phase) {
  SyncPhase.off => c.text2.withValues(alpha: 0.35),
  SyncPhase.idle => c.success,
  SyncPhase.syncing => c.primary,
  SyncPhase.waitingPeer || SyncPhase.offline => c.text2,
  SyncPhase.directUnavailable => c.warning,
  SyncPhase.unauthorized || SyncPhase.error => c.danger,
};

/// 只有这几种异常的内容是写给用户看的；其他一律换成 [fallback]，不把原始异常露出来。
String friendlyError(Object error, String fallback) => switch (error) {
  ConvertException(:final message) => message,
  P2pException(:final code, :final message) => message ?? code.text,
  LedgerReadOnlyException(:final message) => message,
  SyncException(:final message) => message,
  _ => fallback,
};

String deviceName(String name) => name.trim().isEmpty ? '未命名设备' : name.trim();

class LedgerPageShell extends StatelessWidget {
  const LedgerPageShell({
    super.key,
    required this.title,
    required this.children,
    this.onBack,
    this.action,
  });

  final String title;
  final List<Widget> children;

  /// 不传就是返回上一页。
  final VoidCallback? onBack;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Scaffold(
      backgroundColor: c.bg,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 46),
                child: Row(
                  children: [
                    CandyIconButton(
                      icon: Icons.chevron_left_rounded,
                      tooltip: '返回',
                      onTap: onBack ?? () => leavePage(context),
                    ),
                    Expanded(
                      child: Text(
                        title,
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.text),
                      ),
                    ),
                    action ?? const SizedBox(width: 36),
                  ],
                ),
              ),
            ),
            Expanded(
              child: ListView(
                padding: EdgeInsets.fromLTRB(16, 6, 16, 24 + MediaQuery.paddingOf(context).bottom),
                children: children,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

void leavePage(BuildContext context) {
  if (context.canPop()) {
    context.pop();
  } else {
    context.go(AppRoutes.settings);
  }
}

class LedgerCard extends StatelessWidget {
  const LedgerCard({super.key, required this.child, this.highlight = false});

  final Widget child;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: highlight ? c.primary : c.border, width: highlight ? 1.5 : 1),
        boxShadow: c.shadow1,
      ),
      child: child,
    );
  }
}

class CardTitle extends StatelessWidget {
  const CardTitle(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Text(
    text,
    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: context.colors.text),
  );
}

class BodyText extends StatelessWidget {
  const BodyText(this.text, {super.key, this.strong = false});

  final String text;
  final bool strong;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Text(
      text,
      style: TextStyle(
        fontSize: 11.5,
        height: 1.55,
        fontWeight: strong ? FontWeight.w800 : FontWeight.w600,
        color: strong ? c.text : c.text2,
      ),
    );
  }
}

enum NoticeTone { info, warning, danger, success }

class NoticeBox extends StatelessWidget {
  const NoticeBox(this.text, {super.key, this.tone = NoticeTone.info});

  final String text;
  final NoticeTone tone;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final (bg, fg, icon) = switch (tone) {
      NoticeTone.info => (c.pTint, c.pInk, Icons.info_outline_rounded),
      NoticeTone.warning => (c.warningTint, c.warningInk, Icons.warning_amber_rounded),
      NoticeTone.danger => (c.dangerTint, c.dangerInk, Icons.error_outline_rounded),
      NoticeTone.success => (c.successTint, c.successInk, Icons.check_circle_outline_rounded),
    };
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(12)),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 16, color: fg),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              text,
              style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: fg, height: 1.45),
            ),
          ),
        ],
      ),
    );
  }
}

/// 整行按钮；字号放大时会变高，不会截断文字。
class PageButton extends StatelessWidget {
  const PageButton({
    super.key,
    required this.label,
    required this.onTap,
    this.icon,
    this.primary = false,
    this.danger = false,
  });

  final String label;
  final VoidCallback? onTap;
  final IconData? icon;
  final bool primary;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final fg = primary ? c.onPrimary : (danger ? c.dangerInk : c.text);
    // 单独一个节点：放在卡片里时，读屏也能选中这个按钮。
    return Semantics(
      container: true,
      button: true,
      enabled: onTap != null,
      child: Opacity(
        opacity: onTap == null ? 0.55 : 1,
        child: Material(
          color: primary ? c.primary : c.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: primary ? BorderSide.none : BorderSide(color: c.border, width: 1.5),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 46),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    if (icon != null) ...[Icon(icon, size: 17, color: fg), const SizedBox(width: 6)],
                    Flexible(
                      child: Text(
                        label,
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: fg),
                      ),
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
}

/// 图标 + 标题 + 说明，用于空状态、成功、失败。
class StatusBlock extends StatelessWidget {
  const StatusBlock({
    super.key,
    required this.icon,
    required this.title,
    this.text,
    this.color,
    this.children = const [],
  });

  final IconData icon;
  final String title;
  final String? text;
  final Color? color;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return LedgerCard(
      child: Column(
        children: [
          const SizedBox(height: 8),
          Icon(icon, size: 40, color: color ?? c.pInk),
          const SizedBox(height: 10),
          Text(
            title,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
          ),
          if (text != null) ...[
            const SizedBox(height: 6),
            Text(
              text!,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 11.5, height: 1.55, fontWeight: FontWeight.w600, color: c.text2),
            ),
          ],
          for (final child in children) ...[const SizedBox(height: 10), child],
        ],
      ),
    );
  }
}

/// 正在进行的操作；没有总数时进度条只表示「还在做」。
class ProgressBlock extends StatelessWidget {
  const ProgressBlock({super.key, required this.title, this.text, this.done = 0, this.total = 0});

  final String title;
  final String? text;
  final int done;
  final int total;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return LedgerCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          CardTitle(title),
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(99),
            child: LinearProgressIndicator(
              minHeight: 6,
              value: total > 0 ? (done / total).clamp(0.0, 1.0) : null,
              color: c.primary,
              backgroundColor: c.surface2,
            ),
          ),
          if (total > 0) ...[const SizedBox(height: 6), BodyText('$done / $total')],
          if (text != null) ...[const SizedBox(height: 6), BodyText(text!)],
        ],
      ),
    );
  }
}

class ModeTag extends StatelessWidget {
  const ModeTag(this.mode, {super.key});

  final LedgerMode mode;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return CandyTag(
      ledgerModeLabel(mode),
      background: switch (mode) {
        LedgerMode.local => c.surface2,
        LedgerMode.server => c.c3Tint,
        LedgerMode.p2p => c.c2Tint,
      },
    );
  }
}

class LabeledField extends StatefulWidget {
  const LabeledField({
    super.key,
    required this.controller,
    required this.label,
    this.hint = '',
    this.obscure = false,
    this.maxLength,
    this.keyboardType,
    this.onChanged,
    this.enabled = true,
    this.autofillHints,
  });

  final TextEditingController controller;
  final String label;
  final String hint;
  final bool obscure;
  final int? maxLength;
  final TextInputType? keyboardType;
  final ValueChanged<String>? onChanged;
  final bool enabled;
  final Iterable<String>? autofillHints;

  @override
  State<LabeledField> createState() => _LabeledFieldState();
}

class _LabeledFieldState extends State<LabeledField> {
  bool _reveal = false;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: TextField(
        controller: widget.controller,
        enabled: widget.enabled,
        obscureText: widget.obscure && !_reveal,
        autocorrect: false,
        enableSuggestions: !widget.obscure,
        autofillHints: widget.autofillHints,
        maxLength: widget.maxLength,
        keyboardType: widget.keyboardType,
        onChanged: widget.onChanged,
        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: c.text),
        decoration: InputDecoration(
          labelText: widget.label,
          labelStyle: TextStyle(fontSize: 13, color: c.text2),
          hintText: widget.hint,
          hintStyle: TextStyle(fontSize: 11.5, color: c.text2),
          counterText: '',
          suffixIcon: widget.obscure
              ? IconButton(
                  tooltip: _reveal ? '隐藏' : '显示',
                  onPressed: () => setState(() => _reveal = !_reveal),
                  icon: Icon(
                    _reveal ? Icons.visibility_off_outlined : Icons.visibility_outlined,
                    size: 18,
                    color: c.text2,
                  ),
                )
              : null,
          isDense: true,
          filled: true,
          fillColor: c.surface2,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(color: c.border),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(color: c.border),
          ),
        ),
      ),
    );
  }
}

/// 删除、移除、转化、停用之前的确认；[message] 要写清后果。
Future<bool> confirmAction(
  BuildContext context, {
  required String title,
  required String message,
  required String confirmLabel,
  bool danger = true,
}) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) {
      final c = ctx.colors;
      return AlertDialog(
        backgroundColor: c.surface,
        scrollable: true,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Text(
          title,
          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
        ),
        content: Text(message, style: TextStyle(fontSize: 12.5, color: c.text2, height: 1.55)),
        actions: [
          TextButton(
            key: const ValueKey('confirm-cancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('取消', style: TextStyle(color: c.text2)),
          ),
          TextButton(
            key: const ValueKey('confirm-ok'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(
              confirmLabel,
              style: TextStyle(color: danger ? c.dangerInk : c.pInk, fontWeight: FontWeight.w800),
            ),
          ),
        ],
      );
    },
  );
  return ok == true;
}

/// 输入一个名字；取消或留空返回 null。
Future<String?> askName(
  BuildContext context, {
  required String title,
  required String confirmLabel,
  String initial = '',
  String hint = '',
  String? message,
}) async {
  final name = await showDialog<String>(
    context: context,
    builder: (_) => _NameDialog(
      title: title,
      confirmLabel: confirmLabel,
      initial: initial,
      hint: hint,
      message: message,
    ),
  );
  return name == null || name.trim().isEmpty ? null : name.trim();
}

/// 服务器同步账本的邀请码；取消返回 null。
Future<String?> askInviteCode(BuildContext context) async => (await askName(
  context,
  title: '输入邀请码加入',
  confirmLabel: '加入',
  hint: '8 位邀请码',
  message: '会下载这本账并切换过去，现有账本都不受影响。对方在「我的 › 同步与更多」里点「邀请家人」就能看到邀请码。',
))?.toUpperCase();

class _NameDialog extends StatefulWidget {
  const _NameDialog({
    required this.title,
    required this.confirmLabel,
    required this.initial,
    required this.hint,
    this.message,
  });

  final String title;
  final String confirmLabel;
  final String initial;
  final String hint;
  final String? message;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final _ctrl = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    if (_ctrl.text.trim().isNotEmpty) Navigator.of(context).pop(_ctrl.text);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return AlertDialog(
      backgroundColor: c.surface,
      scrollable: true,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      title: Text(
        widget.title,
        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: c.text),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.message != null) ...[BodyText(widget.message!), const SizedBox(height: 10)],
          TextField(
            key: const ValueKey('name-field'),
            controller: _ctrl,
            autofocus: true,
            maxLength: 30,
            decoration: InputDecoration(hintText: widget.hint, counterText: ''),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _submit(),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text('取消', style: TextStyle(color: c.text2)),
        ),
        TextButton(
          key: const ValueKey('name-ok'),
          onPressed: _ctrl.text.trim().isEmpty ? null : _submit,
          child: Text(widget.confirmLabel, style: const TextStyle(fontWeight: FontWeight.w800)),
        ),
      ],
    );
  }
}

/// 当前账本不是设备直连时，设备相关页面显示这一块。
class NotP2pBlock extends StatelessWidget {
  const NotP2pBlock({super.key});

  @override
  Widget build(BuildContext context) => StatusBlock(
    icon: Icons.devices_rounded,
    title: '这本账没有用设备直连',
    text: '在这本账的「同步方式」里转成设备直连后，才能添加设备。',
    children: [
      PageButton(
        key: const ValueKey('go-sync-mode'),
        label: '去看同步方式',
        onTap: () => context.push(AppRoutes.ledgerSyncMode),
      ),
    ],
  );
}

/// 直连账本没有云端副本，固定提醒备份。
class BackupReminder extends ConsumerWidget {
  const BackupReminder({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final last = ref.watch(lastFullBackupProvider);
    return LedgerCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const NoticeBox('这本账只存在已配对的手机上，请定期备份。', tone: NoticeTone.warning),
          const SizedBox(height: 8),
          BodyText(
            last.when(
              data: (at) => at == null ? '还没有做过完整备份' : '上次完整备份：${fullDateLabel(at)} ${timeLabel(at)}',
              loading: () => '正在读取上次备份时间…',
              error: (_, _) => '读不到上次备份时间',
            ),
          ),
          const SizedBox(height: 10),
          PageButton(
            key: const ValueKey('go-backup'),
            label: '去备份',
            icon: Icons.backup_outlined,
            onTap: () => context.push(AppRoutes.settingsBackup),
          ),
        ],
      ),
    );
  }
}
