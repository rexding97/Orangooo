import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../ai/ai_channel.dart';
import '../../ai/ai_context_builder.dart';
import '../../ai/ai_import_models.dart';
import '../../ai/ai_preferences.dart';
import 'ai_ledger_sections.dart';
import '../../ai/ai_reflection.dart';
import '../../ai/ai_rule_service.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/theme/theme_controller.dart';
import '../../data/database/app_database.dart';
import '../../data/database/tables.dart';
import '../../data/ledgers/ledger_providers.dart';
import '../../data/providers.dart';
import '../../sync/sync_providers.dart';
import 'ai_server_gate.dart';
import '../categories/category_grid_picker.dart';
import 'ai_advanced_settings_page.dart';

/// AI 设置：备注写多细、我的要求（自己写的 prompt）、AI 记忆的开关、AI 记住了什么。
/// 渠道、测试、日志在「高级」里。
class AiSettingsPage extends ConsumerStatefulWidget {
  const AiSettingsPage({super.key});

  @override
  ConsumerState<AiSettingsPage> createState() => _AiSettingsPageState();
}

class _AiSettingsPageState extends ConsumerState<AiSettingsPage> {
  static const _collapsedCount = 5;

  final _input = TextEditingController();

  bool _loading = true;
  int _ledgerId = 0;
  String _owner = '';
  AiProfileData _profile = const AiProfileData();
  List<AiRuleData> _rules = const [];
  List<AiMemoryData> _memories = const [];
  bool _teaching = false;
  bool _reflectOn = true;
  String _ledgerName = '';
  AiReflectionStatus? _reflectStatus;
  bool _showAll = false;

  AiPreferencesRepository get _repo =>
      AiPreferencesRepository(ref.read(appDatabaseProvider));

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    await ref.read(syncServiceProvider).init();
    final owner = ref.read(ledgerIdentityProvider).ownerKey;
    final ledger = await ref.read(ledgerRepositoryProvider).getDefaultLedger();
    final profile = await _repo.readProfile(ledgerId: ledger.id, owner: owner);
    final rules = await _repo.listRules(ledgerId: ledger.id, owner: owner, includeDisabled: true);
    final memories = await _repo.listMemories(ledgerId: ledger.id, owner: owner);
    final reflectOn = await ref.read(aiReflectionProvider.notifier).enabled();
    if (!mounted) return;
    _ledgerName = ledger.name;
    setState(() {
      _ledgerId = ledger.id;
      _owner = owner;
      _profile = profile;
      _rules = rules;
      _memories = memories;
      _reflectOn = reflectOn;
      _reflectStatus = AiReflectionStatus.load(ref.read(sharedPreferencesProvider));
      _loading = false;
    });
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _saveProfile(AiProfileData next) async {
    final before = _profile;
    setState(() => _profile = next);
    try {
      await _repo.saveProfile(ledgerId: _ledgerId, owner: _owner, data: next);
    } catch (e) {
      if (mounted) setState(() => _profile = before);
      _snack('保存失败：$e');
    }
  }

