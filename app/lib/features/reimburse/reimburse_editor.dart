import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/utils/format.dart';
import '../../core/utils/money.dart';
import '../../data/database/tables.dart';
import '../../data/recurring/recurring_schedule.dart';

/// 报销设置弹窗的返回结果。
class ReimburseDraft {
  const ReimburseDraft({
    required this.status,
    required this.amountCents,
    required this.reimbursedAt,
    required this.note,
  });

  final ReimburseStatus status;
  final int amountCents;
  final DateTime? reimbursedAt;
  final String note;
}

/// 打开报销设置弹窗：不报销 / 待报销 / 已报销。
/// 选择「已报销」时可填金额（默认等于账单金额，可小于账单金额）、日期和备注。
Future<ReimburseDraft?> showReimburseEditor(
  BuildContext context, {
  required int billAmountCents,
  int refundedCents = 0,
  required ReimburseStatus initialStatus,
  int initialAmountCents = 0,
  DateTime? initialDate,
  String initialNote = '',
}) {
  return showDialog<ReimburseDraft>(
    context: context,
    builder: (_) => _ReimburseDialog(
      billAmountCents: billAmountCents,
      refundedCents: refundedCents,
      initialStatus: initialStatus,
      initialAmountCents: initialAmountCents,
      initialDate: initialDate,
      initialNote: initialNote,
    ),
  );
}

class _ReimburseDialog extends StatefulWidget {
  const _ReimburseDialog({
    required this.billAmountCents,
    required this.refundedCents,
    required this.initialStatus,
    required this.initialAmountCents,
    required this.initialDate,
    required this.initialNote,
  });

  final int billAmountCents;

  /// 已退款金额：报销默认和上限都是「账单金额 − 已退款」。
  final int refundedCents;
  final ReimburseStatus initialStatus;
  final int initialAmountCents;
  final DateTime? initialDate;
  final String initialNote;

  @override
  State<_ReimburseDialog> createState() => _ReimburseDialogState();
}

class _ReimburseDialogState extends State<_ReimburseDialog> {
  late ReimburseStatus _status;
  late DateTime _date;
  late final TextEditingController _amountCtrl;
  late final TextEditingController _noteCtrl;
  String? _error;

  @override
  void initState() {
    super.initState();
    _status = widget.initialStatus;
    _date = widget.initialDate ?? DateTime.now();
    final initialAmount = widget.initialAmountCents > 0
        ? widget.initialAmountCents
        : _maxCents;
    _amountCtrl = TextEditingController(
      text: initialAmount > 0 ? formatCents(initialAmount) : '',
    );
    _noteCtrl = TextEditingController(text: widget.initialNote);
  }

  /// 最多能报销多少：账单金额扣掉已退款（账单金额未知时不限制）。
  int get _maxCents {
    final max = widget.billAmountCents - widget.refundedCents;
    return max < 0 ? 0 : max;
  }

  /// 能填的上限：已经超额的账单，保持原来的报销金额或改低都可以。
  int get _limitCents {
    final kept = widget.initialStatus == ReimburseStatus.done ? widget.initialAmountCents : 0;
    return kept > _maxCents ? kept : _maxCents;
  }

  @override
  void dispose() {
    _amountCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _date,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (picked != null && mounted) {
      setState(() => _date = dateOnly(picked));
    }
  }

  void _onStatus(ReimburseStatus next) {
    setState(() {
      _status = next;
      _error = null;
      if (next == ReimburseStatus.done && _amountCtrl.text.trim().isEmpty) {
        final initial = widget.billAmountCents > 0
            ? _maxCents
            : widget.initialAmountCents;
        if (initial > 0) _amountCtrl.text = formatCents(initial);
      }
    });
  }

