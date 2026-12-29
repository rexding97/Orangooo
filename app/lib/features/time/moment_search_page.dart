import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/theme/home_layout.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../core/widgets/load_failure.dart';
import '../../data/database/app_database.dart';
import '../../data/providers.dart';
import '../../data/repositories/moment_repository.dart';
import '../ledgers/ledger_writable.dart';
import 'journal_widgets.dart';
import 'moment_editor.dart';
import 'moment_entry.dart';

final _foundMomentsProvider = StreamProvider.autoDispose.family<List<MomentWithImages>, String>(
  (ref, keyword) => ref.watch(momentRepositoryProvider).watchFound(keyword),
);

/// 在时光里按标题和正文找。只找时光记录，账单在账单页自己的搜索里。
class MomentSearchPage extends ConsumerStatefulWidget {
  const MomentSearchPage({super.key});

  @override
  ConsumerState<MomentSearchPage> createState() => _MomentSearchPageState();
}

class _MomentSearchPageState extends ConsumerState<MomentSearchPage> {
  final _input = TextEditingController();
  String _keyword = '';

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final found = ref.watch(_foundMomentsProvider(_keyword));
    final writable = ref.watch(ledgerReadOnlyReasonProvider) == null;
    final images = ref.watch(homeLayoutProvider.select((layout) => layout.images));
    final members = {
      for (final m in ref.watch(membersProvider).value ?? const <Member>[]) m.id: m,
    };

    Widget note(IconData icon, String title, String text) => Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(36),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 40, color: c.pLine),
            const SizedBox(height: 12),
            Text(title, textAlign: TextAlign.center, style: TextStyle(
              fontSize: 16, fontWeight: FontWeight.w800, color: c.text,
            )),
            const SizedBox(height: 6),
            Text(text, textAlign: TextAlign.center, style: TextStyle(color: c.text2, height: 1.5)),
          ],
        ),
      ),
    );

    return Scaffold(
      backgroundColor: c.bg,
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 6, 16, 8),
              child: Row(
                children: [
                  CandyIconButton(
                    icon: Icons.chevron_left_rounded,
                    tooltip: '返回',
                    onTap: () => Navigator.of(context).pop(),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: TextField(
                      key: const ValueKey('time-search-field'),
                      controller: _input,
                      autofocus: true,
                      textInputAction: TextInputAction.search,
                      onChanged: (text) => setState(() => _keyword = text.trim()),
                      style: TextStyle(color: c.text),
                      decoration: InputDecoration(
                        hintText: '搜标题和正文',
                        isDense: true,
                        filled: true,
                        fillColor: c.surface,
                        prefixIcon: Icon(Icons.search_rounded, color: c.text2),
                        suffixIcon: _keyword.isEmpty
                            ? null
                            : IconButton(
                                tooltip: '清空',
                                icon: Icon(Icons.close_rounded, color: c.text2),
                                onPressed: () => setState(() {
                                  _input.clear();
                                  _keyword = '';
                                }),
                              ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(999), borderSide: BorderSide(color: c.lineSoft),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(999), borderSide: BorderSide(color: c.lineSoft),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: _keyword.isEmpty
                  ? note(Icons.auto_stories_rounded, '找一找写过的时光', '输入记得的几个字，比如地方、人名或那天吃了什么。账单请在账单页右上角搜索。')
                  : found.when(
                      loading: () => const Center(child: CircularProgressIndicator()),
                      error: (_, _) => LoadFailure(
                        message: '没能搜索，请重试',
                        onRetry: () => ref.invalidate(_foundMomentsProvider(_keyword)),
                      ),
                      data: (list) => list.isEmpty
                          ? note(Icons.search_off_rounded, '没有找到「$_keyword」', '换个词试试。这里只找时光里的标题和正文。')
                          : ListView.separated(
                              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                              padding: const EdgeInsets.fromLTRB(16, 4, 16, 32),
                              itemCount: list.length,
                              separatorBuilder: (_, _) => const SizedBox(height: 16),
                              itemBuilder: (context, i) => PaperPage(
                                key: ValueKey(list[i].moment.id),
                                child: MomentEntryView(
                                  entry: list[i],
                                  author: members[list[i].moment.memberId],
                                  images: images,
                                  showDate: true,
                                  onTap: !writable
                                      ? null
                                      : () => Navigator.of(context).push(MaterialPageRoute<MomentSaved>(
                                          builder: (_) => MomentEditor(
                                            day: list[i].moment.occurredAt, moment: list[i],
                                          ),
                                        )),
                                ),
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