  Future<void> _editPrompt() async {
    final text = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => _PromptEditPage(initial: _profile.customPrompt)),
    );
    if (text == null || !mounted || text.trim() == _profile.customPrompt) return;
    await _saveProfile(_profile.copyWith(customPrompt: text.trim()));
    _snack(text.trim().isEmpty ? '已清空' : '已保存，下次识别就会照做');
  }

  Future<void> _reflectNow() async {
    if (!AiChannelSettings.load(ref.read(sharedPreferencesProvider)).isCustom &&
        await openAiServer(context, ref) == null) {
      return;
    }
    try {
      final status = await ref.read(aiReflectionProvider.notifier).runNow();
      if (!mounted) return;
      await _load();
      _snack(
        status == null
            ? '还没有新的修改可以总结'
            : (status.added == 0 ? '看了 ${status.changes} 笔修改，没发现新规律' : '学到了 ${status.added} 条'),
      );
    } on AiImportException catch (e) {
      _snack(e.message);
    } catch (e) {
      _snack('没总结成：$e');
    }
  }

  String get _reflectText {
    final s = _reflectStatus;
    if (s == null) return '你改过的 AI 账单，第二天打开 App 时自动归纳成经验';
    return '上次 ${s.at.month}月${s.at.day}日：看了 ${s.changes} 笔修改，'
        '${s.added == 0 ? '没有新规律' : '学到 ${s.added} 条'}'
        '${s.removed == 0 ? '' : '，忘掉 ${s.removed} 条旧的'}';
  }

  /// 教一句话；[replacing] 不为空时用新说法替换原来那条。返回是否已记住。
  Future<bool> _teach(String text, {AiRuleData? replacing}) async {
    final message = text.trim();
    if (message.isEmpty) {
      _snack('先写一句话，例如「奶茶都归到餐饮/奶茶」');
      return false;
    }
    setState(() => _teaching = true);
    try {
      final channel = AiChannelSettings.load(ref.read(sharedPreferencesProvider));
      final server = channel.isCustom ? null : await openAiServer(context, ref);
      if (!channel.isCustom && server == null) return false;
      final proposal = await const AiRuleProposeService().propose(
        context: await buildAiImportContext(
          ref.read(appDatabaseProvider),
          myMemberUuid: ref.read(ledgerIdentityProvider).memberUuid,
          ownerUsername: _owner,
        ),
        message: message,
        channel: channel,
        baseUrl: server?.baseUrl ?? '',
        token: server?.token ?? '',
      );
      if (!mounted || !await _confirm(proposal)) return false;
      for (var i = 0; i < proposal.rules.length; i++) {
        final rule = proposal.rules[i];
        await _repo.saveRule(
          ledgerId: _ledgerId,
          owner: _owner,
          data: i == 0 && replacing != null ? rule.copyWith(uuid: replacing.uuid) : rule,
        );
      }
      await _load();
      _snack('记住了');
      return true;
    } on AiImportException catch (e) {
      _snack(e.message);
    } catch (e) {
      _snack('没记住：$e');
    } finally {
      if (mounted) setState(() => _teaching = false);
    }
    return false;
  }

  Future<bool> _confirm(AiRuleProposal proposal) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final c = ctx.colors;
        return AlertDialog(
          backgroundColor: c.surface,
          title: const Text('这样记，对吗？'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final r in proposal.rules)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(r.text, style: TextStyle(fontWeight: FontWeight.w700, color: c.text)),
                        if (r.effect.isNotEmpty)
                          Text(r.effect, style: TextStyle(fontSize: 12.5, color: c.text2, height: 1.45)),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('不对，再改改')),
            FilledButton(
              key: const ValueKey('ai-teach-confirm'),
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('记住'),
            ),
          ],
        );
      },
    );
    return ok == true;
  }

  Future<void> _editRule(AiRuleData rule) async {
    final ctrl = TextEditingController(text: rule.text);
    final text = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: ctx.colors.surface,
        title: const Text('改成怎么说？'),
        content: TextField(
          key: const ValueKey('ai-edit-rule-field'),
          controller: ctrl,
          autofocus: true,
          minLines: 1,
          maxLines: 4,
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.of(ctx).pop(ctrl.text), child: const Text('好了')),
        ],
      ),
    );
    if (text == null || text.trim() == rule.text || !mounted) return;
    await _teach(text, replacing: rule);
  }

  /// 改一家店的归类。
  Future<void> _editMemory(AiMemoryData memory) async {
    final all = await ref.read(categoryRepositoryProvider).getCategories();
    if (!mounted) return;
    final byId = {for (final x in all) x.id: x};
    String path(Category x) {
      final parent = x.parentId == null ? null : byId[x.parentId];
      return parent == null ? x.name : '${parent.name}/${x.name}';
    }

    final current = all.where((x) => path(x) == memory.category).firstOrNull;
    final kind = current?.kind ?? CategoryKind.expense;
    final options = [for (final x in all) if (x.kind == kind && !x.hidden) x];
    var selected = current;
    final picked = await showModalBottomSheet<Category>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: context.colors.surface,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) => ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 10, 6),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '「${memory.merchantKey}」归到哪类？',
                        style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: ctx.colors.text),
                      ),
                    ),
                    TextButton(
                      key: const ValueKey('ai-memory-category-done'),
                      onPressed: selected == null ? null : () => Navigator.of(ctx).pop(selected),
                      child: const Text('完成'),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                  child: CategoryGridPicker(
                    keyPrefix: 'ai-memory-cat',
                    categories: orderCategoriesForGrid(options, kind),
                    selectedId: selected?.id,
                    onSelected: (x) => setSheet(() => selected = x),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (picked == null || path(picked) == memory.category) return;
    await _repo.setMemoryCategory(memory, path(picked));
    await _load();
    _snack('以后「${memory.merchantKey}」归到 ${path(picked)}');
  }

  Future<void> _forgetRule(AiRuleData rule) async {
    await _repo.deleteRule(rule);
    await _load();
    _snack('已忘掉这条');
  }

  Future<void> _forgetMemory(AiMemoryData memory) async {
    await _repo.deleteMemory(memory);
    await _load();
    _snack('已忘掉「${memory.merchantKey}」');
  }

  Widget _item(
    AppColors c, {
    required Key key,
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    required VoidCallback onForget,
  }) =>
      InkWell(
        key: key,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 7),
          child: Row(
            children: [
              Icon(icon, size: 17, color: c.pInk),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: c.text),
                    ),
                    if (subtitle.isNotEmpty)
                      Text(
                        subtitle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: c.text2, height: 1.4),
                      ),
                  ],
                ),
              ),
              IconButton(
                tooltip: '忘掉',
                visualDensity: VisualDensity.compact,
                icon: Icon(Icons.close_rounded, size: 17, color: c.text2),
                onPressed: onForget,
              ),
            ],
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final items = <Widget>[
      for (final r in _rules.where((r) => _profile.memoryOn || !r.learned))
        _item(
          c,
          key: ValueKey('ai-rule-${r.uuid}'),
          icon: r.learned ? Icons.auto_awesome_rounded : Icons.chat_bubble_outline_rounded,
          title: r.text,
          subtitle: [if (r.learned) '自动学到', if (r.effect.isNotEmpty) r.effect].join(' · '),
          onTap: () => _editRule(r),
          onForget: () => _forgetRule(r),
        ),
      for (final m in _profile.memoryOn ? _memories : const <AiMemoryData>[])
        _item(
          c,
          key: ValueKey('ai-memory-${m.uuid}'),
          icon: Icons.storefront_outlined,
          title: m.merchantKey,
          subtitle: [
            if (m.category.isNotEmpty) m.category,
            if (m.tags.isNotEmpty) m.tags.join('、'),
            if (m.account.isNotEmpty) m.account,
          ].join(' · '),
          onTap: () => _editMemory(m),
          onForget: () => _forgetMemory(m),
        ),
    ];
    final paused = _profile.memoryOn
        ? 0
        : _memories.length + _rules.where((r) => r.learned).length;
    final reflecting = ref.watch(aiReflectionProvider);
    final shown = _showAll ? items : items.take(_collapsedCount).toList();
    return Scaffold(
      backgroundColor: c.bg,
      appBar: AppBar(
        backgroundColor: c.bg,
        foregroundColor: c.text,
        title: const Text('AI 记账习惯', style: TextStyle(fontWeight: FontWeight.w800)),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
              children: [
                Padding(
                  padding: const EdgeInsets.only(left: 4, top: 4),
                  child: Text(
                    '这些都存在「$_ledgerName」这本账里。',
                    key: const ValueKey('ai-habit-scope'),
                    style: TextStyle(fontSize: 12, color: c.text2),
                  ),
                ),
                aiSettingsSection(c, '备注写多细', [
                  SizedBox(
                    width: double.infinity,
                    child: SegmentedButton<String>(
                      key: const ValueKey('ai-level'),
                      showSelectedIcon: false,
                      segments: [
                        for (final level in aiLevels)
                          ButtonSegment(value: level, label: Text(aiLevelLabel(level))),
                      ],
                      selected: {_profile.level},
                      onSelectionChanged: (v) =>
                          _saveProfile(_profile.copyWith(level: v.first)),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(aiLevelHint(_profile.level), style: TextStyle(fontSize: 12.5, color: c.text2)),
                ]),
                aiSettingsSection(c, '我的要求', [
                  InkWell(
                    key: const ValueKey('ai-prompt-edit'),
                    onTap: _editPrompt,
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            _profile.customPrompt.isEmpty
                                ? '写几句你的偏好，每次识别都会照做'
                                : _profile.customPrompt,
                            maxLines: 6,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.5,
                              height: 1.5,
                              color: _profile.customPrompt.isEmpty ? c.text2 : c.text,
                            ),
                          ),
                        ),
                        Icon(Icons.chevron_right_rounded, color: c.text2),
                      ],
                    ),
                  ),
                ]),
                aiSettingsSection(c, 'AI 记忆', [
                  SwitchListTile(
                    key: const ValueKey('ai-memory-switch'),
                    contentPadding: EdgeInsets.zero,
                    title: const Text('参考以前的账'),
                    subtitle: const Text('识别时带上记住的店和几笔相似的旧账；关掉就完全不带'),
                    value: _profile.memoryOn,
                    onChanged: (v) => _saveProfile(_profile.copyWith(memoryOn: v)),
                  ),
                  if (_profile.memoryOn) ...[
                    SwitchListTile(
                      key: const ValueKey('ai-reflect-switch'),
                      contentPadding: EdgeInsets.zero,
                      title: const Text('每天总结我的修改'),
                      subtitle: Text(_reflectText),
                      value: _reflectOn,
                      onChanged: (v) async {
                        setState(() => _reflectOn = v);
                        await ref.read(aiReflectionProvider.notifier).setEnabled(v);
                      },
                    ),
                    if (_reflectOn)
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton(
                          key: const ValueKey('ai-reflect-now'),
                          onPressed: reflecting ? null : _reflectNow,
                          child: Text(reflecting ? '正在总结…' : '现在总结一次'),
                        ),
                      ),
                  ],
                ]),
                aiSettingsSection(c, 'AI 记住的事', [
                  TextField(
                    key: const ValueKey('ai-teach-input'),
                    controller: _input,
                    minLines: 1,
                    maxLines: 3,
                    decoration: InputDecoration(
                      hintText: '教它一句，如：打车都归到交通',
                      hintStyle: TextStyle(fontSize: 14, color: c.text2),
                      suffixIcon: _teaching
                          ? const Padding(
                              padding: EdgeInsets.all(13),
                              child: SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              ),
                            )
                          : IconButton(
                              key: const ValueKey('ai-teach-send'),
                              tooltip: '教给 AI',
                              icon: Icon(Icons.arrow_upward_rounded, color: c.pInk),
                              onPressed: () async {
                                if (await _teach(_input.text)) _input.clear();
                              },
                            ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  if (items.isEmpty)
                    Text(
                      paused > 0
                          ? '还没有教过它。'
                          : '还没有。记账时勾上「记住」、在这里教它，或者直接跟 AI 助手说「记住…」。',
                      style: TextStyle(fontSize: 12.5, color: c.text2, height: 1.45),
                    ),
                  ...shown,
                  if (paused > 0)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        '另有 $paused 条记住的店和自动经验已暂停，打开「参考以前的账」后恢复。',
                        style: TextStyle(fontSize: 12, color: c.text2, height: 1.45),
                      ),
                    ),
                  if (items.length > _collapsedCount)
                    Center(
                      child: TextButton(
                        key: const ValueKey('ai-memory-show-all'),
                        onPressed: () => setState(() => _showAll = !_showAll),
                        child: Text(_showAll ? '收起' : '查看全部 ${items.length} 条'),
                      ),
                    ),
                ]),
                PrivateWordsSection(ledgerId: _ledgerId),
                const AgentLogsSection(),
                const SizedBox(height: 12),
                Text(
                  '发给 AI 的文字会先遮住手机号、卡号、单号和门牌号。只有手机认不出文字时，图片才会传到你登录的服务器识别，不会发给模型服务商。',
                  style: TextStyle(fontSize: 11.5, color: c.text2, height: 1.5),
                ),
              ],
            ),
    );
  }
}

