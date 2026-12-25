import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../ai/agent_actions.dart';
import '../../ai/ai_channel.dart';
import '../../ai/ai_context_builder.dart';
import '../../ai/ai_draft_resolver.dart';
import '../../ai/ai_import_api.dart';
import '../../ai/ai_import_models.dart';
import '../../ai/ai_private_words.dart';
import '../../ai/brain/ai_brain.dart';
import '../../ai/ai_providers.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/theme/theme_controller.dart';
import '../../data/database/app_database.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../data/providers.dart';
import '../../sync/sync_providers.dart';
import 'ai_server_gate.dart';

/// AI 渠道：用服务器的还是自己的，对所有账本生效；另有测试和这本账的助手操作日志。
class AiAdvancedSettingsPage extends ConsumerStatefulWidget {
  const AiAdvancedSettingsPage({super.key});

  @override
  ConsumerState<AiAdvancedSettingsPage> createState() => _AiAdvancedSettingsPageState();
}

const _actionLabels = {
  'bill.update': '修改账单',
  'bill.batch_update': '批量修改账单',
  'bill.delete': '删除账单',
  'refund.create': '记退款',
  'reimburse.update': '修改报销',
  'budget.set': '设置预算',
  'settings.default_account': '修改默认账户',
  'memory.add': '记住规则',
  'memory.remove': '忘掉规则',
  'prompt.set': '修改我的要求',
  'config.update': '调整账本配置',
};

class _AiAdvancedSettingsPageState extends ConsumerState<AiAdvancedSettingsPage> {
  final _baseUrl = TextEditingController();
  final _apiKey = TextEditingController();
  final _model = TextEditingController();
  final _testText = TextEditingController();
  final _word = TextEditingController();
  late List<String> _words = AiPrivateWords.load(ref.read(sharedPreferencesProvider));

  bool _loading = true;
  String _owner = '';
  List<AiActionLog> _logs = const [];
  AiChannelSettings _channel = const AiChannelSettings();
  bool _busy = false;
  bool _testing = false;
  String _testResult = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _baseUrl.dispose();
    _apiKey.dispose();
    _model.dispose();
    _testText.dispose();
    _word.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    await ref.read(syncServiceProvider).init();
    final owner = ref.read(ledgerIdentityProvider).ownerKey;
    final prefs = ref.read(sharedPreferencesProvider);
    final db = ref.read(appDatabaseProvider);
    final channel = AiChannelSettings.load(prefs);
    final logs = await AgentActionExecutor(db, prefs: prefs).recentLogs(limit: 20);
    if (!mounted) return;
    setState(() {
      _owner = owner;
      _logs = logs;
      _channel = channel;
      _baseUrl.text = channel.baseUrl;
      _apiKey.text = channel.apiKey;
      _model.text = channel.model;
      _loading = false;
    });
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _addWords() async {
    // 一次可以粘贴好几个。
    final added = [
      for (final w in _word.text.split(RegExp(r'[,，、;；\n]')))
        if (w.trim().isNotEmpty) w.trim(),
    ];
    if (added.isEmpty) return;
    final saved = await AiPrivateWords.save(ref.read(sharedPreferencesProvider), [
      ..._words,
      ...added,
    ]);
    if (!mounted) return;
    final rejected = added.where((w) => !saved.contains(w)).toList();
    setState(() {
      _words = saved;
      _word.text = rejected.join('、');
    });
    if (rejected.isNotEmpty) {
      _snack(
        saved.length >= AiPrivateWords.maxCount
            ? '最多 ${AiPrivateWords.maxCount} 个'
            : '每个词 2～${AiPrivateWords.maxLength} 个字',
      );
  }
  }

  Future<void> _removeWord(String word) async {
    final saved = await AiPrivateWords.save(
      ref.read(sharedPreferencesProvider),
      _words.where((w) => w != word),
    );
    if (mounted) setState(() => _words = saved);
  }

  AiChannelSettings _channelFromFields() => AiChannelSettings(
        mode: _channel.mode,
        baseUrl: _baseUrl.text,
        apiKey: _apiKey.text,
        model: _model.text,
      ).normalized();

