import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_tints.dart';
import '../../core/theme/home_layout.dart';
import '../../core/widgets/load_failure.dart';
import '../../data/repositories/moment_repository.dart';
import '../ledgers/ledger_writable.dart';
import 'journal_widgets.dart';
import 'moment_editor.dart';

final collectedProvider = StreamProvider.autoDispose<List<MomentWithImages>>(
  (ref) => ref.watch(momentRepositoryProvider).watchCollected(),
);

/// 收藏：存下来以后想回头看的东西，新的在前。目前是自己放进来的图和几句话。
class CollectedTab extends ConsumerWidget {
  const CollectedTab({super.key, required this.onAdd, required this.onOpen});

  /// 只读的账本里为 null。
  final VoidCallback? onAdd;
  final ValueChanged<MomentWithImages>? onOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final collected = ref.watch(collectedProvider);
    final images = ref.watch(homeLayoutProvider.select((layout) => layout.images));
    final writable = ref.watch(ledgerReadOnlyReasonProvider) == null;
    return collected.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (_, _) => LoadFailure(message: '收藏加载失败', onRetry: () => ref.invalidate(collectedProvider)),
      data: (list) => ListView(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 48),
        children: [
          if (writable && onAdd != null)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                key: const ValueKey('collect-add'),
                style: TextButton.styleFrom(foregroundColor: c.pInk),
                onPressed: onAdd,
                icon: const Icon(Icons.bookmark_add_outlined, size: 19),
                label: const Text('收一条'),
              ),
            ),
          if (list.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 18, 10, 0),
              child: Stack(
                clipBehavior: Clip.none,
                alignment: Alignment.topCenter,
                children: [
                  PaperPage(
                    padding: const EdgeInsets.fromLTRB(20, 28, 20, 22),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text('这里还没有收藏', style: TextStyle(
                          fontSize: 16, fontWeight: FontWeight.w800, color: c.text,
                        )),
                        const SizedBox(height: 8),
                        Text('看到想去的地方、想买的东西、有用的办法，截个图放进来，写一句是什么。'
                            '用图记选了不是账单的图，也可以直接放进收藏。',
                            style: TextStyle(color: c.text2, height: 1.6)),
                        const SizedBox(height: 12),
                        Text('在小红书、微信里截图就自动问要不要收、自动整理要点，这些还在做。',
                            style: TextStyle(color: c.text2, fontSize: 12.5, height: 1.5)),
                      ],
                    ),
                  ),
                  Positioned(top: -9, child: WashiTape(color: c.candy2)),
                ],
              ),
            ),
          for (final item in list)
            Padding(
              padding: const EdgeInsets.only(top: 14),
              child: _CollectCard(item: item, images: images, onTap: onOpen == null ? null : () => onOpen!(item)),
            ),
        ],
      ),
    );
  }
}

/// 一条收藏：图贴在左边，右边是它叫什么、记了什么、哪天收的。
class _CollectCard extends StatelessWidget {
  const _CollectCard({required this.item, required this.images, required this.onTap});

  final MomentWithImages item;
  final HomeImages images;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final m = item.moment;
    final showPhotos = item.images.isNotEmpty && images != HomeImages.none;
    final text = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (m.title.isNotEmpty)
          Text(m.title, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(
            color: c.text, fontSize: 16.5, fontWeight: FontWeight.w900, height: 1.3,
          )),
        if (m.body.isNotEmpty)
          Padding(
            padding: EdgeInsets.only(top: m.title.isEmpty ? 0 : 5),
            child: Text(m.body, maxLines: 4, overflow: TextOverflow.ellipsis,
                style: TextStyle(color: c.text, fontSize: 14.5, height: 1.6)),
          ),
        const SizedBox(height: 8),
        Text(
          '${m.occurredAt.month}.${m.occurredAt.day} 收的'
          '${!showPhotos && item.images.isNotEmpty ? ' · ${item.images.length} 张图' : ''}',
          style: TextStyle(color: c.text2, fontSize: 12),
        ),
      ],
    );
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: PaperPage(
        padding: const EdgeInsets.fromLTRB(14, 16, 16, 14),
        child: !showPhotos
            ? text
            : Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  PhotoPile(
                    images: item.images,
                    tapeColor: [c.candy2, c.candy3, c.candy1, c.candy4][m.id % 4],
                    width: 104,
                  ),
                  const SizedBox(width: 14),
                  Expanded(child: Padding(padding: const EdgeInsets.only(top: 8), child: text)),
                ],
              ),
      ),
    );
  }
}
