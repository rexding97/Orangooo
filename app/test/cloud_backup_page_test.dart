// 网盘自动备份的设置页：连接、抄恢复码、备份、再次连接要原来的恢复码。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value;

import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/ai/ai_preferences.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/cloud_backup/backup_crypto.dart';
import 'package:chengtuan_ledger/data/cloud_backup/cloud_backup.dart';
import 'package:chengtuan_ledger/data/cloud_backup/cloud_backup_controller.dart';
import 'package:chengtuan_ledger/data/cloud_backup/webdav_client.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/ledgers/ledger_widgets.dart';
import 'package:chengtuan_ledger/features/settings/cloud_backup_page.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';

import 'fake_webdav.dart';
import 'ledger_ui_fakes.dart';
import 'test_fonts.dart';

class _Vault implements CloudBackupVault {
  String? value;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String? v) async => value = v;
}

Finder _key(String k) => find.byKey(ValueKey(k));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  testWidgets('连接网盘、抄恢复码、备份；再连同一个位置要原来的恢复码；失败超过 3 天首页提醒', (tester) async {
    tester.view.physicalSize = const Size(780, 1688);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    // 测试框架默认把所有网络请求挡掉，这里要真的连本机的假网盘。
    HttpOverrides.global = null;
    late FakeWebDav server;
    late Directory tmp;
    late AppDatabase db;
    late MediaStore media;
    late SharedPreferences prefs;
    await tester.runAsync(() async {
      SharedPreferences.setMockInitialValues({});
      prefs = await SharedPreferences.getInstance();
      server = await FakeWebDav.start();
      tmp = await Directory.systemTemp.createTemp('cloud_page_');
      media = MediaStore(Directory('${tmp.path}/support'));
      await media.ensureDirectories();
      db = AppDatabase(NativeDatabase.memory(), deviceId: 'cloud-page');
      await seedIfNeeded(db, now: DateTime(2026, 12, 1));
      // 三笔带图的账。
      final ledger = (await db.select(db.ledgers).get()).first;
      for (final (i, title) in ['早饭', '午饭', '晚饭'].indexed) {
        final id = await BillRepository(db).createBill(
          ledgerId: ledger.id,
          type: BillType.expense,
          amountCents: 1000 + i,
          occurredAt: DateTime(2026, 12, 18, 12),
          title: title,
          account: '微信支付',
        );
        final image = utf8.encode('原图：$title' * 50);
        final sha = sha256.convert(image).toString();
        final orig = 'media/originals/${sha.substring(0, 2)}/$sha.png';
        await media.originalFile(orig).parent.create(recursive: true);
        await media.originalFile(orig).writeAsBytes(image);
        await media.thumbFile('media/thumbs/$sha.jpg').writeAsBytes(utf8.encode('缩略图：$title'));
        await AttachmentRepository(db).addAttachment(
          ownerType: AttachmentOwnerType.bill,
          ownerId: id,
          sha256: sha,
          originalPath: orig,
          thumbPath: 'media/thumbs/$sha.jpg',
          kind: 'bill',
        );
      }
    });
    addTearDown(() async {
      await server.close();
      await db.close();
      tmp.deleteSync(recursive: true);
    });
    final vault = _Vault();
    var wifi = true;
    final container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        appDatabaseProvider.overrideWithValue(db),
        mediaStoreProvider.overrideWithValue(media),
        cloudBackupVaultProvider.overrideWithValue(vault),
        unmeteredNetworkProvider.overrideWithValue(() async => wifi),
        cloudBackupTempDirProvider.overrideWithValue(() async => tmp),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(container: container, child: const ChengtuanApp()),
    );

    Future<void> until(bool Function() done) async {
      for (var i = 0; i < 300 && !done(); i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(done(), isTrue, reason: '等太久了');
      await tester.pumpAndSettle();
    }

    await until(() => find.text('图记').evaluate().isNotEmpty);
    container.read(appRouterProvider).push(AppRoutes.settingsCloudBackup);
    await until(() => _key('cloud-connect').evaluate().isNotEmpty);

    // 共用这本账的另一部手机在备份：账本同步过来，这里就看得到。
    expect(find.text('这本账已经有手机在备份'), findsNothing);
    await tester.runAsync(() async {
      final ledger = (await db.select(db.ledgers).get()).first;
      await db.into(db.aiMemories).insert(
        AiMemoriesCompanion.insert(
          uuid: 'note-from-other-phone',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
          ledgerId: ledger.id,
          ownerUsername: const Value(AiPreferencesRepository.sharedOwner),
          merchantKey: 'other-phone',
          kind: const Value(AiPreferencesRepository.backupKind),
          state: const Value('hidden'),
          valueJson: Value(
            jsonEncode({
              'on': true,
              'ledger': ledger.uuid,
              'who': '小明',
              'at': DateTime.now().subtract(const Duration(days: 5)).toUtc().toIso8601String(),
              'images': 12,
              'pending': 3,
            }),
          ),
        ),
      );
    });
    await until(() => _key('cloud-other-other-phone').evaluate().isNotEmpty);
    expect(find.textContaining('小明的手机 · 上次成功'), findsOneWidget);
    expect(find.textContaining('还有 3 张图没传完'), findsOneWidget);
    expect(_key('cloud-other-stale-other-phone'), findsOneWidget);
    expect(find.text('一部手机备份就够了，这部手机可以不开。'), findsOneWidget);

    // 地址不像样、密码不对，都留在这一步并说明。
    await tester.enterText(_key('cloud-url'), '192.168.1.2/dav');
    await tester.tap(_key('cloud-connect'));
    await tester.pumpAndSettle();
    expect(find.textContaining('http://'), findsOneWidget);
    await tester.enterText(_key('cloud-url'), server.url);
    await tester.enterText(_key('cloud-user'), 'u');
    await tester.enterText(_key('cloud-password'), '错的');
    await tester.tap(_key('cloud-connect'));
    await until(() => find.text('网盘的账号或密码不对').evaluate().isNotEmpty);
    await tester.enterText(_key('cloud-password'), 'p');
    await tester.tap(_key('cloud-connect'));
    await until(() => _key('cloud-new-code').evaluate().isNotEmpty);

    // 没抄对不让过。
    final shown = tester.widget<SelectableText>(_key('cloud-new-code')).data!;
    final groups = shown.split('-');
    await tester.enterText(_key('cloud-code-confirm'), '${groups[0]}${groups[1]}');
    await tester.tap(_key('cloud-start'));
    await tester.pumpAndSettle();
    expect(find.textContaining('对不上'), findsOneWidget);
    expect(vault.value, isNull);
    await tester.enterText(_key('cloud-code-confirm'), '${groups[1]} ${groups[3]}'.toLowerCase());
    await tester.tap(_key('cloud-start'));
    await until(() => _key('cloud-enabled').evaluate().isNotEmpty);
    // 连上以后不会自己开始备份，要用户打开开关。
    expect(tester.widget<Switch>(_key('cloud-enabled')).value, isFalse);
    expect(server.files.keys.where((k) => k.contains('/snapshots/')), isEmpty);
    expect(server.files.keys.where((k) => k.endsWith('key.check')), hasLength(1));
    expect(_key('cloud-backup-now'), findsNothing);
    // 用流量时先问：只传账单，图片留着。
    wifi = false;
    await tester.tap(_key('cloud-enabled'));
    await until(() => _key('cloud-bills-only').evaluate().isNotEmpty);
    await tester.tap(_key('cloud-bills-only'));
    await until(() => find.textContaining('上次备份：').evaluate().isNotEmpty);
    expect(find.text('3 张图片，其中 3 张等连上 Wi-Fi 再传'), findsOneWidget);
    expect(server.files.keys.where((k) => k.contains('/snapshots/')), hasLength(1));
    expect(server.files.keys.where((k) => k.contains('blobs/')), isEmpty);
    // 点旁边关掉就什么都不做。
    final before = CloudBackupState.load(media).lastTry;
    await tester.tap(_key('cloud-backup-now'));
    await until(() => _key('cloud-with-images').evaluate().isNotEmpty);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(_key('cloud-with-images'), findsNothing);
    expect(CloudBackupState.load(media).lastTry, before);
    // 选连图片一起传，用流量也传。
    await tester.tap(_key('cloud-backup-now'));
    await until(() => _key('cloud-with-images').evaluate().isNotEmpty);
    // 备份时看得到做到哪一步、做了多少。这里把第二张原图卡住，好看清中间的样子。
    final gate = Completer<void>();
    var originals = 0;
    server.wait = (m, path) =>
        m == 'PUT' && path.contains('blobs/o/') && ++originals == 2 ? gate.future : null;
    await tester.tap(_key('cloud-with-images'));
    for (var i = 0; i < 300 && find.text('正在备份原图 1 / 3').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(find.text('正在备份原图 1 / 3'), findsOneWidget);
    // 3 张缩略图加 1 张原图，一共 6 步。
    expect(tester.widget<LinearProgressIndicator>(_key('cloud-progress')).value, closeTo(4 / 6, 0.001));
    expect(find.text('66%'), findsOneWidget);
    expect(_key('cloud-backup-now'), findsOneWidget);
    expect(tester.widget<PageButton>(_key('cloud-backup-now')).onTap, isNull, reason: '备份中不能再点');
    server.wait = null;
    gate.complete();
    await until(() => find.textContaining('上次备份：').evaluate().isNotEmpty);
    wifi = true;
    expect(_key('cloud-progress'), findsNothing);
    expect(find.text('3 张图片'), findsOneWidget);
    expect(tester.widget<Switch>(_key('cloud-enabled')).value, isTrue);
    expect(server.files.keys.where((k) => k.contains('/snapshots/')), hasLength(1));
    expect(CloudBackupConfig.parse(vault.value)!.code, BackupKey.parse(shown)!.code);
    expect(CloudBackupState.load(media).lastError, '');

    // 能再看恢复码。
    await tester.ensureVisible(_key('cloud-show-code'));
    await tester.tap(_key('cloud-show-code'));
    await tester.pumpAndSettle();
    expect(tester.widget<SelectableText>(_key('cloud-code-shown')).data, shown);
    await tester.tap(find.text('好了'));
    await tester.pumpAndSettle();

    // 网盘连不上了：记下原因；超过 3 天首页提醒。
    server.password = '改了';
    await tester.ensureVisible(_key('cloud-backup-now'));
    await tester.tap(_key('cloud-backup-now'));
    await until(() => _key('cloud-error').evaluate().isNotEmpty);
    expect(find.textContaining('账号或密码不对'), findsWidgets);
    server.password = 'p';
    final state = CloudBackupState.load(media)
      ..lastOk = DateTime.now().subtract(const Duration(days: 4))
      ..save();
    expect(state.lastError, isNotEmpty);
    await tester.runAsync(() => container.read(cloudBackupProvider.notifier).refresh());
    container.read(appRouterProvider).go(AppRoutes.home);
    await tester.pumpAndSettle();
    expect(_key('home-backup-overdue'), findsOneWidget);
    // 回到 App 时自动再试（失败已过一小时），成功后提醒消失。
    state
      ..lastTry = DateTime.now().subtract(const Duration(hours: 2))
      ..save();
    // 网盘请求走真实事件循环，页面和数据库订阅仍要靠 pump 推进。
    var retried = false;
    unawaited(container.read(cloudBackupProvider.notifier).runIfDue().then((_) => retried = true));
    await until(() => retried);
    expect(_key('home-backup-overdue'), findsNothing);
    expect(CloudBackupState.load(media).lastError, '');

    // 忘掉网盘后再连同一个位置：要原来的恢复码。
    container.read(appRouterProvider).push(AppRoutes.settingsCloudBackup);
    await until(() => _key('cloud-disconnect').evaluate().isNotEmpty);
    await tester.ensureVisible(_key('cloud-disconnect'));
    await tester.tap(_key('cloud-disconnect'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('不再使用'));
    await until(() => _key('cloud-connect').evaluate().isNotEmpty);
    expect(vault.value, isNull);
    expect(server.files, isNotEmpty, reason: '网盘上的备份不删');
    await tester.enterText(_key('cloud-url'), server.url);
    await tester.enterText(_key('cloud-user'), 'u');
    await tester.enterText(_key('cloud-password'), 'p');
    await tester.tap(_key('cloud-connect'));
    await until(() => _key('cloud-code-existing').evaluate().isNotEmpty);
    await tester.enterText(_key('cloud-code-existing'), BackupKey.generate().shown);
    await tester.tap(_key('cloud-use-code'));
    await until(() => find.text('恢复码不对').evaluate().isNotEmpty);
    await tester.enterText(_key('cloud-code-existing'), shown);
    await tester.tap(_key('cloud-use-code'));
    await until(() => _key('cloud-find').evaluate().isNotEmpty);
    expect(tester.widget<Switch>(_key('cloud-enabled')).value, isFalse, reason: '接上已有的备份不会自动开始传');
    // 进度文件读不出来：开关是关着的，也要看得到原因。
    CloudBackupState.fileOf(media).writeAsStringSync('{"enabled":');
    await tester.runAsync(() => container.read(cloudBackupProvider.notifier).refresh());
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(_key('cloud-enabled')).value, isFalse);
    expect(find.text(CloudBackupState.unreadable), findsOneWidget);
    await tester.tap(_key('cloud-find'));
    await until(() => find.textContaining(' 笔 · ').evaluate().isNotEmpty);
    expect(tester.takeException(), isNull);
  });

  Future<void> exerciseRestore(WidgetTester tester, {required bool history}) async {
    HttpOverrides.global = null;
    late FakeWebDav server;
    late Directory tmp;
    late AppDatabase source;
    late AppDatabase target;
    late MediaStore media;
    late String uuid;
    final key = BackupKey.generate();
    await tester.runAsync(() async {
      server = await FakeWebDav.start();
      tmp = await Directory.systemTemp.createTemp('cloud_page_restore_');
      media = MediaStore(Directory('${tmp.path}/a'));
      await media.ensureDirectories();
      source = AppDatabase(NativeDatabase.memory(), deviceId: 'a');
      await seedIfNeeded(source, now: DateTime(2026, 12, 1));
      uuid = (await source.select(source.ledgers).get()).single.uuid;
      final dav = WebDavClient(baseUrl: server.url, username: 'u', password: 'p');
      final cloud = CloudBackup(dav: dav, key: key);
      final ledger = await source.select(source.ledgers).getSingle();
      for (var day = 1; day <= (history ? 2 : 1); day++) {
        final id = await BillRepository(source).createBill(
          ledgerId: ledger.id,
          type: BillType.expense,
          amountCents: 1234 * day,
          occurredAt: DateTime(2026, 12, day),
        );
        if (!history) {
          final bytes = utf8.encode('虚构原图');
          final sha = sha256.convert(bytes).toString();
          final path = 'media/originals/${sha.substring(0, 2)}/$sha.png';
          await MediaStore.writeFile(media.originalFile(path), bytes);
          await AttachmentRepository(source).addAttachment(
            ownerType: AttachmentOwnerType.bill, ownerId: id, sha256: sha,
            originalPath: path, thumbPath: 'media/thumbs/$sha.jpg', kind: 'bill',
          );
        }
        await cloud.backup(db: source, mediaStore: media, now: DateTime.utc(2026, 12, day, 12));
      }
      if (history) {
        final latest = server.files.keys.singleWhere((k) => k.endsWith('20261202-120000.ogb'));
        server.files[latest] = server.files[latest]!.sublist(0, 12);
      } else {
        final file = server.files.keys.singleWhere((k) => k.contains('/blobs/o/'));
        server.files[file] = server.files[file]!.sublist(0, 12);
        final attachment = await source.select(source.attachments).getSingle();
        await media.originalFile(attachment.originalPath).delete();
      }
      dav.close();
      target = AppDatabase(NativeDatabase.memory(), deviceId: 'b');
    });
    addTearDown(
      () => tester.runAsync(() async {
        await server.close();
        await source.close();
        await target.close();
        tmp.deleteSync(recursive: true);
      }),
    );
    final vault = _Vault()
      ..value = CloudBackupConfig(url: server.url, username: 'u', password: 'p', code: key.code).toJson();
    final manager = FakeLedgerManager([testLedger('a', '日常')]);
    manager.runtimes
      ..['a'] = LedgerRuntime(localId: 'a', db: source, mediaStore: media, backendFactory: (_) => LocalBackend())
      ..['new'] = LedgerRuntime(
        localId: 'new',
        db: target,
        mediaStore: MediaStore(Directory('${tmp.path}/b')),
        backendFactory: (_) => LocalBackend(),
      );
    await pumpLedgerPage(
      tester,
      const CloudBackupPage(),
      overrides: [
        appDatabaseProvider.overrideWithValue(source),
        mediaStoreProvider.overrideWithValue(media),
        ledgerManagerProvider.overrideWithValue(manager),
        cloudBackupVaultProvider.overrideWithValue(vault),
        cloudBackupTempDirProvider.overrideWithValue(() async => tmp),
        otherBackupsProvider.overrideWith((ref) => Stream.value(const [])),
      ],
    );
    Future<void> until(Finder finder) async {
      for (var i = 0; i < 300 && finder.evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(finder, findsWidgets);
    }

    Future<void> tap(String k) async {
      await until(_key(k));
      await tester.pump(const Duration(seconds: 1));
      await tester.ensureVisible(_key(k));
      await tester.pump();
      await tester.tap(_key(k));
      await tester.pump(const Duration(milliseconds: 100));
    }

    if (!history) {
      await tap('cloud-fill-images');
      await until(find.textContaining('1 个文件已损坏'));
      expect(find.textContaining('网盘缺少 1 张缩略图'), findsOneWidget);
      expect(find.text('图片都在，不用补'), findsNothing);
    }
    await tap('cloud-find');
    await tap('cloud-ledger-$uuid');
    if (history) {
      await until(_key('cloud-snapshot-cancel'));
      final local = DateTime.utc(2026, 12, 2, 12).toLocal();
      expect(find.text(local.toString().split('.').first), findsOneWidget);
      await tap('cloud-snapshot-cancel');
      expect(manager.ledgers, hasLength(1));
      await tap('cloud-ledger-$uuid');
      await tap('cloud-snapshot-20261202-120000.ogb');
      await tap('name-ok');
      await until(find.textContaining('这份备份无法读取'));
      expect(manager.ledgers, hasLength(1));
      expect(manager.calls.where((c) => c.startsWith('create ')), isEmpty);
      await tap('cloud-ledger-$uuid');
      await tap('cloud-snapshot-20261201-120000.ogb');
    }
    await tap('name-ok');
    await until(_key('confirm-ok'));
    manager.error = StateError('打不开');
    await tap('confirm-ok');
    await until(find.textContaining('没能打开'));
    expect(find.textContaining('已恢复为新账本'), findsOneWidget);
    expect(find.textContaining('1 笔账单'), findsOneWidget);
    await tester.runAsync(() async {
      expect((await target.select(target.bills).getSingle()).amount, 1234);
      expect(await source.select(source.bills).get(), hasLength(history ? 2 : 1));
    });
    expect(find.text('没有成功，请再试一次'), findsNothing);
    expect(manager.calls.last, 'activate new');
    expect(manager.ledgers.map((l) => l.localId), ['a', 'new']);
    // 收尾要删临时文件，是真的读写，得让它跑完。
    for (var n = 0; n < 10; n++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(seconds: 1));
    }
    expect(find.text('没有成功，请再试一次'), findsNothing);
    expect(tmp.listSync().where((f) => f.path.endsWith('.zip')), isEmpty);
    expect(tester.takeException(), isNull);
  }

  testWidgets('从网盘恢复好了但打不开：账本留着，不说没有成功',
      (tester) => exerciseRestore(tester, history: false));
  testWidgets('网盘历史版本：取消或最新一份损坏不建账，改选旧版按实际笔数报告',
      (tester) => exerciseRestore(tester, history: true));
}