/// 「我的要求」编辑页：就是一段每次都带给 AI 的话。
class _PromptEditPage extends StatefulWidget {
  const _PromptEditPage({required this.initial});

  final String initial;

  @override
  State<_PromptEditPage> createState() => _PromptEditPageState();
}

class _PromptEditPageState extends State<_PromptEditPage> {
  late final _ctrl = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _leave() async {
    if (_ctrl.text.trim() != widget.initial) {
      final discard = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: ctx.colors.surface,
          title: const Text('放弃修改？'),
          actions: [
            TextButton(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('继续编辑')),
            TextButton(onPressed: () => Navigator.of(ctx).pop(true), child: const Text('放弃')),
          ],
        ),
      );
      if (discard != true) return;
    }
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return PopScope<Object?>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _leave();
      },
      child: Scaffold(
        backgroundColor: c.bg,
        appBar: AppBar(
          backgroundColor: c.bg,
          foregroundColor: c.text,
          title: const Text('我的要求', style: TextStyle(fontWeight: FontWeight.w800)),
          actions: [
            TextButton(
              key: const ValueKey('ai-prompt-save'),
              onPressed: () => Navigator.of(context).pop(_ctrl.text),
              child: const Text('保存'),
            ),
          ],
        ),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
          children: [
            TextField(
              key: const ValueKey('ai-prompt-field'),
              controller: _ctrl,
              autofocus: true,
              minLines: 8,
              maxLines: 16,
              maxLength: AiProfileData.maxPromptLength,
              decoration: const InputDecoration(
                hintText: '一行写一条，例如：\n标题里带上口味\n备注不要写店名\n外卖的配送费单独写一行',
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '每次识别都会带上这段话。也可以直接跟 AI 助手说「以后标题带上口味」，它会帮你改这里，改之前先给你看。\n'
              '只对某家店生效的，用「教它一句」更准，例如「楼下便利店都是支付宝付的」。',
              style: TextStyle(fontSize: 12.5, color: c.text2, height: 1.6),
            ),
          ],
        ),
      ),
    );
  }
}
