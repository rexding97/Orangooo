import 'dart:io';

import 'package:path/path.dart' as p;

import '../../data/ledgers/ledger_contracts.dart';

/// 账本里引用到的一张图片。
typedef LedgerImage = ({String sha, File? original, File? thumb, bool icon});

/// 本机这本账当前引用的全部图片，按内容去重。
Future<List<LedgerImage>> ledgerImages(LedgerRuntime runtime) async {
  final media = runtime.mediaStore;
  final out = <String, LedgerImage>{};
  for (final r in await runtime.db
      .customSelect(
        'SELECT sha256, original_path, thumb_path FROM attachments WHERE deleted_at IS NULL ORDER BY id',
      )
      .get()) {
    final sha = r.read<String>('sha256');
    if (!_sha.hasMatch(sha)) continue;
    final original = r.read<String>('original_path'), thumb = r.read<String>('thumb_path');
    out.putIfAbsent(
      sha,
      () => (
        sha: sha,
        original: original.isEmpty ? null : media.originalFile(original),
        thumb: thumb.isEmpty ? null : media.thumbFile(thumb),
        icon: false,
      ),
    );
  }
  for (final r in await runtime.db
      .customSelect(
        "SELECT DISTINCT icon_ref FROM categories WHERE deleted_at IS NULL AND icon_type = 'custom'",
      )
      .get()) {
    final sha = p.basenameWithoutExtension(r.read<String>('icon_ref'));
    if (!_sha.hasMatch(sha)) continue;
    out['icon-$sha'] = (
      sha: sha,
      original: media.iconFile('media/icons/$sha.png'),
      thumb: null,
      icon: true,
    );
  }
  return out.values.toList();
}

final _sha = RegExp(r'^[0-9a-f]{64}$');

/// 把 [shas] 这些图片从一本账复制到另一本，已经有的不动。返回新写的文件，失败时好删掉。
///
/// 放的位置和写入附件记录时 `SyncEngine` 用的路径一致。
Future<void> copyImages(
  LedgerRuntime from,
  LedgerRuntime to,
  Set<String> shas,
  List<File> written,
) async {
  final placed = {
    for (final r in await to.db
        .customSelect('SELECT sha256, original_path, thumb_path FROM attachments ORDER BY id DESC')
        .get())
      r.read<String>('sha256'): (r.read<String>('original_path'), r.read<String>('thumb_path')),
  };
  final media = to.mediaStore;
  for (final image in await ledgerImages(from)) {
    final sha = image.sha;
    if (!shas.contains(sha)) continue;
    final (original, thumb) = placed[sha] ??
        ('media/originals/${sha.substring(0, 2)}/$sha.jpg', 'media/thumbs/$sha.jpg');
    await _copy(
      image.original,
      image.icon ? media.iconFile('media/icons/$sha.png') : media.originalFile(original),
      written,
    );
    await _copy(image.thumb, media.thumbFile(thumb), written);
  }
}

Future<void> _copy(File? source, File target, List<File> written) async {
  if (source == null || !await source.exists() || await target.exists()) return;
  await target.parent.create(recursive: true);
  // 先写临时名再改名，中途被杀不会留下半张图。
  final part = await source.copy('${target.path}.part');
  written.add(part);
  await part.rename(target.path);
  written
    ..removeLast()
    ..add(target);
}

/// 删掉这次新写的图片。
Future<void> removeImages(List<File> written) async {
  for (final f in written) {
    try {
      if (await f.exists()) await f.delete();
    } catch (_) {
      // 只是多占一点空间。
    }
  }
}
