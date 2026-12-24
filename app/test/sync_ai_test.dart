import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/ai/ai_preferences.dart';
import 'package:chengtuan_ledger/sync/sync_service.dart';

import 'sync_test_helpers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('同步 v10：AI 偏好/规则/记忆 A→服务端→B，个人与共用作用域按 owner 过滤', () async {
    final backend = FakeSyncBackend();
    TestDevice? cleanupA;
    TestDevice? cleanupB;
    try {
      final a = await createTestDevice(backend, 'A');
      cleanupA = a;
      await a.service.login(
        serverUrl: 'https://ledger.test',
        username: 'demo',
        password: 'demo-pass',
      );
      final ledger = (await a.db.select(a.db.ledgers).get()).first;
      final repoA = AiPreferencesRepository(a.db);
      await repoA.ensureProfile(ledgerId: ledger.id, owner: 'demo');
      final profile = await repoA.saveProfile(
        ledgerId: ledger.id,
        owner: 'demo',
        data: const AiProfileData(level: 'detailed'),
      );
      final personal = await repoA.saveRule(
        ledgerId: ledger.id,
        owner: 'demo',
        data: const AiRuleData(
          text: '奶茶归到餐饮/奶茶',
          kind: 'classify',
          keywords: ['奶茶'],
          category: '餐饮/奶茶',
        ),
      );
      final shared = await repoA.saveRule(
        ledgerId: ledger.id,
        owner: 'demo',
        data: const AiRuleData(
          text: '下午茶加标签',
          kind: 'defaults',
          keywords: ['奶茶'],
          tags: ['下午茶'],
          scopeType: 'ledger',
        ),
      );
      await repoA.learnFromSavedBill(
        ledgerId: ledger.id,
        owner: 'demo',
        merchant: '喜茶',
        title: '多肉葡萄',
        note: '多肉葡萄',
        categoryPath: '餐饮/奶茶',
        accountName: '微信支付',
        tagNames: ['下午茶'],
      );

      await a.service.syncNow();
      expect(a.service.state, SyncState.idle);
      expect(a.service.pendingCount, 0);

      final srvProfile =
          backend.recordsForTable('ai_profiles').where((r) => !r.isDeleted).single;
      expect(srvProfile.data['owner_username'], 'demo');
      expect(srvProfile.data['level'], 'detailed');
      expect(srvProfile.data['ledger_uuid'], 'ledger-home');

      final srvRules = backend.recordsForTable('ai_rules').where((r) => !r.isDeleted).toList();
      expect(srvRules.length, 2);
      final srvPersonal = srvRules.firstWhere((r) => r.uuid == personal.uuid);
      expect(srvPersonal.data['owner_username'], 'demo');
      expect(srvPersonal.data['scope_type'], 'personal');
      expect(srvPersonal.data['text'], '奶茶归到餐饮/奶茶');
      expect(srvPersonal.data['match_json'], contains('奶茶'));
      expect(srvPersonal.data['actions_json'], contains('餐饮/奶茶'));
      final srvShared = srvRules.firstWhere((r) => r.uuid == shared.uuid);
      expect(srvShared.data['owner_username'], '');
      expect(srvShared.data['scope_type'], 'ledger');

      final srvMemories =
          backend.recordsForTable('ai_memories').where((r) => !r.isDeleted).single;
      expect(srvMemories.data['owner_username'], 'demo');
      expect(srvMemories.data['merchant_key'], '喜茶');
      expect(srvMemories.data['value_json'], contains('餐饮/奶茶'));
      expect(srvMemories.data['hit_count'], 1);
      final profileUuid = profile.uuid;
      expect(srvProfile.uuid, profileUuid);

      // ---- B 首次登录：共享规则生效，A 的个人规则/偏好/记忆不进入 B 的生效列表 ----
      final b = await createTestDevice(backend, 'B');
      cleanupB = b;
      await b.service.login(
        serverUrl: 'https://ledger.test',
        username: 'xiaotuan',
        password: 'tt-pass',
      );
      expect(b.service.state, SyncState.idle);
      final ledgerB = (await b.db.select(b.db.ledgers).get()).first;
      final repoB = AiPreferencesRepository(b.db);
      final bProfile = await repoB.readProfile(ledgerId: ledgerB.id, owner: 'xiaotuan');
      expect(bProfile.level, 'standard');
      final bRules = await repoB.listRules(ledgerId: ledgerB.id, owner: 'xiaotuan');
      expect(bRules.map((r) => r.uuid), [shared.uuid]);
      expect(bRules.single.ownerUsername, '');
      expect(await repoB.listMemories(ledgerId: ledgerB.id, owner: 'xiaotuan'), isEmpty);
      // 原始同步记录确实到达了 B（只是按 owner 过滤不生效）。
      final rawRules = await b.db.select(b.db.aiRules).get();
      expect(rawRules.length, 2);

      // B 修改共用规则 → 同步回 A。
      final sharedB = bRules.single;
      await repoB.saveRule(
        ledgerId: ledgerB.id,
        owner: 'xiaotuan',
        data: sharedB.copyWith(tags: ['下午茶', '奶茶']),
      );
      await b.service.syncNow();
      expect(b.service.state, SyncState.idle);
      await a.service.syncNow();
      expect(a.service.state, SyncState.idle);
      final sharedA = (await repoA.listRules(ledgerId: ledger.id, owner: 'demo'))
          .firstWhere((r) => r.uuid == shared.uuid);
      expect(sharedA.tags, ['下午茶', '奶茶']);
      expect(sharedA.version, 2);
    } finally {
      await cleanupB?.dispose();
      await cleanupA?.dispose();
    }
  });
}
