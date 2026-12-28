// 记一笔 / 账单详情 / 退款 / 看图的体验回归：未保存提醒、键盘不叠、退款可查看可删除、金额输入过滤、双击放大。
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:chengtuan_ledger/app.dart';
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/core/services/image_picker_service.dart';
import 'package:chengtuan_ledger/core/theme/theme_controller.dart';
import 'package:chengtuan_ledger/core/widgets/svg_asset_cache.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/providers.dart';
import 'package:chengtuan_ledger/data/repositories/account_repository.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:chengtuan_ledger/features/add_bill/add_bill_page.dart';
import 'package:chengtuan_ledger/features/bill_detail/add_refund_page.dart';
import 'package:chengtuan_ledger/features/image_viewer/fullscreen_image_viewer.dart';

import 'test_fonts.dart';

class _H {
  _H(this.container, this.key, this.billId);
  final ProviderContainer container;
  final GlobalKey key;
  final int billId;
}

Future<_H> _pump(WidgetTester tester, {required double width, double scale = 1.0, bool dark = false}) async {
  tester.view.physicalSize = Size(width * 2, 800 * 2);
  tester.view.devicePixelRatio = 2.0;
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  late SharedPreferences prefs;
  late Directory tmp;
  late MediaStore store;
  late AppDatabase db;
  late int billId;
  await tester.runAsync(() async {
    SharedPreferences.setMockInitialValues({
      if (dark) 'appearance.themeId': 'starlight-cocoa',
    });
    prefs = await SharedPreferences.getInstance();
    tmp = await Directory.systemTemp.createTemp('ux_bill_');
    store = MediaStore(Directory('${tmp.path}/support'));
    await store.ensureDirectories();
    db = AppDatabase(NativeDatabase.memory(), deviceId: 'ux');
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final cats = await db.select(db.categories).get();
    final cat = cats.firstWhere((c) => c.parentId != null && c.kind == CategoryKind.expense);
    final ledger = await db.select(db.ledgers).getSingle();
    billId = await BillRepositoryX(db).create(ledger.id, cat.id);
    final items = <NewAttachment>[];
    for (var i = 0; i < 14; i++) {
      final bytes = File('assets/demo/demo_${(i % 8) + 1}.png').readAsBytesSync();
      final s = await store.importBytes(bytes, extension: '.png', kind: 'bill');
      items.add(NewAttachment(sha256: '${s.sha256}$i', originalPath: s.originalPath, thumbPath: s.thumbPath, width: s.width, height: s.height, kind: 'bill'));
    }
    await AttachmentRepository(db).addAttachments(ownerType: AttachmentOwnerType.bill, ownerId: billId, items: items);
  });
  final container = ProviderContainer(overrides: [
    sharedPreferencesProvider.overrideWithValue(prefs),
    appDatabaseProvider.overrideWithValue(db),
    mediaStoreProvider.overrideWithValue(store),
    imagePickerServiceProvider.overrideWithValue(_DemoPicker()),
  ]);
  // 详情里加退款 / 报销
  await tester.runAsync(() async {
    final refunds = container.read(refundRepositoryProvider);
    await refunds.addRefund(billId: billId, amountCents: 1200, occurredAt: DateTime(2026, 12, 3, 10), reason: '少送了一杯生椰拿铁，商家同意部分退款，并承诺下次补偿一张优惠券，客服很好说话');
    await refunds.addRefund(billId: billId, amountCents: 800, occurredAt: DateTime(2026, 12, 4, 9), reason: '');
    await container.read(billRepositoryProvider).updateReimbursement(billId: billId, status: ReimburseStatus.done, reimbursedCents: 5000, reimbursedAt: DateTime(2026, 12, 5), reimburseNote: '公司报销 · 差旅费第二批');
  });
  addTearDown(() async {
    container.dispose();
    await db.close();
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });
  final key = GlobalKey();
  await tester.pumpWidget(UncontrolledProviderScope(
    container: container,
    child: RepaintBoundary(key: key, child: const ChengtuanApp()),
  ));
  await tester.pumpAndSettle(const Duration(milliseconds: 100));
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
  await tester.pumpAndSettle(const Duration(milliseconds: 100));
  return _H(container, key, billId);
}

