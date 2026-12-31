// 识别草稿的回收站：不要了的先留三天，能原样放回待核对；过期自己清掉。
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/ai/ai_draft_store.dart';
import 'package:chengtuan_ledger/ai/ai_import_job.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';

Map<String, dynamic> _draft(String title, int cents) => {
  'type': 'expense',
  'amount_cents': cents,
  'title': title,
  'category': '餐饮/奶茶',
  'account': '微信支付',
  'occurred_at': '2026-12-18T19:42:00',
  'image_indexes': [0],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late AiDraftStore store;
  Directory drafts() => Directory(p.join(tmp.path, 'ai_drafts'));
  Directory trash() => Directory(p.join(tmp.path, 'ai_drafts_trash'));

  /// 在草稿目录里摆一次识别：一张图加认出来的几笔。
  void seed(String key, List<Map<String, dynamic>> found, {bool pending = false}) {
    final dir = Directory(p.join(drafts().path, key))..createSync(recursive: true);
    File(p.join(dir.path, '0.jpg')).writeAsBytesSync([1, 2, 3]);
    store.write(key, {
      if (pending) 'pending': true,
      'mode': 'auto',
      'images': ['0.jpg'],
      'originals': [null],
      if (!pending) 'drafts': found,
    });
  }

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('draft_trash_');
    store = AiDraftStore(tmp);
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  group('存放', () {
    final now = DateTime(2026, 12, 30, 12);

    test('不要了的整份挪进回收站，连截图一起；放回去和原来一样', () {
      seed('1000', [_draft('奶茶', 1800)]);
      store.trash('1000', now: now);
      expect(drafts().listSync(), isEmpty);
      expect(store.readAll(), isEmpty, reason: '丢掉的不能下次打开又冒出来');

      final kept = store.readTrash(now: now.add(const Duration(days: 2, hours: 23))).single;
      expect((kept.key, kept.at), ('1000', now));
      expect((kept.json['drafts'] as List).single['title'], '奶茶');
      expect(File(kept.images.single).readAsBytesSync(), [1, 2, 3]);

      expect(store.restoreTrashed('1000'), '1000');
      expect(store.readTrash(now: now), isEmpty);
      final back = store.readAll().single;
      expect((back.key, (back.json['drafts'] as List).single['title']), ('1000', '奶茶'));
      expect(File(store.imagePath('1000', '0.jpg')).existsSync(), isTrue);
      expect(File(p.join(drafts().path, '1000', 'trashed_at')).existsSync(), isFalse);
    });

    test('留三天，过期的看一眼就清掉；没存完整的直接删，不进回收站', () {
      seed('1000', [_draft('奶茶', 1800)]);
      seed('2000', [_draft('午饭', 2500)]);
      store.trash('1000', now: now.subtract(const Duration(days: 3, minutes: 1)));
      store.trash('2000', now: now.subtract(const Duration(days: 2)));
      expect([for (final t in store.readTrash(now: now)) t.key], ['2000']);
      expect(Directory(p.join(trash().path, '1000')).existsSync(), isFalse);

      Directory(p.join(drafts().path, '3000')).createSync(recursive: true);
      File(p.join(drafts().path, '3000', '0.jpg')).writeAsBytesSync([9]);
      store.trash('3000', now: now);
      expect(Directory(p.join(drafts().path, '3000')).existsSync(), isFalse);
      expect([for (final t in store.readTrash(now: now)) t.key], ['2000']);
      expect(store.restoreTrashed('3000'), isNull);
    });

    test('还没识别的截图也留着，放回去还是「没识别完」', () {
      seed('1000', const [], pending: true);
      store.trash('1000', now: now);
      final kept = store.readTrash(now: now).single;
      expect(kept.json['pending'], isTrue);
      store.restoreTrashed('1000');
      expect(store.readAll().single.json['pending'], isTrue);
    });

    test('一次识别里只有几条不记：单独留一份，原来那份照常；放回来不盖掉现有的草稿', () {
      seed('1000', [_draft('奶茶', 1800), _draft('午饭', 2500)]);
      final key = store.trashCopy('1000', {
        'mode': 'auto', 'images': ['0.jpg'], 'originals': [null], 'drafts': [_draft('午饭', 2500)],
      }, now: now)!;
      expect(store.readAll().single.key, '1000');
      final kept = store.readTrash(now: now).single;
      expect((kept.json['drafts'] as List).single['title'], '午饭');
      expect(File(kept.images.single).readAsBytesSync(), [1, 2, 3]);

      final name = store.restoreTrashed(key)!;
      expect(name, isNot('1000'));
      expect([for (final d in store.readAll()) d.key], unorderedEquals(['1000', name]));
      // 名字就是放进回收站的时间，App 拿它当这次识别的时间。
      expect(DateTime.fromMicrosecondsSinceEpoch(int.parse(name)), now);

      store.deleteTrashed(key);
      expect(store.readTrash(now: now), isEmpty);
    });

    test('回收站里读不出来的东西清掉，不影响别的', () {
      seed('1000', [_draft('奶茶', 1800)]);
      store.trash('1000', now: now);
      final broken = Directory(p.join(trash().path, 'junk'))..createSync(recursive: true);
      File(p.join(broken.path, 'draft.json')).writeAsStringSync('{oops');
      expect([for (final t in store.readTrash(now: now)) t.key], ['1000']);
      expect(broken.existsSync(), isFalse);
    });
  });

  test('重新加载账本时即使不打开回收站，也清理过期草稿和截图，保留未过期的', () async {
    final now = DateTime.now();
    seed('1000', [_draft('奶茶', 1800)]);
    seed('2000', [_draft('午饭', 2500)]);
    store.trash('1000', now: now.subtract(const Duration(days: 3, minutes: 1)));
    store.trash('2000', now: now.subtract(const Duration(days: 2, hours: 23)));
    final unreadable = Directory(p.join(trash().path, '3000'))..createSync();
    File(p.join(unreadable.path, 'trashed_at')).writeAsBytesSync([0xff]);
    final container = ProviderContainer(overrides: [
      mediaStoreProvider.overrideWithValue(MediaStore(tmp)),
    ]);
    addTearDown(container.dispose);
    await container.read(aiJobsProvider.notifier).restored;

    // 直接看磁盘，调用 readTrash 本身就会触发清理。
    expect(Directory(p.join(trash().path, '1000')).existsSync(), isFalse);
    expect(unreadable.existsSync(), isTrue);
    expect(File(p.join(trash().path, '2000', '0.jpg')).readAsBytesSync(), [1, 2, 3]);
    expect(store.restoreTrashed('2000'), '2000');
  });

  test('App 里：丢弃的识别进回收站，放回来又在待核对里；用完的不进回收站', () async {
    SharedPreferences.setMockInitialValues({});
    final media = MediaStore(tmp);
    await media.ensureDirectories();
    final db = AppDatabase(NativeDatabase.memory(), deviceId: 'dev-a');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    seed('1000', [_draft('奶茶', 1800)]);
    seed('2000', [_draft('午饭', 2500)]);
    final container = ProviderContainer(overrides: [
      sharedPreferencesProvider.overrideWithValue(await SharedPreferences.getInstance()),
      appDatabaseProvider.overrideWithValue(db),
      mediaStoreProvider.overrideWithValue(media),
    ]);
    addTearDown(() async {
      container.dispose();
      await db.close();
    });
    final jobs = container.read(aiJobsProvider.notifier);
    container.listen(aiJobsProvider, (_, _) {});
    await jobs.restored;
    List<String> waiting() => [for (final j in container.read(aiJobsProvider)) j.drafts!.single.title];
    expect(waiting(), ['奶茶', '午饭']);

    // 奶茶不要了（放弃）；午饭记下了（用完）。
    final tea = container.read(aiJobsProvider).first;
    jobs.discard(tea.id);
    jobs.remove(container.read(aiJobsProvider).single.id);
    expect(waiting(), isEmpty);
    final kept = jobs.trashed().single;
    expect(((kept.json['drafts'] as List).single['title'], kept.images.length), ('奶茶', 1));
    expect(jsonEncode(kept.json), isNot(contains('午饭')));

    expect(await jobs.restoreTrashed(kept.key), isTrue);
    expect(waiting(), ['奶茶']);
    expect(jobs.trashed(), isEmpty);
    expect(File(container.read(aiJobsProvider).single.imagePaths.single).existsSync(), isTrue);
    expect(await jobs.restoreTrashed(kept.key), isFalse, reason: '已经放回去了');
  });
}
