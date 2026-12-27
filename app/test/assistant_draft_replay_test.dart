// 助手的记账草稿：账记进去了、「已保存」还没写回对话就被关掉，重启后再点保存不能记两遍。
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/ai/ai_import_job.dart';
import 'package:chengtuan_ledger/ai/assistant_controller.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/recurring/recurring_generator.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/recurring_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/add_bill/add_bill_page.dart';

import 'test_fonts.dart';

final _at = DateTime(2026, 12, 18, 12);
const _monthly = DraftRecurring(frequency: RecurringFrequency.monthly);

/// 一条只有一笔草稿的助手回复，存成对话表里的样子。
Future<void> _seedMessage(
  AppDatabase db, {
  ReimburseStatus reimburse = ReimburseStatus.none,
  DraftRecurring? recurring,
  int refunded = 0,
}) async {
  final category = (await db.select(db.categories).get()).firstWhere((c) => c.kind == CategoryKind.expense);
  final message = AssistantMessage(id: 2, fromUser: false, text: '帮你记好草稿了', createdAt: _at)
    ..drafts = [
      AssistantDraft(
        AiDraftState(
          type: 'expense',
          amountCents: 3000,
          refundedCents: refunded,
          occurredAt: _at,
          title: '团子的月卡',
          categoryId: category.id,
        ),
        reimburse: reimburse,
        recurring: recurring,
      ),
    ];
  await _write(db, jsonEncode(message.toJson()));
}

Future<void> _write(AppDatabase db, String body) => db
    .into(db.assistantMessages)
    .insertOnConflictUpdate(AssistantMessagesCompanion.insert(id: const Value(2), bodyJson: body));

Future<String> _body(AppDatabase db) async => (await db.select(db.assistantMessages).getSingle()).bodyJson;