class _DemoPicker implements ImagePickerService {
  @override
  Future<List<XFile>> pickMultiple({int? limit}) async =>
      [XFile('assets/demo/demo_1.png'), XFile('assets/demo/demo_2.png')];

  @override
  Future<XFile?> pickFromCamera() async => null;
}

class BillRepositoryX {
  BillRepositoryX(this.db);
  final AppDatabase db;
  Future<int> create(int ledgerId, int catId) async {
    final members = await db.select(db.members).get();
    return BillRepository(db).createBill(
      ledgerId: ledgerId,
      type: BillType.expense,
      amountCents: 128800,
      categoryId: catId,
      occurredAt: DateTime(2026, 12, 2, 12, 30),
      note: '一楼大标题：瑞幸生椰拿铁（大杯/少冰/少甜）×2\n小标题：规格 450ml · 单价 ¥19.9\n另外加了一份提拉米苏蛋糕，满减后实付，配送费 ¥3',
      title: '周末给小团买的生椰拿铁和蛋糕',
      merchant: '瑞幸咖啡（某某路店）',
      memberId: members.first.id,
    );
  }
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pumpAndSettle(const Duration(milliseconds: 100));
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
  await tester.pumpAndSettle(const Duration(milliseconds: 100));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await loadTestFonts();
    await SvgAssetCache.preload();
  });

  testWidgets('记一笔：填了金额再关闭会先确认；标题输入时金额键盘让位给系统键盘', (tester) async {
    final h = await _pump(tester, width: 360);
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.billNew);
    await _settle(tester);

    // 什么都没填：直接关闭，不打扰。
    await tester.tap(find.byTooltip('关闭'));
    await _settle(tester);
    expect(find.byType(AddBillPage), findsNothing);

    router.push(AppRoutes.billNew);
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('keypad-8')));
    await tester.pump();
    await tester.tap(find.byTooltip('关闭'));
    await _settle(tester);
    expect(find.text('放弃这笔记账？'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('add-bill-keep-editing')));
    await _settle(tester);
    expect(find.byType(AddBillPage), findsOneWidget);

    // 标题框聚焦且系统键盘弹出：金额键盘收起；键盘收起（安卓返回键）后金额键盘回来。
    await tester.ensureVisible(find.byKey(const ValueKey('add-bill-title-field')));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('add-bill-title-field')));
    tester.view.viewInsets = const FakeViewPadding(bottom: 600);
    await _settle(tester);
    expect(find.byKey(const ValueKey('keypad-1')), findsNothing);
    tester.view.resetViewInsets();
    await _settle(tester);
    expect(find.byKey(const ValueKey('keypad-1')), findsOneWidget);

    // 系统返回也走确认；确认放弃后关闭。
    await tester.binding.handlePopRoute();
    await _settle(tester);
    expect(find.text('放弃这笔记账？'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('add-bill-discard')));
    await _settle(tester);
    expect(find.byType(AddBillPage), findsNothing);
  });

  testWidgets('记一笔：分类平铺选择，点大类在下方展开小类，可直接新增小类', (tester) async {
    final h = await _pump(tester, width: 390);
    final db = h.container.read(appDatabaseProvider);
    final cats = await tester.runAsync(() => db.select(db.categories).get()) ?? const <Category>[];
    final shopping = cats.firstWhere((c) => c.name == '购物' && c.parentId == null);
    final meal = cats.firstWhere((c) => c.name == '餐饮' && c.parentId == null);
    final beauty = cats.firstWhere((c) => c.name == '美妆');
    final clothes = cats.firstWhere((c) => c.name == '衣服');
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.billNew);
    await tester.pumpAndSettle();

    // 一级分类全部平铺（不再横向滑动）。
    expect(find.byKey(ValueKey('add-bill-cat-top-${meal.id}')), findsOneWidget);
    expect(find.byKey(ValueKey('add-bill-cat-top-${shopping.id}')), findsOneWidget);
    expect(find.byKey(ValueKey('add-bill-cat-child-${beauty.id}')), findsNothing);

    final shopTop = find.byKey(ValueKey('add-bill-cat-top-${shopping.id}'));
    await tester.ensureVisible(shopTop);
    await tester.tap(shopTop);
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('add-bill-cat-panel-${shopping.id}')), findsOneWidget);
    expect(find.byKey(ValueKey('add-bill-cat-child-${clothes.id}')), findsOneWidget);
    final beautyTile = find.byKey(ValueKey('add-bill-cat-child-${beauty.id}'));
    await tester.ensureVisible(beautyTile);
    await tester.tap(beautyTile);
    await tester.pumpAndSettle();

    // 面板里的「新增」：直接在「购物」下加一个小类并选中。
    final addTile = find.byKey(ValueKey('add-bill-cat-add-${shopping.id}'));
    await tester.ensureVisible(addTile);
    await tester.tap(addTile);
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('add-bill-new-category-field')), '香薰');
    await tester.tap(find.byKey(const ValueKey('add-bill-new-category-confirm')));
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    final after = await tester.runAsync(() => db.select(db.categories).get()) ?? const <Category>[];
    final created = after.firstWhere((c) => c.name == '香薰');
    expect(created.parentId, shopping.id);
    expect(find.byKey(ValueKey('add-bill-cat-child-${created.id}')), findsOneWidget);
  });

  testWidgets('编辑账单：没改动直接关闭，改了再关闭要确认', (tester) async {
    final h = await _pump(tester, width: 360);
    final router = h.container.read(appRouterProvider);
    router.push(AppRoutes.billEditPath(h.billId));
    await _settle(tester);
    await tester.tap(find.byTooltip('关闭'));
    await _settle(tester);
    expect(find.byType(AddBillPage), findsNothing);

    router.push(AppRoutes.billEditPath(h.billId));
    await _settle(tester);
    // 1288.00 → 128（只删小数位金额不变，不算改动）。
    for (var i = 0; i < 4; i++) {
      await tester.tap(find.byKey(const ValueKey('keypad-⌫')));
      await tester.pump();
    }
    await tester.tap(find.byTooltip('关闭'));
    await _settle(tester);
    expect(find.text('放弃这次修改？'), findsOneWidget);
  });

  testWidgets('账单详情：删除弹窗打开后退款原因变化，旧确认保留退款', (tester) async {
    final h = await _pump(tester, width: 360);
    h.container.read(appRouterProvider).push(AppRoutes.billDetailPath(h.billId));
    await _settle(tester);
    final db = h.container.read(appDatabaseProvider);
    final first = (await db.select(db.refunds).get()).first;
    final item = find.byKey(ValueKey('refund-item-${first.id}'));
    await tester.scrollUntilVisible(item, 200, scrollable: find.byType(Scrollable).first);
    await tester.tap(item);
    await _settle(tester);
    await tester.tap(find.text('删除这笔退款'));
    await _settle(tester);
    await db.customStatement("UPDATE refunds SET reason = '新原因' WHERE id = ?", [first.id]);
    await tester.tap(find.byKey(const ValueKey('refund-delete-confirm')));
    await _settle(tester);
    expect((await db.select(db.refunds).get()).firstWhere((r) => r.id == first.id).deletedAt, isNull);
    expect(find.textContaining('重新确认'), findsOneWidget);
  });

  testWidgets('账单详情：旧备注弹窗不能覆盖同步后的新备注', (tester) async {
    final h = await _pump(tester, width: 360);
    final db = h.container.read(appDatabaseProvider);
    h.container.read(appRouterProvider).push(AppRoutes.billDetailPath(h.billId));
    await _settle(tester);
    final note = find.byKey(const ValueKey('detail-edit-note'));
    await tester.scrollUntilVisible(note, 200, scrollable: find.byType(Scrollable).first);
    await tester.ensureVisible(note);
    await _settle(tester);
    await tester.tap(note);
    await _settle(tester);
    await tester.enterText(find.byKey(const ValueKey('detail-text-field')), '我的备注');
    await db.customStatement("UPDATE bills SET note = '团子备注' WHERE id = ?", [h.billId]);
    await tester.tap(find.byKey(const ValueKey('detail-text-save')));
    await _settle(tester);
    expect((await BillRepository(db).getBill(h.billId))!.note, '团子备注');
    expect(find.text('我的备注'), findsOneWidget);
    expect(find.textContaining('重新打开'), findsOneWidget);
  });

  testWidgets('账单详情：点退款记录看完整原因，可确认后删除', (tester) async {
    final h = await _pump(tester, width: 360);
    h.container.read(appRouterProvider).push(AppRoutes.billDetailPath(h.billId));
    await _settle(tester);
    final db = h.container.read(appDatabaseProvider);
    final refunds = await tester.runAsync(() => db.select(db.refunds).get());
    final first = refunds!.firstWhere((r) => r.amount == 1200);
    final item = find.byKey(ValueKey('refund-item-${first.id}'));
    await tester.scrollUntilVisible(item, 200, scrollable: find.byType(Scrollable).first);
    await tester.tap(item);
    await _settle(tester);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('refund-sheet-reason'))).data,
      first.reason,
    );
    await tester.tap(find.text('删除这笔退款'));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('refund-delete-confirm')));
    await _settle(tester);
    final after = await tester.runAsync(() => db.select(db.refunds).get());
    expect(after!.firstWhere((r) => r.id == first.id).deletedAt, isNotNull);
    expect(find.byKey(ValueKey('refund-item-${first.id}')), findsNothing);
  });

  testWidgets('添加退款：金额框自动聚焦，只接受最多两位小数', (tester) async {
    final h = await _pump(tester, width: 360);
    h.container.read(appRouterProvider).push(AppRoutes.billRefundPath(h.billId));
    await _settle(tester);
    expect(find.byType(AddRefundPage), findsOneWidget);
    final field = find.byKey(const ValueKey('refund-amount-field'));
    expect(tester.widget<TextField>(field).autofocus, isTrue);
    await tester.enterText(field, '12.345');
    await tester.pump();
    expect(tester.widget<TextField>(field).controller!.text, '12.34');
    // 填过内容后关闭要确认。
    await tester.tap(find.byTooltip('关闭'));
    await _settle(tester);
    expect(find.text('放弃这笔退款？'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('refund-discard')));
    await _settle(tester);
    expect(find.byType(AddRefundPage), findsNothing);
  });

  testWidgets('账单详情：直接改分类、账户、记账人、标签', (tester) async {
    final h = await _pump(tester, width: 360);
    final db = h.container.read(appDatabaseProvider);
    late Account account;
    late Member other;
    late Category cat;
    late int tagId;
    await tester.runAsync(() async {
      final bill = await (db.select(db.bills)..where((b) => b.id.equals(h.billId))).getSingle();
      account = (await AccountRepository(db).getAccounts()).firstWhere((a) => a.id != bill.accountId);
      other = (await db.select(db.members).get()).firstWhere((m) => m.id != bill.memberId);
      final cats = await db.select(db.categories).get();
      cat = cats.firstWhere(
        (c) => c.kind == CategoryKind.expense && c.parentId != null && c.id != bill.categoryId,
      );
      tagId = await TagRepository(db).createTag(ledgerId: bill.ledgerId, name: '家常');
    });
    h.container.read(appRouterProvider).push(AppRoutes.billDetailPath(h.billId));
    await _settle(tester);
    Future<void> tapRow(String key) async {
      final f = find.byKey(ValueKey(key));
      await tester.scrollUntilVisible(f, 200, scrollable: find.byType(Scrollable).first);
      await tester.ensureVisible(f);
      await _settle(tester);
      await tester.tap(f);
      await _settle(tester);
    }

    Future<Bill> bill() async => (await tester.runAsync(
          () => (db.select(db.bills)..where((b) => b.id.equals(h.billId))).getSingle(),
        ))!;

    await tapRow('detail-edit-account');
    await tester.tap(find.byKey(ValueKey('detail-account-${account.id}')));
    await _settle(tester);
    expect((await bill()).accountId, account.id);
    expect((await bill()).account, account.name);
    expect(find.text('账户改为「${account.name}」'), findsOneWidget);

    await tapRow('detail-edit-member');
    await tester.tap(find.byKey(ValueKey('detail-member-${other.id}')));
    await _settle(tester);
    expect((await bill()).memberId, other.id);

    await tapRow('detail-edit-category');
    await tester.tap(find.byKey(ValueKey('detail-category-top-${cat.parentId}')));
    await _settle(tester);
    final child = find.byKey(ValueKey('detail-category-child-${cat.id}'));
    if (child.evaluate().isEmpty) {
      // 当前大类本来就展开着，刚才那一下把它收起来了。
      await tester.tap(find.byKey(ValueKey('detail-category-top-${cat.parentId}')));
      await _settle(tester);
    }
    await tester.ensureVisible(child);
    await _settle(tester);
    await tester.tap(child);
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('detail-category-confirm')));
    await _settle(tester);
    expect((await bill()).categoryId, cat.id);

    Future<int> tagCount() async => (await tester.runAsync(
          () => db.select(db.billTags).get(),
        ))!
            .where((t) => t.billId == h.billId && t.tagId == tagId && t.deletedAt == null)
            .length;
    for (final expected in [1, 0]) {
      await tapRow('detail-edit-tags');
      await tester.tap(find.byKey(ValueKey('detail-tag-$tagId')));
      await _settle(tester);
      await tester.tap(find.byKey(const ValueKey('detail-tag-confirm')));
      await _settle(tester);
      expect(await tagCount(), expected);
    }
    expect((await bill()).amount, 128800, reason: '其他内容不受影响');
  });

  testWidgets('账单详情：直接改备注、加图片、删图片可撤销', (tester) async {
    final h = await _pump(tester, width: 360);
    final db = h.container.read(appDatabaseProvider);
    h.container.read(appRouterProvider).push(AppRoutes.billDetailPath(h.billId));
    await _settle(tester);
    Future<List<Attachment>> images() async => (await tester.runAsync(
          () => AttachmentRepository(db).getAttachments(AttachmentOwnerType.bill, h.billId),
        ))!;
    final before = await images();
    expect(before, hasLength(14));

    await tester.tap(find.byKey(const ValueKey('detail-remove-image-0')));
    await _settle(tester);
    expect((await images()).map((a) => a.id), isNot(contains(before.first.id)));
    await tester.tap(find.text('撤销'));
    await _settle(tester);
    expect((await images()).map((a) => a.id), before.map((a) => a.id), reason: '撤销后还在原来的位置');

    await tester.tap(find.byKey(const ValueKey('detail-add-image')));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('detail-image-gallery')));
    for (var i = 0; i < 20 && (await images()).length < 16; i++) {
      await _settle(tester);
    }
    expect(await images(), hasLength(16));
    expect((await images()).first.id, before.first.id, reason: '新图排在后面，封面不变');

    final note = find.byKey(const ValueKey('detail-edit-note'));
    await tester.scrollUntilVisible(note, 200, scrollable: find.byType(Scrollable).first);
    await tester.ensureVisible(note);
    await _settle(tester);
    await tester.tap(note);
    await _settle(tester);
    await tester.enterText(find.byKey(const ValueKey('detail-text-field')), '第一行\n第二行 ');
    await tester.tap(find.byKey(const ValueKey('detail-text-save')));
    await _settle(tester);
    final bill = (await tester.runAsync(() => BillRepository(db).getBill(h.billId)))!;
    expect(bill.note, '第一行\n第二行');
    expect(bill.merchant, '瑞幸咖啡（某某路店）', reason: '其他内容不变');
  });

  testWidgets('修改退款：带出原内容，没改直接关，改完保存；上限不把自己算进去', (tester) async {
    final h = await _pump(tester, width: 360);
    final db = h.container.read(appDatabaseProvider);
    Future<Refund> first() async =>
        (await tester.runAsync(() => db.select(db.refunds).get()))!.firstWhere((r) => r.reason.isNotEmpty);
    final before = await first();
    h.container.read(appRouterProvider).push(AppRoutes.billDetailPath(h.billId));
    await _settle(tester);
    Future<void> openEdit() async {
      final item = find.byKey(ValueKey('refund-item-${before.id}'));
      await tester.scrollUntilVisible(item, 200, scrollable: find.byType(Scrollable).first);
      await tester.tap(item);
      await _settle(tester);
      await tester.tap(find.text('修改这笔退款'));
      await _settle(tester);
      expect(find.byType(AddRefundPage), findsOneWidget);
    }

    await openEdit();
    final field = find.byKey(const ValueKey('refund-amount-field'));
    expect(find.text('修改退款'), findsOneWidget);
    expect(tester.widget<TextField>(field).controller!.text, '12.00');
    expect(find.text(before.reason), findsWidgets);
    await tester.tap(find.byTooltip('关闭'));
    await _settle(tester);
    expect(find.byType(AddRefundPage), findsNothing, reason: '没改动，直接关闭');

    // 1288 − 另一笔退款 8 − 报销 50 = 1230，自己原来的 12 不占额度。
    await openEdit();
    await tester.enterText(field, '1230.01');
    await tester.tap(find.text('保存'));
    await _settle(tester);
    expect(find.byType(AddRefundPage), findsOneWidget);
    expect((await first()).amount, 1200);
    await tester.enterText(field, '1230');
    await tester.tap(find.text('保存'));
    await _settle(tester);
    expect(find.byType(AddRefundPage), findsNothing);
    final after = await first();
    expect(after.id, before.id);
    expect(after.amount, 123000);
    expect(after.reason, before.reason);
    expect(after.occurredAt, before.occurredAt);
    expect(after.rev, before.rev + 1);
    expect((await tester.runAsync(() => db.select(db.refunds).get()))!.length, 2);
  });

  testWidgets('编辑账单时点图片看大图', (tester) async {
    final h = await _pump(tester, width: 360);
    h.container.read(appRouterProvider).push(AppRoutes.billEditPath(h.billId));
    await _settle(tester);
    final tile = find.byKey(const ValueKey('img-tile-view')).first;
    await tester.scrollUntilVisible(tile, 200, scrollable: find.byType(Scrollable).first);
    await tester.ensureVisible(tile);
    await _settle(tester);
    await tester.tap(tile);
    await _settle(tester);
    expect(find.byType(ImageViewerPage), findsOneWidget);
    await tester.binding.handlePopRoute();
    await _settle(tester);
    expect(find.byType(AddBillPage), findsOneWidget);
  });

  testWidgets('看大图：双击放大后锁住翻页，再双击还原', (tester) async {
    final h = await _pump(tester, width: 360);
    h.container.read(appRouterProvider).push(AppRoutes.billDetailPath(h.billId));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('carousel-0')));
    await _settle(tester);
    expect(find.byType(ImageViewerPage), findsOneWidget);
    PageView pageView() => tester.widget<PageView>(
          find.descendant(of: find.byType(ImageViewerPage), matching: find.byType(PageView)),
        );
    expect(pageView().physics, isNull);
    final center = tester.getCenter(find.byType(ImageViewerPage));
    await tester.tapAt(center);
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tapAt(center);
    await _settle(tester);
    expect(pageView().physics, isA<NeverScrollableScrollPhysics>());
    await tester.tapAt(center);
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tapAt(center);
    await _settle(tester);
    expect(pageView().physics, isNull);
  });
}
