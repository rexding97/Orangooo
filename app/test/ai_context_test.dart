import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/ai/ai_context_builder.dart';
import 'package:chengtuan_ledger/ai/ai_preferences.dart';
import 'package:chengtuan_ledger/ai/ai_image_preparer.dart';
import 'package:chengtuan_ledger/ai/ai_time.dart';
import 'package:chengtuan_ledger/ai/brain/user_prompts.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/repositories/account_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/member_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('aiTargetSize：长边不超过 2400，不放大', () {
    expect(aiTargetSize(4800, 3000), (width: 2400, height: 1500));
    expect(aiTargetSize(3000, 4800), (width: 1500, height: 2400));
    expect(aiTargetSize(1080, 2400), (width: 1080, height: 2400));
    expect(aiTargetSize(1000, 800), (width: 1000, height: 800));
  });

  test('AI context：今天/成员/两级分类/两级标签/未停用账户；历史账单只带相似的几条', () async {
    final db = AppDatabase(NativeDatabase.memory(), deviceId: 'device-ai-ctx');
    addTearDown(db.close);
    await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    final ledger = (await db.select(db.ledgers).get()).first;
    final me = (await MemberRepository(db).getMembers()).firstWhere((m) => m.isDefault);

    final accountRepo = AccountRepository(db);
    final cash = (await accountRepo.getAccounts()).firstWhere((a) => a.name == '现金');
    await accountRepo.setArchived(cash.id, true);
    final creditId = await accountRepo.createAccount(
      ledgerId: ledger.id,
      name: '招行信用卡',
      kind: AccountKind.credit,
      note: '尾号 1234',
    );
    final accounts = await accountRepo.getAccounts();
    final wx = accounts.firstWhere((a) => a.name == '微信支付');

    final tagRepo = TagRepository(db);
    final tagParent = await tagRepo.createTag(ledgerId: ledger.id, name: '饮品');
    final tagChild = await tagRepo.createTag(
      ledgerId: ledger.id,
      name: '下午茶',
      parentId: tagParent,
    );

    final cats = await db.select(db.categories).get();
    final milkTea =
        cats.firstWhere((c) => c.name == '奶茶' && c.kind == CategoryKind.expense);
    final billRepo = BillRepository(db);
    final base = DateTime(2026, 12, 1, 8);
    for (var i = 0; i < 43; i++) {
      await billRepo.createBill(
        ledgerId: ledger.id,
        type: BillType.expense,
        amountCents: 1000 + i,
        categoryId: milkTea.id,
        accountId: wx.id,
        account: wx.name,
        occurredAt: base.add(Duration(minutes: i)),
        note: '备注$i',
        merchant: '商户$i',
        title: '标题$i',
        memberId: me.id,
        tagIds: [tagChild],
      );
    }
    // 更近但既没备注也没商户的账单不应进入 hints。
    await billRepo.createBill(
      ledgerId: ledger.id,
      type: BillType.expense,
      amountCents: 999,
      categoryId: milkTea.id,
      accountId: creditId,
      account: '招行信用卡',
      occurredAt: DateTime(2026, 12, 31, 12),
      memberId: me.id,
    );

    final ctx = await buildAiImportContext(
      db,
      privateWords: const [],
      now: DateTime(2026, 12, 19, 10, 30),
      myMemberUuid: me.uuid,
    );
    expect(ctx['today'], '2026-12-19');
    expect(ctx['timezone'], aiTimezoneName(DateTime(2026, 12, 19, 10, 30).timeZoneOffset));
    expect(ctx['me'], '我');
    expect(ctx['members'], ['我', '她']);

    final expenseCats = (ctx['expense_categories'] as List).cast<Map<String, dynamic>>();
    final food = expenseCats.firstWhere((c) => c['name'] == '餐饮');
    expect(food['children'], contains('奶茶'));
    final incomeCats = (ctx['income_categories'] as List).cast<Map<String, dynamic>>();
    final salary = incomeCats.firstWhere((c) => c['name'] == '工资');
    expect(salary['children'], contains('月薪'));

    final tags = (ctx['tags'] as List).cast<Map<String, dynamic>>();
    final drinks = tags.firstWhere((t) => t['name'] == '饮品');
    expect(drinks['children'], ['下午茶']);

    final accJson = (ctx['accounts'] as List).cast<Map<String, dynamic>>();
    final names = accJson.map((a) => a['name']).toSet();
    expect(names, containsAll(['微信支付', '招行信用卡', '支付宝', '银行卡']));
    expect(names, isNot(contains('现金')), reason: '已停用账户不进 context');
    final credit = accJson.firstWhere((a) => a['name'] == '招行信用卡');
    expect(credit['kind'], 'credit');
    expect(credit['note'], '尾号 1234');

    expect(ctx['hints'], isEmpty, reason: '不知道这次的内容就不带历史账单');

    Future<List<Map<String, dynamic>>> hintsFor(String text) async =>
        ((await buildAiImportContext(db, privateWords: const [], myMemberUuid: me.uuid, relevantTo: text))['hints'] as List)
            .cast<Map<String, dynamic>>();
    // OCR 把店名断开也能对上；不相干的账单一条都不带。
    final one = (await hintsFor('付款给 商户 42\n实付 23.50')).where((h) => h['title'] == '标题42').single;
    expect(one['note'], '商户42 备注42');
    expect(one['category'], '餐饮/奶茶');
    expect(one['tags'], ['下午茶']);
    expect(one['account'], '微信支付');
    expect(await hintsFor('滴滴出行 行程费'), isEmpty);
    for (var i = 0; i < 10; i++) {
      await billRepo.createBill(
        ledgerId: ledger.id,
        type: BillType.expense,
        amountCents: 100 + i,
        occurredAt: base.add(Duration(days: i)),
        merchant: '小岛CAFE手冲·甜品（一号店）',
        note: i == 9 ? '电话 13800138000 ${'长' * 300}' : '',
        memberId: me.id,
      );
    }
    final same = await hintsFor('小岛CAFE手冲甜品');
    expect(same.length, 8, reason: '同一家店也最多带 8 条');
    // 上下文里是原文，出口统一遮。
    final sent = buildRecognizePrompt({'hints': same}, ['小岛CAFE手冲甜品']);
    expect(sent, contains('〔手机号 尾号8000〕'));
    expect(sent, isNot(contains('13800138000')));
    expect((same.first['note'] as String).length, lessThanOrEqualTo(201));

    // 关掉「参考以前的账」后完全不带。
    final repo = AiPreferencesRepository(db);
    await repo.saveProfile(
      ledgerId: ledger.id,
      owner: '',
      data: const AiProfileData(memoryOn: false),
    );
    expect(await hintsFor('小岛CAFE手冲甜品'), isEmpty);
  });
}
