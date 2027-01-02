import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../ai/photo_vision.dart';
import '../../data/database/app_database.dart';
import '../../data/database/tables.dart';
import '../../data/providers.dart';

/// 去掉背景的主体，像剪下来贴上去的；白边和影子已经画在图里。
class PhotoSticker extends StatelessWidget {
  const PhotoSticker({super.key, required this.file});

  final File file;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) => Image.file(
      file,
      fit: BoxFit.contain,
      cacheWidth: (box.maxWidth * MediaQuery.devicePixelRatioOf(context)).ceil().clamp(64, 1440),
      gaplessPlayback: true,
      errorBuilder: (_, _, _) => const SizedBox.shrink(),
    ),
  );
}

/// 看时光照片的大图时，底下说这是什么，并选时光里显示贴纸还是照片。
class PhotoInsightBar extends ConsumerStatefulWidget {
  const PhotoInsightBar({super.key, required this.attachment});

  final Attachment attachment;

  @override
  ConsumerState<PhotoInsightBar> createState() => _PhotoInsightBarState();
}

class _PhotoInsightBarState extends ConsumerState<PhotoInsightBar> {
  @override
  void initState() {
    super.initState();
    final a = widget.attachment;
    if (a.ownerType != AttachmentOwnerType.moment) return;
    // 以前存的、别的手机同步来的照片，打开看的时候才识别，不在后台批量扫。
    unawaited(ref.read(photoVisionProvider).analyze(ref.read(mediaStoreProvider).originalFile(a.originalPath), a.sha256));
  }

  @override
  Widget build(BuildContext context) {
    final a = widget.attachment;
    if (a.ownerType != AttachmentOwnerType.moment) return const SizedBox.shrink();
    final insight = ref.watch(photoInsightProvider(a.sha256)).value;
    if (insight == null) return const SizedBox.shrink();
    final keep = ref.watch(keepPhotoProvider).contains(a.sha256);
    const style = TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w700);

    Widget option(String text, {required bool keepPhoto}) => Semantics(
      button: true,
      selected: keep == keepPhoto,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => ref.read(keepPhotoProvider.notifier).set(a.sha256, keep: keepPhoto),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(
            color: keep == keepPhoto ? Colors.white : null,
            borderRadius: BorderRadius.circular(999),
          ),
          child: Text(text, style: style.copyWith(color: keep == keepPhoto ? Colors.black87 : Colors.white)),
        ),
      ),
    );

    return Center(
      child: Container(
        padding: const EdgeInsets.all(4),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.55),
          borderRadius: BorderRadius.circular(999),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Text(insight.label, style: style),
            ),
            if (insight.sticker != null) ...[
              option('贴纸', keepPhoto: false),
              option('照片', keepPhoto: true),
            ],
          ],
        ),
      ),
    );
  }
}
