import 'package:material_ui/material_ui.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/home_layout.dart';
import '../../core/utils/format.dart';
import '../../core/widgets/candy_widgets.dart';
import '../../data/database/app_database.dart';
import '../../data/repositories/moment_repository.dart';
import 'journal_text.dart';
import 'journal_widgets.dart';

/// 一条时光在手账页上的样子。
///
/// 有照片时照片贴在左上或右上角（按记录编号轮换），标题和正文绕着它排，心情贴纸压在照片下沿；
/// 没照片时只有文字，贴纸在标题或正文右边。最下面写着谁在几点记的。
class MomentEntryView extends StatelessWidget {
  const MomentEntryView({
    super.key,
    required this.entry,
    required this.author,
    required this.images,
    required this.onTap,
    this.showDate = false,
  });

  final MomentWithImages entry;
  final Member? author;

  /// 跟随首页的图片设置：关掉时不显示照片，只写有几张。
  final HomeImages images;
  final VoidCallback? onTap;

  /// 搜索结果里几天的记录混在一起，落款要带上日期。
  final bool showDate;

  static const _stickerDrop = 14.0;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final m = entry.moment;
    final showPhotos = entry.images.isNotEmpty && images != HomeImages.none;
    final sticker = m.mood.isEmpty ? null : MoodSticker(m.mood);
    final titleStyle = TextStyle(color: c.text, fontSize: 18, fontWeight: FontWeight.w900, height: 1.3);
    final bodyStyle = TextStyle(fontSize: 15.5, height: 1.7, color: c.text);
    final tape = [c.candy1, c.candy2, c.candy4, c.candy3][m.id % 4];

    final List<Widget> parts;
    if (showPhotos) {
      final onRight = m.id.isOdd;
      parts = [
        LayoutBuilder(
          builder: (context, box) {
            // 只有一两句话时照片小一点，不然旁边空出一大块。
            final brief = m.title.characters.length + m.body.characters.length < 28;
            final share = images != HomeImages.large ? 0.34 : (brief ? 0.36 : 0.44);
            final width = (box.maxWidth * share).clamp(96.0, 180.0);
            final pile = PhotoPile.sizeFor(width, entry.images);
            return FloatAround(
              onRight: onRight,
              floatSize: Size(pile.width, pile.height + (sticker == null ? 0 : _stickerDrop)),
              float: SizedBox(
                width: pile.width,
                height: pile.height + (sticker == null ? 0 : _stickerDrop),
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    PhotoPile(images: entry.images, tapeColor: tape, width: width, leanRight: onRight),
                    if (sticker != null)
                      Positioned(bottom: 0, left: onRight ? null : 2, right: onRight ? 2 : null, child: sticker),
                  ],
                ),
              ),
              title: m.title,
              titleStyle: titleStyle,
              body: m.body,
              bodyStyle: bodyStyle,
            );
          },
        ),
      ];
    } else {
      final body = m.body.isEmpty
          ? null
          : Text(m.body, maxLines: 8, overflow: TextOverflow.ellipsis, style: bodyStyle);
      parts = [
        if (m.title.isNotEmpty)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: Text(m.title, style: titleStyle)),
              if (sticker != null) Padding(padding: const EdgeInsets.only(left: 8), child: sticker),
            ],
          ),
        if (entry.images.isNotEmpty)
          Text('${entry.images.length} 张照片', style: TextStyle(color: c.text2, fontSize: 12)),
        if (body != null)
          if (m.title.isEmpty && sticker != null)
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: body),
                Padding(padding: const EdgeInsets.only(left: 10, top: 2), child: sticker),
              ],
            )
          else
            body
        else if (m.title.isEmpty && sticker != null)
          Align(alignment: Alignment.centerLeft, child: sticker),
      ];
    }
    final when = showDate ? '${fullDateLabel(m.occurredAt)} ${casualTime(m.occurredAt)}' : casualTime(m.occurredAt);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (i, part) in parts.indexed) ...[
            if (i > 0) const SizedBox(height: 10),
            part,
          ],
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Row(
              children: [
                if (author != null) ...[
                  MiniAvatar(name: author!.name, slot: author!.colorSlot, size: 18),
                  const SizedBox(width: 6),
                ],
                Flexible(
                  child: Text(
                    '${author == null ? '' : '${author!.name} · '}$when',
                    maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: c.text2, fontSize: 12),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
