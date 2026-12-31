import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Size;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/member_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/image_viewer/fullscreen_image_viewer.dart';
import 'package:chengtuan_ledger/features/settings/settings_page.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:chengtuan_ledger/sync/sync_providers.dart';

import 'ledger_ui_fakes.dart';
import 'sync_test_helpers.dart';
import 'test_fonts.dart';

void main() {
  setUpAll(loadTestFonts);

  test('页面和 AI 不直接从 SyncService 读「我是谁」，登录与账号页除外', () {
    const allowed = {
      // 说明这本账属于服务器上的哪个账号，不是记账人。
      'lib/features/ledgers/sync_mode_page.dart',
    };
    final direct = RegExp(
      r'(syncServiceProvider\)|\b(sync|service|syncService))\s*\.(memberUuid|username|displayName)\b',
    );
    final offenders = [
      for (final dir in ['lib/features', 'lib/ai'])
        for (final file in Directory(dir).listSync(recursive: true).whereType<File>())
          if (file.path.endsWith('.dart') &&
              !allowed.contains(file.path) &&
              direct.hasMatch(file.readAsStringSync()))
            file.path,
    ];
    expect(offenders, isEmpty);
  });

  test('仅本机和服务器同步：身份跟着账本接上服务器变化，和 SyncService 一致', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final device = await createTestDevice(FakeSyncBackend(), 'identity');
    addTearDown(device.dispose);
    final container = ProviderContainer(
      overrides: [syncServiceProvider.overrideWithValue(device.service)],
    );
    addTearDown(container.dispose);
    LedgerIdentity me() => container.read(ledgerIdentityProvider);
    expect(me().memberUuid, isNull);
    expect(me().ownerKey, '');
    await device.service.login(serverUrl: 'https://ledger.test', username: 'demo', password: 'demo-pass');
    expect(me(), const LedgerIdentity(memberUuid: 'member-demo', ownerKey: 'demo', displayName: 'Demo'));
  });

  group('整个 App', () {
    late AppDatabase db;
    late MediaStore store;
    late SharedPreferences prefs;
    late String herUuid;
    late int herBill;

    Future<void> prepare(WidgetTester tester) async {
      tester.view.physicalSize = const Size(780, 3000);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      await tester.runAsync(() async {
        SharedPreferences.setMockInitialValues({});
        prefs = await SharedPreferences.getInstance();
        final dir = await Directory.systemTemp.createTemp('chengtuan_identity_');
        store = MediaStore(dir);
        await store.ensureDirectories();
        db = AppDatabase(NativeDatabase.memory(), deviceId: 'identity');
        await seedIfNeeded(db, now: DateTime(2026, 12, 1));
        final ledger = (await db.select(db.ledgers).get()).first;
        final her = (await MemberRepository(db).getMembers()).firstWhere((m) => !m.isDefault);
        herUuid = her.uuid;
        final now = DateTime.now();
        herBill = await BillRepository(db).createBill(
          ledgerId: ledger.id,
          type: BillType.expense,
          amountCents: 3400,
          occurredAt: DateTime(now.year, now.month, 1, 12),
          title: '她的账',
          memberId: her.id,
        );
        addTearDown(() async {
          await db.close();
          await dir.delete(recursive: true);
        });
      });
    }

    Future<ProviderContainer> start(WidgetTester tester, {FakeBackend? p2p}) async {
      final container = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          ledgerManagerProvider.overrideWithValue(
            FakeLedgerManager([testLedger('main', '家', mode: p2p?.mode ?? LedgerMode.local)]),
          ),
          if (p2p == null) syncBackendProvider.overrideWithValue(FakeBackend(LedgerMode.local)),
          appDatabaseProvider.overrideWithValue(db),
          mediaStoreProvider.overrideWithValue(store),
          syncApiFactoryProvider.overrideWithValue(FakeSyncApiFactory(FakeSyncBackend())),
          if (p2p != null) ...[
            syncBackendProvider.overrideWithValue(p2p),
            ledgerIdentityProvider.overrideWithValue(p2p.identity),
            p2pLedgerServiceProvider.overrideWithValue(FakeP2pLedger()),
          ],
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const ChengtuanApp()));
      for (var i = 0; i < 4; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
        await tester.pump(const Duration(milliseconds: 100));
      }
      return container;
    }

    testWidgets('还没接线时「我的」页照常打开，新入口都在', (tester) async {
      await prepare(tester);
      final container = await start(tester);
      expect(find.text('她记'), findsOneWidget);
      container.read(appRouterProvider).push(AppRoutes.settings);
      await tester.pumpAndSettle();
      expect(find.byType(SettingsPage), findsOneWidget);
      for (final entry in ['settings-current-ledger', 'settings-categories', 'settings-account', 'settings-p2p', 'settings-ai-channel']) {
        expect(key(entry), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets('直连账本：按配对的成员显示「我」；状态提示、头部和登录页都换成直连的说法', (tester) async {
      await prepare(tester);
      final backend = FakeBackend(
        LedgerMode.p2p,
        status: const SyncStatus(phase: SyncPhase.waitingPeer, pendingCount: 2),
        identity: LedgerIdentity(memberUuid: herUuid, ownerKey: herUuid, displayName: '小红'),
      );
      final container = await start(tester, p2p: backend);
      expect(find.text('我记'), findsOneWidget);
      expect(find.text('她记'), findsNothing);
      expect(find.byTooltip('设备直连：等待对方上线 · 还有 2 条没同步'), findsOneWidget);

      final router = container.read(appRouterProvider)..push(AppRoutes.settings);
      await tester.pumpAndSettle();
      expect(find.text('设备直连 · 等待对方上线 · 小红'), findsOneWidget);
      router.push(AppRoutes.account);
      await tester.pumpAndSettle();
      expect(key('sync-login-button'), findsOneWidget, reason: '账号跟着手机，哪种账本都能登录');
    });

    testWidgets('直连账本看原图：向其他设备要，拿不到时说明', (tester) async {
      await prepare(tester);
      // 下回来的内容要对得上摘要才会写进去。
      final bytes = Uint8List.fromList([1, 2, 3]);
      final sha = '${sha256.convert(bytes)}';
      final original = 'media/originals/${sha.substring(0, 2)}/$sha.jpg';
      late Attachment attachment;
      await tester.runAsync(() async {
        await AttachmentRepository(db).addAttachment(
          ownerType: AttachmentOwnerType.bill,
          ownerId: herBill,
          sha256: sha,
          originalPath: original,
          thumbPath: 'media/thumbs/$sha.jpg',
          kind: 'bill',
        );
        attachment = (await db.select(db.attachments).get()).single;
      });
      final backend = FakeBackend(LedgerMode.p2p);
      final container = await start(tester, p2p: backend);
      final context = tester.element(key('home-sync-dot'));
      // ignore: unawaited_futures
      openImageViewer(context, attachments: [attachment], mediaStore: store);
      Future<void> wait() async {
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 100));
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
        }
        await tester.pump();
      }

      await wait();
      // 电脑忙的时候会慢一些，多等几轮。
      for (var i = 0; i < 20 && find.textContaining('没拿到原图').evaluate().isEmpty; i++) {
        await wait();
      }
      expect(backend.fetched, [sha]);
      expect(find.textContaining('没拿到原图'), findsOneWidget);

      await tester.runAsync(() async {
        backend.original = await File('${store.rootDir.path}/part').writeAsBytes(bytes);
      });
      await tester.tap(find.text('点一下重试'));
      for (var i = 0; i < 20 && !store.originalFile(original).existsSync(); i++) {
        await wait();
      }
      expect(backend.fetched, [sha, sha]);
      expect(store.originalFile(original).existsSync(), isTrue);
      expect(container.read(syncServiceProvider).loggedIn, isFalse);
    });
  });
}
