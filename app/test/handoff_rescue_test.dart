import 'dart:io';

import 'package:chengtuan_ledger/core/services/app_info_service.dart';
import 'package:chengtuan_ledger/data/backup/handoff_rescue.dart';
import 'package:chengtuan_ledger/data/backup/ledger_backup.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_manager.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/features/settings/handoff_page.dart';
import 'package:chengtuan_ledger/sync/sync_backend.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ledger_test_storage.dart';

class _Info extends AppInfoService {
  _Info(this.hasNew);
  final bool hasNew;
  final opened = <String>[];
  @override
  Future<bool> isPackageInstalled(String packageName) async => hasNew && packageName == 'cn.rexding.orangooo';
  @override
  Future<bool> openUrl(String url) async {
    opened.add(url);
    return true;
  }
}

/// 已经移交、新版又没了：旧版仍能取出账本，但不会恢复旧版记账。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const native = MethodChannel('orangooo/handoff');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory root;
  late TestStorage storage;
  late SharedPreferences prefs;
  late List<String> calls;

  /// 一本「我的账本」和一本归档的「旅行」，旅行里有一笔 12.34 元带图的账和一份草稿。
  Future<void> prepare() async {
    root = await Directory.systemTemp.createTemp('handoff_rescue_');
    storage = TestStorage(Directory('${root.path}/old'));
    SharedPreferences.setMockInitialValues({'device.id': 'old-phone'});
    prefs = await SharedPreferences.getInstance();
    final manager = await bootstrapLedgers(storage: storage, prefs: prefs, backendFactory: (_, _) => LocalBackend());
    final row = await manager.create(name: '旅行/橙子', mode: LedgerMode.local);
    final runtime = await manager.open(row.localId);
    final db = runtime.db;
    final ledger = await db.select(db.ledgers).getSingle();
    final bill = await BillRepository(db).createBill(
        ledgerId: ledger.id, type: BillType.expense, amountCents: 1234, occurredAt: DateTime(2026, 12));
    final bytes = List.generate(64, (i) => i);
    final sha = sha256.convert(bytes).toString();
    final path = 'media/originals/${sha.substring(0, 2)}/$sha.png';
    final original = runtime.mediaStore.originalFile(path);
    await original.parent.create(recursive: true);
    await original.writeAsBytes(bytes);
    await AttachmentRepository(db).addAttachment(ownerType: AttachmentOwnerType.bill, ownerId: bill, sha256: sha,
        originalPath: path, thumbPath: 'media/thumbs/$sha.jpg', kind: 'bill');
    await db.customStatement("INSERT OR REPLACE INTO sync_meta VALUES ('kept','1')");
    final parent = runtime.mediaStore.rootDir;
    await File('${parent.path}/ai_drafts/one/draft.json').create(recursive: true);
    await manager.setState(row.localId, LedgerState.archived);
    await manager.close();
  }

  setUp(() {
    calls = [];
  });
  tearDown(() async {
    messenger.setMockMethodCallHandler(native, null);
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('逐本导出，归档的也能取出，恢复成新账本后金额和原图都在', () async {
    await prepare();
    final rescue = HandoffRescue(prefs, storage: storage);
    final books = await rescue.books();
    expect(books, hasLength(2));
    final trip = books.singleWhere((b) => b.archived);
    final saved = File('${root.path}/saved.zip');
    final result = await rescue.export(trip, save: (f) async {
      await f.copy(saved.path);
      return true;
    });
    expect((result.saved, result.export.imageCount, result.export.missingOriginals, result.drafts), (true, 1, 0, 1));
    expect(await (await storage.mediaParent('handoff')).list().toList(), isEmpty, reason: '临时文件要清掉');

    final target = TestStorage(Directory('${root.path}/new'));
    final manager = await bootstrapLedgers(storage: target, prefs: prefs, backendFactory: (_, _) => LocalBackend());
    addTearDown(manager.close);
    final fresh = await manager.create(
        name: '找回的旅行', mode: LedgerMode.local, ledgerUuid: 'rescued', seed: false);
    final runtime = await manager.open(fresh.localId);
    await LedgerBackupService(db: runtime.db, mediaStore: runtime.mediaStore)
        .importFile(saved, asNew: const RestoreAsNew(ledgerUuid: 'rescued', name: '找回的旅行'));
    final bills = await runtime.db.select(runtime.db.bills).get();
    expect(bills.single.amount, 1234);
    final image = await runtime.db.select(runtime.db.attachments).getSingle();
    expect(await runtime.mediaStore.originalFile(image.originalPath).exists(), isTrue);
  });

  test('取消保存或保存出错都会清掉临时文件，旧账本不变', () async {
    await prepare();
    final rescue = HandoffRescue(prefs, storage: storage);
    final trip = (await rescue.books()).singleWhere((b) => b.archived);
    expect((await rescue.export(trip, save: (_) async => false)).saved, isFalse);
    await expectLater(rescue.export(trip, save: (_) => throw const FileSystemException('满了')),
        throwsA(isA<FileSystemException>()));
    expect(await (await storage.mediaParent('handoff')).list().toList(), isEmpty);
    expect((await rescue.books()).singleWhere((b) => b.archived), trip);
    final dbName = storage.docs.listSync().whereType<File>().map((f) => f.uri.pathSegments.last)
        .singleWhere((n) => n.startsWith('ledger_') && n.endsWith('.sqlite')).replaceAll('.sqlite', '');
    final db = AppDatabase(storage.openDatabase(dbName), deviceId: 'old-phone', localId: trip.localId);
    addTearDown(db.close);
    expect((await db.select(db.bills).get()).single.amount, 1234);
  });

  Future<_Info> open(WidgetTester tester, String phase, {List<String>? names, bool hasNew = false}) async {
    final info = _Info(hasNew);
    messenger.setMockMethodCallHandler(native, (call) async {
      calls.add(call.method);
      return call.method == 'status' ? {'phase': phase, 'session': 's', 'digest': 'd'} : null;
    });
    await tester.runAsync(prepare);
    await tester.pumpWidget(BridgeApp(
      startLedger: () async => fail('移交后不能启动旧账本'),
      storage: storage,
      info: info,
      saveFile: ({required name, required sourcePath, mimeType = ''}) async {
        expect(File(sourcePath).existsSync(), isTrue);
        names?.add(name);
        return true;
      },
    ));
    await tester.pumpAndSettle();
    return info;
  }

  /// 读写真实文件要走真实时间。
  Future<void> tapAndWait(WidgetTester tester, Finder button, Finder until) async {
    await tester.ensureVisible(button);
    await tester.tap(button);
    for (var i = 0; i < 100 && until.evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(until, findsOneWidget);
    await tester.pumpAndSettle();
  }

  testWidgets('移交后点开说明才列出账本，导出不改交接状态', (tester) async {
    final names = <String>[];
    await open(tester, 'committed', names: names);
    expect(find.textContaining('继续使用旧版'), findsNothing);
    await tapAndWait(tester, find.textContaining('导出旧版副本'), find.textContaining('停在移交那一刻'));
    await tapAndWait(tester, find.text('导出「旅行/橙子」（归档）'), find.textContaining('已保存「旅行/橙子」'));
    expect(names, ['橙团记账-旧版副本-旅行_橙子.zip']);
    expect(find.textContaining('1 份没确认的识别草稿不在副本里'), findsOneWidget);
    expect(calls.toSet(), {'status'}, reason: '只能查状态，不能取消或重新移交');
  });

  testWidgets('还能取消交接时不提供旧版副本', (tester) async {
    await open(tester, 'ready');
    expect(find.text('取消交接，恢复旧版'), findsOneWidget);
    expect(find.textContaining('导出旧版副本'), findsNothing);
  });

  testWidgets('还没装新版时先去官网下载，不能提前暂停旧版', (tester) async {
    final info = await open(tester, 'idle');
    expect(find.text('暂停旧版并准备本机交接'), findsNothing);
    expect(find.text('暂不迁移，继续使用旧版'), findsOneWidget);
    await tester.tap(find.text('去官网下载新版'));
    await tester.pumpAndSettle();
    expect(info.opened, ['https://orangooo.rexding.cn/#download']);
  });

  testWidgets('装好新版后可以准备交接', (tester) async {
    await open(tester, 'idle', hasNew: true);
    expect(find.text('暂停旧版并准备本机交接'), findsOneWidget);
    expect(find.text('去官网下载新版'), findsNothing);
  });

  testWidgets('移交后新版不在了，按钮改成去下载', (tester) async {
    final info = await open(tester, 'committed');
    expect(find.text('打开新版'), findsNothing);
    await tester.tap(find.text('去官网下载新版'));
    await tester.pumpAndSettle();
    expect(info.opened, hasLength(1));
    expect(calls.toSet(), {'status'});
  });
}