  void _save() {
    if (_status == ReimburseStatus.done) {
      final cents = parseYuanToCents(_amountCtrl.text);
      if (cents == null || cents <= 0) {
        setState(() => _error = '请输入正确的报销金额');
        return;
      }
      if (widget.billAmountCents > 0 && cents > _limitCents) {
        setState(
          () => _error = widget.refundedCents > 0
              ? '已退款 ${formatCents(widget.refundedCents, withSymbol: true)}，最多还能报销 ${formatCents(_limitCents, withSymbol: true)}'
              : '报销金额不能超过账单金额',
        );
        return;
      }
      Navigator.of(context).pop(
        ReimburseDraft(
          status: ReimburseStatus.done,
          amountCents: cents,
          reimbursedAt: _date,
          note: _noteCtrl.text.trim(),
        ),
      );
      return;
    }
    Navigator.of(context).pop(
      ReimburseDraft(
        status: _status,
        amountCents: 0,
        reimbursedAt: null,
        note: '',
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return AlertDialog(
      backgroundColor: c.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: BorderSide(color: c.border),
      ),
      title: Row(
        children: [
          Icon(Icons.receipt_long_outlined, color: c.pInk, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '报销设置',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: c.text),
            ),
          ),
        ],
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                _statusChip(c, ReimburseStatus.none, '不报销', const ValueKey('reimburse-status-none')),
                _statusChip(c, ReimburseStatus.pending, '待报销', const ValueKey('reimburse-status-pending')),
                _statusChip(c, ReimburseStatus.done, '已报销', const ValueKey('reimburse-status-done')),
              ],
            ),
            if (_status == ReimburseStatus.done) ...[
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('reimburse-amount-field'),
                controller: _amountCtrl,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                inputFormatters: [
                  FilteringTextInputFormatter.allow(RegExp(r'^\d{0,7}(\.\d{0,2})?')),
                ],
                onChanged: (_) {
                  if (_error != null) setState(() => _error = null);
                },
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: c.text),
                decoration: InputDecoration(
                  labelText: '报销金额（元）',
                  labelStyle: TextStyle(fontSize: 11, color: c.text2),
                  helperText: widget.billAmountCents > 0
                      ? '账单金额 ${formatCents(widget.billAmountCents, withSymbol: true)}，可只报一部分'
                      : null,
                  helperStyle: TextStyle(fontSize: 9.5, color: c.text2),
                  isDense: true,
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
              const SizedBox(height: 10),
              Material(
                color: c.surface2,
                borderRadius: BorderRadius.circular(12),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  key: const ValueKey('reimburse-date-field'),
                  onTap: _pickDate,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
                    child: Row(
                      children: [
                        Icon(Icons.event_available_outlined, size: 16, color: c.text2),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '报销日期：${fullDateLabel(_date)}',
                            style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.text),
                          ),
                        ),
                        Icon(Icons.chevron_right_rounded, size: 16, color: c.text2),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey('reimburse-note-field'),
                controller: _noteCtrl,
                keyboardType: TextInputType.multiline,
                textInputAction: TextInputAction.newline,
                minLines: 1,
                maxLines: 3,
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: c.text),
                decoration: InputDecoration(
                  labelText: '报销备注（可选）',
                  labelStyle: TextStyle(fontSize: 11, color: c.text2),
                  isDense: true,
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
            ] else if (_status == ReimburseStatus.pending) ...[
              const SizedBox(height: 10),
              Text(
                '标记为待报销后，主页可以按「待报销」筛选并看到合计金额。',
                style: TextStyle(fontSize: 11, height: 1.5, fontWeight: FontWeight.w600, color: c.text2),
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                key: const ValueKey('reimburse-error'),
                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: c.dangerInk),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          key: const ValueKey('reimburse-cancel'),
          onPressed: () => Navigator.of(context).pop(),
          child: Text('取消', style: TextStyle(color: c.text2, fontWeight: FontWeight.w700)),
        ),
        FilledButton(
          key: const ValueKey('reimburse-save'),
          style: FilledButton.styleFrom(
            backgroundColor: c.primary,
            foregroundColor: c.onPrimary,
          ),
          onPressed: _save,
          child: const Text('保存', style: TextStyle(fontWeight: FontWeight.w800)),
        ),
      ],
    );
  }

  Widget _statusChip(AppColors c, ReimburseStatus status, String label, Key key) {
    final active = _status == status;
    return Material(
      color: active ? c.primary : c.surface2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(999),
        side: BorderSide(color: active ? c.primary : c.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: key,
        onTap: () => _onStatus(status),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w800,
              color: active ? c.onPrimary : c.text2,
            ),
          ),
        ),
      ),
    );
  }
}
