import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../ai/agent_actions.dart';
import '../../ai/ai_preferences.dart';
import '../../ai/ai_private_words.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/theme/theme_controller.dart';
import '../../data/database/app_database.dart';
import '../../data/providers.dart';
import 'ai_advanced_settings_page.dart' show aiSettingsSection;

const _actionLabels = {
  'bill.update': '修改账单',
  'bill.batch_update': '批量修改账单',
  'bill.delete': '删除账单',
  'refund.create': '记退款',
  'refund.update': '修改退款',
  'refund.delete': '删除退款',
  'bill.images': '调整账单图片',
  'reimburse.update': '修改报销',
  'budget.set': '设置预算',
  'settings.update': '修改设置',
  'app.run': '立即执行',
  'settings.default_account': '修改默认账户',
  'memory.add': '记住规则',
  'memory.remove': '忘掉规则',
  'prompt.set': '修改我的要求',
  'config.update': '调整账本配置',
};


/// 遮挡词：存在账本里，全家共用。
class PrivateWordsSection extends ConsumerStatefulWidget {
  const PrivateWordsSection({super.key, required this.ledgerId});

  final int ledgerId;

  @override
  ConsumerState<PrivateWordsSection> createState() => _PrivateWordsSectionState();
}

class _PrivateWordsSectionState extends ConsumerState<PrivateWordsSection> {
  final _word = TextEditingController();
  List<String> _words = const [];

  AiPreferencesRepository get _repo => AiPreferencesRepository(ref.read(appDatabaseProvider));

  @override
  void initState() {
    super.initState();
    _repo.privateWords(widget.ledgerId).then((w) {
      if (mounted) setState(() => _words = w);
    });
  }

  @override
  void dispose() {
    _word.dispose();
    super.dispose();
  }

  Future<void> _addWords() async {
    // 一次可以粘贴好几个。
    final added = [
      for (final w in _word.text.split(RegExp(r'[,，、;；\n]')))
        if (w.trim().isNotEmpty) w.trim(),
    ];
    if (added.isEmpty) return;
    final saved = await _repo.savePrivateWords(widget.ledgerId, [..._words, ...added]);
    if (!mounted) return;
    final rejected = added.where((w) => !saved.contains(w)).toList();
    setState(() {
      _words = saved;
      _word.text = rejected.join('、');
    });
    if (rejected.isNotEmpty) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              saved.length >= AiPrivateWords.maxCount
                  ? '最多 ${AiPrivateWords.maxCount} 个'
                  : '每个词 2～${AiPrivateWords.maxLength} 个字',
            ),
          ),
        );
    }
  }

  Future<void> _removeWord(String word) async {
    final saved = await _repo.savePrivateWords(widget.ledgerId, _words.where((w) => w != word));
    if (mounted) setState(() => _words = saved);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return aiSettingsSection(c, '遮挡词', [
          Text('发给 AI 前换成代号，全家共用。', style: TextStyle(fontSize: 12, color: c.text2)),
          if (_words.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 2,
              children: [
                for (final w in _words)
                  InputChip(
                    key: ValueKey('ai-private-word-$w'),
                    label: Text(w),
                    deleteButtonTooltipMessage: '删除',
                    onDeleted: () => _removeWord(w),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 4),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: TextField(
                  key: const ValueKey('ai-private-word-field'),
                  controller: _word,
                  decoration: const InputDecoration(hintText: '小区名、公司名'),
                  onSubmitted: (_) => _addWords(),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                key: const ValueKey('ai-private-word-add'),
                onPressed: _addWords,
                child: const Text('添加'),
              ),
            ],
          ),
        ]);
  }
}

/// 助手在这本账里最近做过的修改。
class AgentLogsSection extends ConsumerStatefulWidget {
  const AgentLogsSection({super.key});

  @override
  ConsumerState<AgentLogsSection> createState() => _AgentLogsSectionState();
}

class _AgentLogsSectionState extends ConsumerState<AgentLogsSection> {
  List<AiActionLog> _logs = const [];

  @override
  void initState() {
    super.initState();
    AgentActionExecutor(
      ref.read(appDatabaseProvider),
      prefs: ref.read(sharedPreferencesProvider),
    ).recentLogs(limit: 20).then((logs) {
      if (mounted) setState(() => _logs = logs);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return aiSettingsSection(c, '助手最近的修改', [
          if (_logs.isEmpty)
            Text('还没有助手修改记录。助手改单、删除、退款、预算等操作都会记录在这里。',
                style: TextStyle(fontSize: 12, color: c.text2)),
          for (final log in _logs)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    log.status == 'done'
                        ? Icons.check_circle_outline_rounded
                        : (log.status == 'undone'
                            ? Icons.undo_rounded
                            : (log.status == 'failed'
                                ? Icons.error_outline_rounded
                                : Icons.pending_actions_rounded)),
                    size: 16,
                    color: log.status == 'failed' ? c.dangerInk : c.text2,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${_actionLabels[log.name] ?? log.name} · ${switch (log.status) {
                            'done' => '已执行',
                            'undone' => '已撤销',
                            'failed' => '失败',
                            'pending' => '待确认',
                            _ => log.status,
                          }}',
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: c.text),
                        ),
                        Text(
                          '${log.createdAt.toString().split('.').first}${log.error.isEmpty ? '' : ' · ${log.error}'}',
                          style: TextStyle(fontSize: 11, color: log.error.isEmpty ? c.text2 : c.dangerInk),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
        ]);
  }
}