/// 把草稿改一改再写回去（去掉周期、改开始日期等）。
String _edit(String body, void Function(Map<String, dynamic> draft) change) {
  final json = jsonDecode(body) as Map<String, dynamic>;
  change((json['drafts'] as List).single as Map<String, dynamic>);
  return jsonEncode(json);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  group('对话里直接保存', () {
    late AppDatabase db;
    late SharedPreferences prefs;

    setUp(() async {
      SharedPreferences.setMockInitialValues({'device.id': 'test-device'});
      prefs = await SharedPreferences.getInstance();
      db = AppDatabase(NativeDatabase.memory(), deviceId: 'replay');
      addTearDown(db.close);
      await seedIfNeeded(db, now: _at);
    });

    /// 打开一次 App。
    Future<AssistantController> boot() async {
      final c = ProviderContainer(overrides: [
        appDatabaseProvider.overrideWithValue(db),
        sharedPreferencesProvider.overrideWithValue(prefs),
        ledgerIdentityProvider.overrideWithValue(LedgerIdentity.local),
      ]);
      addTearDown(c.dispose);
      final ctrl = c.read(assistantProvider.notifier);
      await ctrl.syncWithStorage(); // 等对话读完
      return ctrl;
    }

    /// 保存一次，落盘后再关掉。
    Future<int?> save() async {
      final ctrl = await boot();
      final id = await ctrl.saveDraft(2, 0);
      await ctrl.syncWithStorage();
      return id;
    }

    Future<List<Bill>> bills() => (db.select(db.bills)..where((b) => b.deletedAt.isNull())).get();
    Future<List<Refund>> refunds() => (db.select(db.refunds)..where((r) => r.deletedAt.isNull())).get();
    Future<List<RecurringRule>> rules() =>
        (db.select(db.recurringRules)..where((r) => r.deletedAt.isNull())).get();

    final cases = <String, Future<void> Function(AppDatabase)>{
      '普通支出': (db) => _seedMessage(db),
      '带退款': (db) => _seedMessage(db, refunded: 500),
      '带报销': (db) => _seedMessage(db, reimburse: ReimburseStatus.done),
      '带周期': (db) => _seedMessage(db, recurring: _monthly),
    };
    for (final MapEntry(key: name, value: seed) in cases.entries) {
      test('$name：对话回到保存前再保存，还是那一笔', () async {
        await seed(db);
        final before = await _body(db);
        final first = await save();

        await _write(db, before);
        expect(await save(), first);
        expect(await bills(), hasLength(1));
        expect((await refunds()).length, name == '带退款' ? 1 : 0);
        expect((await rules()).length, name == '带周期' ? 1 : 0);
        expect((jsonDecode(await _body(db))['drafts'] as List).single['saved'], first);
      });
    }

    test('旧对话里的草稿没有编号：按消息推出固定的，重启后还认得', () async {
      await _seedMessage(db);
      final legacy = _edit(await _body(db), (d) => d.remove('id'));
      await _write(db, legacy);
      final first = await save();

      await _write(db, legacy);
      expect(await save(), first);
      expect(await bills(), hasLength(1));
    });

    test('周期保存后，重放时关掉周期、打开周期或改了日期，都不重复记', () async {
      for (final (from, change) in <(DraftRecurring?, void Function(Map<String, dynamic>))>[
        (_monthly, (d) => d.remove('recurring')),
        (null, (d) => d['recurring'] = _monthly.toJson()),
        (_monthly, (d) => d['at'] = DateTime(2026, 11, 3).millisecondsSinceEpoch),
      ]) {
        await db.delete(db.bills).go();
        await db.delete(db.recurringRules).go();
        await _seedMessage(db, recurring: from);
        final before = await _body(db);
        final first = await save();

        await _write(db, _edit(before, change));
        expect(await save(), first);
        expect(await bills(), hasLength(1));
        expect((await rules()).length, from == null ? 0 : 1);
      }
    });

    for (final recurring in [null, _monthly]) {
      test('${recurring == null ? '普通' : '周期'}账记过又删掉：能重新记一笔，再重放也不重复', () async {
        await _seedMessage(db, recurring: recurring);
        final before = await _body(db);
        var last = (await save())!;

        for (var round = 0; round < 2; round++) {
          await BillRepository(db).softDeleteBill(last);
          await _write(db, before);
          final next = (await save())!;
          expect(next, isNot(last));
          expect(await bills(), hasLength(1));
          expect((await rules()).length, recurring == null ? 0 : 1, reason: '旧规则要停掉');
          await _write(db, before);
          expect(await save(), next);
          last = next;
        }
      });
    }

    test('周期账删掉后改成不定期再记：旧规则一起停掉', () async {
      await _seedMessage(db, recurring: _monthly);
      final before = await _body(db);
      await BillRepository(db).softDeleteBill((await save())!);
      await _write(db, _edit(before, (d) => d.remove('recurring')));
      await save();
      expect(await bills(), hasLength(1));
      expect(await rules(), isEmpty);
    });

    test('规则已经生成了后面几期：重放认的还是第一笔，规则删了也一样', () async {
      await _seedMessage(db, recurring: _monthly);
      final before = await _body(db);
      final first = await save();
      await RecurringGenerator(db).generateDue(now: DateTime(2027, 2, 20));
      expect(await bills(), hasLength(3));
      await RecurringRepository(db).softDeleteRule((await rules()).single.id);

      await _write(db, before);
      expect(await save(), first);
      expect(await bills(), hasLength(3));
    });

    test('同时保存两次只记一笔', () async {
      await _seedMessage(db, recurring: _monthly);
      final a = await boot();
      final b = await boot();
      final ids = await Future.wait([a.saveDraft(2, 0), a.saveDraft(2, 0), b.saveDraft(2, 0)]);
      await a.syncWithStorage();
      await b.syncWithStorage();
      expect(await bills(), hasLength(1));
      expect(await rules(), hasLength(1));
      expect(ids.nonNulls.toSet(), hasLength(1));
    });
  });

  group('改一改再存', () {
    setUpAll(() async {
      await loadTestFonts();
      await SvgAssetCache.preload();
    });

    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 8; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pumpAndSettle();
    }

    /// 建库、放好一条草稿，返回打开 App、改一改再存等动作。
    Future<
      ({
        AppDatabase db,
        String before,
        Future<ProviderContainer> Function() boot,
        Future<void> Function([Future<void> Function()? change]) editAndSave,
        Future<List<Bill>> Function() bills,
      })
    > prepare(WidgetTester tester, {DraftRecurring? recurring}) async {
        tester.view.physicalSize = const Size(720, 1600);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(tester.view.reset);
        late SharedPreferences prefs;
        late Directory tmp;
        late MediaStore store;
        late AppDatabase db;
        late String before;
        await tester.runAsync(() async {
          SharedPreferences.setMockInitialValues({'device.id': 'test-device'});
          prefs = await SharedPreferences.getInstance();
          tmp = await Directory.systemTemp.createTemp('replay_');
          store = MediaStore(tmp);
          await store.ensureDirectories();
          db = AppDatabase(NativeDatabase.memory(), deviceId: 'replay-ui');
          await seedIfNeeded(db, now: _at);
          await _seedMessage(db, recurring: recurring);
          before = await _body(db);
        });
        final containers = <ProviderContainer>[];
        addTearDown(() async {
          for (final c in containers) {
            c.dispose();
          }
          await db.close();
          tmp.deleteSync(recursive: true);
        });

        Future<ProviderContainer> boot() async {
          final c = ProviderContainer(overrides: [
            sharedPreferencesProvider.overrideWithValue(prefs),
            appDatabaseProvider.overrideWithValue(db),
            mediaStoreProvider.overrideWithValue(store),
          ]);
          containers.add(c);
          await tester.pumpWidget(
            UncontrolledProviderScope(key: UniqueKey(), container: c, child: const ChengtuanApp()),
          );
          await settle(tester);
          c.read(appRouterProvider).go(AppRoutes.assistant);
          await settle(tester);
          return c;
        }

        Future<void> editAndSave([Future<void> Function()? change]) async {
          await tester.tap(find.byKey(const ValueKey('assistant-save-edit-2-0')));
          await settle(tester);
          expect(find.byType(AddBillPage), findsOneWidget);
          await change?.call();
          await tester.tap(find.text('记下这笔').evaluate().isNotEmpty ? find.text('记下这笔') : find.text('保存').last);
          await settle(tester);
          expect(find.byType(AddBillPage), findsNothing);
        }

        Future<List<Bill>> bills() async =>
            (await tester.runAsync(() => (db.select(db.bills)..where((b) => b.deletedAt.isNull())).get()))!;

        return (db: db, before: before, boot: boot, editAndSave: editAndSave, bills: bills);
    }

    for (final recurring in [null, _monthly]) {
      testWidgets('记一笔页面保存后对话没写回：再从哪条路保存都是那一笔（周期 ${recurring != null}）', (tester) async {
        final (:db, :before, :boot, :editAndSave, :bills) = await prepare(tester, recurring: recurring);

        await boot();
        await editAndSave();
        final first = (await bills()).single;

        // 从「记一笔」页面再存一次。
        await tester.runAsync(() => _write(db, before));
        await boot();
        await editAndSave();
        expect([for (final b in await bills()) b.id], [first.id]);

        // 直接在对话里保存。
        await tester.runAsync(() => _write(db, before));
        final c = await boot();
        await tester.tap(find.byKey(const ValueKey('assistant-save-2-0')));
        await settle(tester);
        expect(c.read(assistantProvider).single.drafts.single.savedBillId, first.id);
        expect([for (final b in await bills()) b.id], [first.id]);
        final rules = await tester.runAsync(() => db.select(db.recurringRules).get());
        expect(rules, hasLength(recurring == null ? 0 : 1));
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle(const Duration(seconds: 5));
      });
    }

    testWidgets('记一笔页面改成退款保存：再存一次、回对话点保存，都不再记', (tester) async {
      final (:db, before: _, :boot, :editAndSave, :bills) = await prepare(tester);
      final target = (await tester.runAsync(() async {
        final ledger = (await db.select(db.ledgers).get()).single;
        return BillRepository(db).createBill(
          ledgerId: ledger.id,
          type: BillType.expense,
          amountCents: 9000,
          occurredAt: DateTime.now(),
          title: '橙子的外套',
        );
      }))!;
      Future<void> asRefund() async {
        await tester.tap(find.text('退款').first);
        await settle(tester);
        await tester.tap(find.text('选择要退款的账单'));
        await settle(tester);
        await tester.tap(find.text('橙子的外套').last);
        await settle(tester);
      }

      final c = await boot();
      await editAndSave(asRefund);
      await editAndSave(asRefund);
      await tester.tap(find.byKey(const ValueKey('assistant-save-2-0')));
      await settle(tester);
      expect(c.read(assistantProvider).single.drafts.single.savedBillId, target);
      expect([for (final b in await bills()) b.id], [target]);
      final refunds = await tester.runAsync(() => db.select(db.refunds).get());
      expect(refunds!.map((r) => r.amount), [3000]);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle(const Duration(seconds: 5));
    });
  });
}