  Future<void> _saveChannel() async {
    final next = _channelFromFields();
    if (next.isCustom && !next.customConfigured) {
      _snack('请填写 Base URL、API Key 和模型名称');
      return;
    }
    setState(() => _busy = true);
    try {
      await next.save(ref.read(sharedPreferencesProvider));
      ref.invalidate(aiChannelSettingsProvider);
      if (!mounted) return;
      setState(() {
        _channel = next;
        _baseUrl.text = next.baseUrl;
        _apiKey.text = next.apiKey;
        _model.text = next.model;
      });
      _snack('AI 渠道已保存');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _testChannel() async {
    final next = _channelFromFields();
    setState(() => _busy = true);
    try {
      if (next.isCustom) {
        if (!next.customConfigured) throw const AiImportException('请先填写自己的渠道信息', code: 'ai_not_configured');
        final client = DirectAiClient(next);
        try {
          await client.complete(
            '你是连接测试助手，只输出 JSON 对象 {"ok":true}。',
            '只回复 {"ok":true}，不要输出其他文字。',
          );
        } finally {
          client.close();
        }
        _snack('自己的 AI 渠道连接成功');
      } else {
        final server = await openAiServer(context, ref);
        if (server != null) _snack('可以用：${server.baseUrl}');
      }
    } on AiImportException catch (e) {
      _snack(e.message);
    } catch (e) {
      _snack('连接失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _testRecognize() async {
    final text = _testText.text.trim();
    if (text.isEmpty) {
      _snack('先输入一段示例文字，例如「瑞幸咖啡 生椰拿铁 实付 9.9」');
      return;
    }
    setState(() {
      _testing = true;
      _testResult = '';
    });
    try {
      final db = ref.read(appDatabaseProvider);
      final myMemberUuid = ref.read(ledgerIdentityProvider).memberUuid;
      final channel = _channelFromFields();
      final server = channel.isCustom ? null : await openAiServer(this.context, ref);
      if (!channel.isCustom && server == null) return;
      final context = await buildAiImportContext(
        db,
              privateWords: AiPrivateWords.load(ref.read(sharedPreferencesProvider)),
        myMemberUuid: myMemberUuid,
        ownerUsername: _owner,
        relevantTo: text,
      )
        ..['mode'] = 'single';
      AiRecognizeResponse resp;
      if (channel.isCustom) {
        final client = DirectAiClient(channel);
        try {
          resp = await recognizeTexts(client, context: context, texts: [text]);
        } finally {
          client.close();
        }
      } else {
        final api = ref
            .read(aiImportApiFactoryProvider)
            .create(baseUrl: server!.baseUrl, token: server.token);
        try {
          if (api is! AiTextRecognitionApi ||
              !(api as AiTextRecognitionApi).supportsTextRecognition) {
            throw const AiImportException('当前环境不支持文字识别测试', code: 'unsupported');
          }
          resp = await (api as AiTextRecognitionApi).recognizeText(context: context, texts: [text]);
        } finally {
          api.close();
        }
      }
      final drafts = await resolveAiDrafts(
        db,
        resp.drafts,
        myMemberUuid: myMemberUuid,
        imageCount: 1,
      );
      if (!mounted) return;
      if (drafts.isEmpty) {
        setState(() => _testResult = '没有识别出账单草稿。');
      } else {
        final lines = <String>[];
        for (final d in drafts.take(3)) {
          lines.add(
            '${d.type == 'income' ? '收入' : '支出'} ${(d.amountCents / 100).toStringAsFixed(2)} 元'
            ' · 分类 ${d.categoryPath ?? '未分类'}'
            ' · 账户 ${d.accountName ?? '未指定'}'
            ' · 标题 ${d.title.isEmpty ? '（空）' : d.title}'
            '${d.tagNames.isEmpty ? '' : ' · 标签 ${d.tagNames.join('、')}'}'
            '\n备注：${d.note.isEmpty ? '（空）' : d.note}',
          );
        }
        setState(() => _testResult = lines.join('\n\n'));
      }
    } on AiImportException catch (e) {
      if (mounted) setState(() => _testResult = '识别失败：${e.message}');
    } catch (e) {
      if (mounted) setState(() => _testResult = '识别失败：$e');
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final custom = _channel.mode == 'custom';
    return Scaffold(
      backgroundColor: c.bg,
      appBar: AppBar(
        backgroundColor: c.bg,
        foregroundColor: c.text,
        title: const Text('AI 渠道', style: TextStyle(fontWeight: FontWeight.w800)),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
              children: [
                aiSettingsSection(c, '用哪个 AI（所有账本都一样）', [
                  SegmentedButton<String>(
                    key: const ValueKey('ai-channel-mode'),
                    segments: const [
                      ButtonSegment(value: 'server', label: Text('服务器的 AI'), icon: Icon(Icons.home_work_outlined)),
                      ButtonSegment(value: 'custom', label: Text('自己的 AI'), icon: Icon(Icons.key_outlined)),
                    ],
                    selected: {_channel.mode},
                    onSelectionChanged: (v) => setState(() => _channel = _channel.copyWith(mode: v.first)),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    custom
                        ? '图片在手机本地 OCR，脱敏后的文字直接发给你自己的 OpenAI 兼容渠道；API Key 只存本机，不同步。'
                        : '登录账号后用服务器上配置的 AI，和账本用哪种同步方式无关。图片在手机本地 OCR，只上传脱敏文字；本地认不出文字时才把图片传到你登录的服务器识别。',
                    style: TextStyle(fontSize: 12, color: c.text2, height: 1.45),
                  ),
                  if (custom) ...[
                    const SizedBox(height: 10),
                    TextField(
                      key: const ValueKey('ai-channel-base-url'),
                      controller: _baseUrl,
                      decoration: const InputDecoration(labelText: 'Base URL', hintText: 'https://api.deepseek.com'),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      key: const ValueKey('ai-channel-api-key'),
                      controller: _apiKey,
                      obscureText: true,
                      decoration: const InputDecoration(labelText: 'API Key', hintText: 'sk-...'),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      key: const ValueKey('ai-channel-model'),
                      controller: _model,
                      decoration: const InputDecoration(labelText: '模型', hintText: 'deepseek-chat'),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    children: [
                      FilledButton(
                        key: const ValueKey('ai-channel-save'),
                        onPressed: _busy ? null : _saveChannel,
                        child: const Text('保存渠道'),
                      ),
                      OutlinedButton(
                        key: const ValueKey('ai-channel-test'),
                        onPressed: _busy ? null : _testChannel,
                        child: const Text('测试连接'),
                      ),
                    ],
                  ),
                ]),
                aiSettingsSection(c, '遮挡词', [
                  Text('发给 AI 前换成代号，只存本机。', style: TextStyle(fontSize: 12, color: c.text2)),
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
                ]),
                aiSettingsSection(c, '测试一下', [
                  TextField(
                    key: const ValueKey('ai-test-text'),
                    controller: _testText,
                    maxLines: 3,
                    decoration: const InputDecoration(
                      labelText: '输入示例文字',
                      hintText: '例如：瑞幸咖啡 生椰拿铁 原价 19.9 实付 9.9',
                    ),
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    key: const ValueKey('ai-test-run'),
                    onPressed: _testing ? null : _testRecognize,
                    icon: _testing
                        ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.science_outlined, size: 18),
                    label: Text(_testing ? '识别中…' : '用当前设置测试'),
                  ),
                  if (_testResult.isNotEmpty)
                    Container(
                      width: double.infinity,
                      margin: const EdgeInsets.only(top: 8),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: c.bg,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: c.border),
                      ),
                      child: SelectableText(
                        _testResult,
                        key: const ValueKey('ai-test-result'),
                        style: TextStyle(fontSize: 12.5, color: c.text, height: 1.5),
                      ),
                    ),
                ]),
                aiSettingsSection(c, '助手在当前账本里最近的修改', [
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
                ]),
              ],
            ),
    );
  }
}

/// AI 设置两个页面共用的分组卡片。
Widget aiSettingsSection(AppColors c, String title, List<Widget> children) => Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 6),
            child: Text(title, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: c.text2)),
          ),
          Material(
            color: c.surface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
              side: BorderSide(color: c.border),
            ),
            clipBehavior: Clip.antiAlias,
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: children),
            ),
          ),
        ],
      ),
    );
