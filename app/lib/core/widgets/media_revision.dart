import 'package:flutter/foundation.dart';

/// 同步刚下载完缩略图 / 自定义图标后自增，让已显示的图片重新读取文件。
final ValueNotifier<int> mediaRevision = ValueNotifier<int>(0);

void bumpMediaRevision() {
  mediaRevision.value++;
}
