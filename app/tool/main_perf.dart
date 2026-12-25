// 量帧时间用，不进安装包：flutter build apk --profile -t tool/main_perf.dart
import 'dart:io';
import 'dart:ui';

import 'package:chengtuan_ledger/main.dart' as app;
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

Future<void> main() async {
  final sw = Stopwatch()..start();
  WidgetsFlutterBinding.ensureInitialized();
  var first = true;
  final build = <int>[], raster = <int>[];
  WidgetsBinding.instance.addTimingsCallback((ts) {
    if (first) {
      first = false;
      // ignore: avoid_print
      print('PERF first-frame ${sw.elapsedMilliseconds}ms');
    }
    for (final FrameTiming t in ts) {
      build.add(t.buildDuration.inMicroseconds);
      raster.add(t.rasterDuration.inMicroseconds);
    }
    build.sort();
    raster.sort();
    String p(List<int> l) => 'p50=${l[l.length ~/ 2] / 1000} p90=${l[l.length * 9 ~/ 10] / 1000} max=${l.last / 1000}';
    // ignore: avoid_print
    print('PERF n=${build.length} build ${p(build)} | raster ${p(raster)}');
    build.clear();
    raster.clear();
  });
  await app.main();
  // ignore: avoid_print
  print('PERF main-done ${sw.elapsedMilliseconds}ms');
  await _bench();
}

/// 把 files/bench 里的图各存一遍，量保存一张图要多久。
Future<void> _bench() async {
  final support = await getApplicationSupportDirectory();
  final dir = Directory('${support.path}/bench');
  if (!dir.existsSync()) return;
  await Future<void>.delayed(const Duration(seconds: 3));
  for (var round = 0; round < 2; round++) {
    final tmp = Directory('${support.path}/bench_out')..createSync();
    final store = MediaStore(tmp);
    final files = dir.listSync().whereType<File>().toList()..sort((a, b) => a.path.compareTo(b.path));
    final all = Stopwatch()..start();
    for (final f in files) {
      final one = Stopwatch()..start();
      await store.importFile(f);
      // ignore: avoid_print
      print('PERF 存图 ${f.uri.pathSegments.last} ${f.lengthSync() ~/ 1024}KB ${one.elapsedMilliseconds}ms');
    }
    // ignore: avoid_print
    print('PERF 存图共 ${all.elapsedMilliseconds}ms');
    tmp.deleteSync(recursive: true);
  }
}
