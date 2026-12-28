import 'dart:async';

import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/core/widgets/candy_widgets.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/p2p/conflict_fields.dart';
import 'package:chengtuan_ledger/features/p2p/conflicts_page.dart';
import 'package:chengtuan_ledger/features/p2p/devices_page.dart';
import 'package:chengtuan_ledger/features/p2p/diagnostics_page.dart';
import 'package:chengtuan_ledger/features/p2p/invite_page.dart';
import 'package:chengtuan_ledger/features/p2p/join_page.dart';
import 'package:chengtuan_ledger/features/p2p/p2p_settings_page.dart';
import 'package:chengtuan_ledger/p2p/p2p_contracts.dart';
import 'package:material_ui/material_ui.dart';

import 'ledger_ui_fakes.dart';
import 'test_fonts.dart';

const _fullId = 'Zm9vYmFyYmF6cXV4Zm9vYmFyYmF6cXV4Zm9vYmFyMTI';

String _allText(WidgetTester tester) => [
  for (final t in tester.widgetList<RichText>(find.byType(RichText))) t.text.toPlainText(),
].join('\n');

void main() {
  setUpAll(loadTestFonts);

  final members = [testMember(1, 'm-me', '小明'), testMember(2, 'm-her', '小红')];

  testWidgets('不是直连账本：设备、添加设备都引导去同步方式', (tester) async {
    for (final page in const [DevicesPage(), InvitePage()]) {
      await pumpLedgerPage(tester, page);
      expect(find.text('这本账没有用设备直连'), findsOneWidget);
      await tapKey(tester, 'go-sync-mode');
      expect(find.text('→ /ledgers/mode'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('服务器账本也能看冲突记录，不要求设备直连', (tester) async {
    await pumpLedgerPage(
      tester,
      const ConflictsPage(),
      members: members,
      overrides: [conflictSourceProvider.overrideWithValue(FakeP2pLedger())],
    );
    expect(find.text('这本账没有用设备直连'), findsNothing);
    expect(find.text('没有冲突'), findsOneWidget);
  });

  group('设备', () {
    Future<FakeP2pLedger> open(WidgetTester tester, List<PeerDevice> devices) async {
      final service = FakeP2pLedger(devices: devices);
      await pumpLedgerPage(
        tester,
        const DevicesPage(),
        members: members,
        lastBackup: DateTime(2026, 12, 20, 9, 5),
        overrides: [p2pLedgerServiceProvider.overrideWithValue(service)],
      );
      return service;
    }

    testWidgets('显示是谁、在不在线、上次同步和错误；不显示设备编号', (tester) async {
      await open(tester, [
        testDevice(_fullId, '红米', member: 'm-her', online: true, last: DateTime(2026, 12, 23, 8, 30)),
        testDevice('p2', '', member: 'm-gone', error: P2pErrorCode.clockSkew),
        testDevice('self', '小米', self: true),
      ]);
      expect(find.text('在线'), findsOneWidget);
      expect(find.text('不在线'), findsOneWidget);
      expect(find.text('成员：小红'), findsOneWidget);
      expect(find.text('成员：我'), findsOneWidget);
      expect(find.text('未命名设备'), findsOneWidget);
      expect(find.textContaining('12月23日 周三 08:30'), findsOneWidget);
      expect(find.text(P2pErrorCode.clockSkew.text), findsOneWidget);
      expect(find.textContaining('上次完整备份：2026年12月20日'), findsOneWidget);
      expect(_allText(tester), isNot(contains(_fullId.substring(0, 8))));
      expect(
        tester.getTopLeft(find.text('小米')).dy,
        lessThan(tester.getTopLeft(find.text('红米')).dy),
        reason: '这台手机排第一',
      );
    });

    testWidgets('移除要确认并说明数据删不掉；进行中不能重复点；失败有说明', (tester) async {
      final service = await open(tester, [
        testDevice('self', '小米', self: true),
        testDevice('p1', '红米', member: 'm-her'),
      ]);
      expect(key('device-remove-self'), findsNothing);
      await tapKey(tester, 'device-remove-p1');
      expect(find.textContaining('已经有的账单和图片删不掉'), findsOneWidget);
      await tapKey(tester, 'confirm-cancel');
      expect(service.calls, isEmpty);

      service.error = const P2pException(P2pErrorCode.rateLimited, 'debug');
      await tapKey(tester, 'device-remove-p1');
      await tapKey(tester, 'confirm-ok');
      expect(find.text(P2pErrorCode.rateLimited.text), findsOneWidget);

      service
        ..error = null
        ..gate = Completer();
      await tapKey(tester, 'device-remove-p1');
      await tapKey(tester, 'confirm-ok');
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      await tapKey(tester, 'device-remove-p1');
      expect(key('confirm-ok'), findsNothing);
      service.gate!.complete();
      await settle(tester);
      expect(service.calls, ['remove p1', 'remove p1']);
      expect(find.text('还没有其他设备'), findsOneWidget);
    });

    testWidgets('改名；只有自己时提示添加', (tester) async {
      final service = await open(tester, [testDevice('self', '小米', self: true)]);
      expect(find.text('还没有其他设备'), findsOneWidget);
      await tapKey(tester, 'device-rename');
      await tester.enterText(key('name-field'), '小明的手机');
      await tester.pump();
      await tapKey(tester, 'name-ok');
      expect(service.calls, ['rename 小明的手机']);
      await tapKey(tester, 'device-add');
      expect(find.text('→ /p2p/invite'), findsOneWidget);
    });
  });

  group('添加设备', () {
    late FakeP2pLedger service;

    FakePairing pairing({Duration life = const Duration(minutes: 9)}) => FakePairing(
      const PairingStatus(PairingStep.waitingScan),
      qrText: 'mikanoo-secret-token',
      expiresAt: DateTime.now().add(life),
    );

    Future<void> open(WidgetTester tester, {double textScale = 1, Size size = const Size(390, 1600), String? theme}) async {
      service = FakeP2pLedger();
      await pumpLedgerPage(
        tester,
        const InvitePage(),
        members: members,
        textScale: textScale,
        size: size,
        themeId: theme ?? 'cream-strawberry',
        overrides: [p2pLedgerServiceProvider.overrideWithValue(service)],
      );
    }

    testWidgets('选已有成员 → 二维码 → 校验码 → 同意 → 传账本 → 完成', (tester) async {
      await open(tester);
      expect(key('invite-member-m-me'), findsNothing, reason: '自己用「另一台设备」');
      final session = pairing();
      service.sessions.add(session);
      service.gate = Completer();
      await tapKey(tester, 'invite-member-m-her');
      expect(find.text('正在生成二维码…'), findsOneWidget);
      service.gate!.complete();
      await settle(tester);
      expect((service.invited.single as InviteMember).memberUuid, 'm-her');
      expect(key('invite-qr'), findsOneWidget);
      expect(find.textContaining('失效，只能用一次'), findsOneWidget);
      expect(_allText(tester), isNot(contains('secret')), reason: '口令只在图里');

      session.emit(const PairingStatus(PairingStep.connecting, remoteName: '红米'));
      await tester.pump();
      expect(find.text('正在连接「红米」…'), findsOneWidget);
      session.emit(const PairingStatus(PairingStep.confirmCode, code: '042137', remoteName: '红米'));
      await tester.pump();
      expect(find.text('042 137'), findsOneWidget);
      expect(session.calls, isEmpty);
      await tapKey(tester, 'pairing-approve');
      expect(session.calls, ['approve']);
      session.emit(const PairingStatus(PairingStep.syncing, done: 5, total: 20));
      await tester.pump();
      expect(find.text('5 / 20'), findsOneWidget);
      session.emit(const PairingStatus(PairingStep.done, remoteName: '红米'));
      await tester.pump();
      expect(find.text('「红米」已加入'), findsOneWidget);
      await tapKey(tester, 'invite-done');
      expect(session.calls, ['approve'], reason: '完成后离开不会取消');
    });

    testWidgets('自己的设备和新成员；拒绝后回到开头', (tester) async {
      await open(tester);
      final first = pairing();
      final second = pairing();
      service.sessions.addAll([first, second]);
      await tapKey(tester, 'invite-mine');
      expect(service.invited.last, isA<InviteMyDevice>());
      await tapKey(tester, 'invite-cancel');
      expect(first.calls, ['cancel']);

      await tapKey(tester, 'invite-new');
      await tester.enterText(key('name-field'), '妈妈');
      await tester.pump();
      await tapKey(tester, 'name-ok');
      expect((service.invited.last as InviteNewMember).name, '妈妈');
      second.emit(const PairingStatus(PairingStep.confirmCode, code: '000001'));
      await tester.pump();
      await tapKey(tester, 'pairing-reject');
      expect(second.calls.first, 'reject');
      expect(second.calls, isNot(contains('approve')));
      expect(key('invite-mine'), findsOneWidget);
    });

    testWidgets('过期、配对失败、生成失败都能重新来；重新生成会作废旧码', (tester) async {
      await open(tester);
      final expired = pairing(life: const Duration(seconds: -1));
      final failed = pairing();
      service.sessions.addAll([expired, failed]);
      await tapKey(tester, 'invite-mine');
      expect(find.textContaining('二维码已过期'), findsOneWidget);
      expect(key('invite-qr'), findsNothing);
      await tapKey(tester, 'invite-retry');
      expect(expired.calls, ['cancel']);
      expect(key('invite-qr'), findsOneWidget);
      failed.emit(const PairingStatus(PairingStep.failed, error: P2pErrorCode.directUnavailable));
      await tester.pump();
      expect(find.text(P2pErrorCode.directUnavailable.text), findsOneWidget);
      service.error = StateError('ws://10.0.0.1');
      await tapKey(tester, 'invite-retry');
      expect(find.text('没能生成二维码，请重试。'), findsOneWidget);
      expect(failed.calls, isEmpty, reason: '已经结束的不用再取消');
    });

    testWidgets('还没同意就离开页面：取消；已经在传：继续', (tester) async {
      for (final (step, expected) in [
        (PairingStep.confirmCode, ['cancel']),
        (PairingStep.syncing, <String>[]),
      ]) {
        await open(tester);
        final session = pairing();
        service.sessions.add(session);
        await tapKey(tester, 'invite-mine');
        session.emit(PairingStatus(step, code: '123456'));
        await tester.pumpWidget(const SizedBox());
        expect(session.calls, expected);
      }
    });

    testWidgets('深色 + 大字体 + 小屏：校验码保持一行，二维码白底', (tester) async {
      await open(tester, textScale: 2, size: const Size(320, 568), theme: 'starlight-cocoa');
      final session = pairing();
      service.sessions.add(session);
      await tapKey(tester, 'invite-mine');
      expect(key('invite-qr'), findsOneWidget);
      expect(tester.takeException(), isNull);
      session.emit(const PairingStatus(PairingStep.confirmCode, code: '123456', remoteName: '名字很长很长的一台手机'));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(tester.getRect(key('pairing-code')).width, lessThan(320));
      expect(tester.getRect(key('pairing-code')).height, lessThan(100));
    });
  });

  group('扫码加入', () {
    late FakeNode node;
    late ValueChanged<String> scan;
    late FakeLedgerManager manager;

    Future<void> open(WidgetTester tester, {ScanProblem? problem}) async {
      node = FakeNode();
      manager = FakeLedgerManager([testLedger('a', '日常')]);
      await pumpLedgerPage(
        tester,
        const JoinPage(),
        overrides: [
          p2pNodeServiceProvider.overrideWithValue(node),
          ledgerManagerProvider.overrideWithValue(manager),
          qrScannerBuilderProvider.overrideWithValue(({required onCode, required onProblem}) {
            scan = onCode;
            return problem == null ? const Text('取景框') : onProblem(problem);
          }),
        ],
      );
    }

    testWidgets('没有相机权限、相机打不开时说明怎么办', (tester) async {
      await open(tester, problem: ScanProblem.noPermission);
      expect(find.text('没有相机权限'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await open(tester, problem: ScanProblem.unavailable);
      expect(find.text('相机打不开'), findsOneWidget);
    });

    testWidgets('不是配对码：提示一次，同一个码不反复处理，换一个继续', (tester) async {
      await open(tester);
      node.error = const FormatException('raw detail');
      scan('https://example.com');
      await settle(tester);
      scan('https://example.com');
      await settle(tester);
      expect(node.calls, ['join https://example.com']);
      expect(find.textContaining('不是橙团记账的配对二维码'), findsOneWidget);
      expect(find.textContaining('raw detail'), findsNothing);
      expect(find.text('取景框'), findsOneWidget);
    });

    testWidgets('扫码 → 核对数字（没有同意按钮）→ 传账本 → 打开', (tester) async {
      await open(tester);
      final session = FakePairing(const PairingStatus(PairingStep.connecting), joinedLedgerId: 'joined');
      node.sessions.add(session);
      scan('good');
      scan('good');
      await settle(tester);
      expect(node.calls, ['join good'], reason: '同一帧连续识别只算一次');
      expect(find.text('正在连接对方…'), findsOneWidget);
      session.emit(const PairingStatus(PairingStep.confirmCode, code: '654321', remoteName: '小米'));
      await tester.pump();
      expect(find.text('654 321'), findsOneWidget);
      expect(key('pairing-approve'), findsNothing);
      session.emit(const PairingStatus(PairingStep.syncing, done: 1, total: 3));
      await tester.pump();
      expect(find.textContaining('传完之前不能在这本账里记账'), findsOneWidget);
      session.emit(const PairingStatus(PairingStep.done));
      await tester.pump();
      expect(manager.calls, isEmpty, reason: '不自动切走');
      await tapKey(tester, 'join-open');
      expect(manager.calls, ['activate joined']);
      expect(find.text('→ /'), findsOneWidget);
    });

    testWidgets('加入失败、对方拒绝：说明原因并能重扫', (tester) async {
      await open(tester);
      node.error = const P2pException(P2pErrorCode.inviteUsed);
      scan('used');
      await settle(tester);
      expect(find.text(P2pErrorCode.inviteUsed.text), findsOneWidget);
      await tapKey(tester, 'join-retry');
      node.error = null;
      final session = FakePairing(const PairingStatus(PairingStep.connecting));
      node.sessions.add(session);
      scan('again');
      await settle(tester);
      session.emit(const PairingStatus(PairingStep.failed, error: P2pErrorCode.codeRejected));
      await tester.pump();
      expect(find.text(P2pErrorCode.codeRejected.text), findsOneWidget);
    });

    testWidgets('有更具体的原因时显示它，不显示笼统的', (tester) async {
      await open(tester);
      const reason = '本机这本账里还有演示数据，请先清空。';
      final session = FakePairing(const PairingStatus(PairingStep.connecting));
      node.sessions.add(session);
      scan('one');
      await settle(tester);
      session.emit(const PairingStatus(PairingStep.failed, error: P2pErrorCode.localPrepare, message: reason));
      await tester.pump();
      expect(find.text(reason), findsOneWidget);
      expect(find.text(P2pErrorCode.localPrepare.text), findsNothing);
      await tapKey(tester, 'join-retry');
      node.error = const P2pException(P2pErrorCode.localPrepare, null, reason);
      scan('two');
      await settle(tester);
      expect(find.text(reason), findsOneWidget);
    });
  });

  group('冲突记录', () {
    ConflictEntry conflict(
      int id, {
      ConflictState state = ConflictState.fresh,
      bool deleted = false,
      Map<String, dynamic>? kept,
    }) => ConflictEntry(
      id: id,
      table: 'bills',
      rowUuid: _fullId,
      lost: const {
        'title': '多肉葡萄',
        'amount': 2350,
        'note': '少糖',
        'member_uuid': 'm-her',
        'category_uuid': 'unknown-uuid',
        'sort': 1,
      },
      kept: kept ??
          const {
            'title': '多肉葡萄',
            'amount': 2500,
            'note': '',
            'member_uuid': 'm-me',
            'category_uuid': 'unknown-uuid',
            'sort': 9,
          },
      lostDeviceName: '红米',
      createdAt: DateTime(2026, 12, 23, 10),
      state: state,
      keptDeleted: deleted,
    );

    Future<FakeP2pLedger> open(WidgetTester tester, List<ConflictEntry> conflicts) async {
      final service = FakeP2pLedger(conflicts: conflicts);
      await pumpLedgerPage(
        tester,
        const ConflictsPage(),
        members: members,
        overrides: [p2pLedgerServiceProvider.overrideWithValue(service)],
      );
      return service;
    }

    testWidgets('没有冲突', (tester) async {
      final service = await open(tester, []);
      expect(find.text('没有冲突'), findsOneWidget);
      expect(service.calls, isEmpty);
    });

    testWidgets('只列不同的地方，编号换成名字；打开后标为看过但「新」还在', (tester) async {
      final service = await open(tester, [conflict(1)]);
      await tester.pump();
      expect(service.calls, ['seen']);
      expect(find.text('新'), findsOneWidget);
      expect(find.text('账单 · 多肉葡萄 · ¥23.50'), findsOneWidget);
      final text = _allText(tester);
      expect(text, contains('被盖掉的：¥23.50'));
      expect(text, contains('现在的：¥25.00'));
      expect(text, contains('被盖掉的：小红'));
      expect(text, isNot(contains('unknown-uuid')));
      expect(text, isNot(contains('标题')), reason: '一样的不列');
    });

    testWidgets('用这一版要确认；失败有说明；换回过的不再显示按钮', (tester) async {
      final service = await open(tester, [conflict(1), conflict(2, state: ConflictState.restored)]);
      expect(key('conflict-restore-2'), findsNothing);
      expect(find.text('已换回'), findsOneWidget);
      await tapKey(tester, 'conflict-restore-1');
      expect(find.textContaining('同步到其他设备'), findsOneWidget);
      await tapKey(tester, 'confirm-cancel');
      expect(service.calls, ['seen']);
      service.error = StateError('x');
      await tapKey(tester, 'conflict-restore-1');
      await tapKey(tester, 'confirm-ok');
      expect(find.text('没有成功，请重试。'), findsOneWidget);
      service.error = null;
      await tapKey(tester, 'conflict-restore-1');
      await tapKey(tester, 'confirm-ok');
      expect(service.calls.last, 'restore 1');
    });

    testWidgets('被删除的：列出原内容，可以恢复', (tester) async {
      final service = await open(tester, [conflict(3, deleted: true, kept: const {})]);
      expect(find.text('已被删除'), findsOneWidget);
      expect(_allText(tester), contains('备注：少糖'));
      await tapKey(tester, 'conflict-restore-3');
      expect(find.text('恢复这条记录？'), findsOneWidget);
      await tapKey(tester, 'confirm-ok');
      expect(service.calls.last, 'restore 3');
    });

    test('只有内部字段不同、时间和枚举的显示', () {
      ConflictEntry entry(Map<String, dynamic> lost, Map<String, dynamic> kept) => ConflictEntry(
        id: 1,
        table: 'recurring_rules',
        rowUuid: 'u',
        lost: lost,
        kept: kept,
        lostDeviceName: '',
        createdAt: DateTime(2026),
        state: ConflictState.seen,
      );
      expect(conflictFields(entry({'sort': 1}, {'sort': 2}), (_) => null).onlyHidden, isTrue);
      final fields = conflictFields(
        entry(
          {'frequency': 'weekly', 'enabled': true, 'end_date': null, 'category_uuid': 'x'},
          {'frequency': 'monthly', 'enabled': false, 'end_date': '2026-12-31T12:00:00.000Z', 'category_uuid': 'y'},
        ),
        (uuid) => uuid == 'x' ? '餐饮' : null,
      ).fields;
      expect({for (final f in fields) f.label: (f.lost, f.kept)}, {
        '分类': ('餐饮', '已删除的内容'),
        '重复': ('每周', '每月'),
        '结束日期': ('（空）', '2026年12月31日'),
        '启用': ('是', '否'),
      });
    });
  });

  group('直连与后台设置', () {
    Future<void> open(WidgetTester tester, FakeNode node, {double textScale = 1, Size size = const Size(390, 1800)}) =>
        pumpLedgerPage(
          tester,
          const P2pSettingsPage(),
          textScale: textScale,
          size: size,
          overrides: [p2pNodeServiceProvider.overrideWithValue(node)],
        );

    testWidgets('填地址：校验、保存、连接状态；清空要确认；口令不明文显示', (tester) async {
      final node = FakeNode();
      await open(tester, node);
      expect(find.textContaining('还没填地址'), findsOneWidget);
      await tester.enterText(key('signal-url'), 'example.com');
      await tapKey(tester, 'signal-save');
      expect(find.textContaining('地址不对'), findsOneWidget);
      expect(node.calls, isEmpty);

      await tester.enterText(key('signal-url'), ' https://signal.test ');
      await tester.enterText(key('signal-key'), 'top-secret');
      expect(
        tester.widget<TextField>(find.descendant(of: key('signal-key'), matching: find.byType(TextField))).obscureText,
        isTrue,
      );
      await tapKey(tester, 'signal-save');
      expect((node.settings.signalUrl, node.settings.signalAccessKey), ('https://signal.test', 'top-secret'));
      expect(node.settings.keepAlive, isTrue, reason: '其他设置不变');
      expect(find.text(P2pErrorCode.signalUnavailable.text), findsOneWidget);
      node
        ..signalConnected = true
        ..notifyListeners();
      await tester.pump();
      expect(find.text('已连上发现服务'), findsOneWidget);

      await tester.enterText(key('signal-url'), '');
      await tapKey(tester, 'signal-save');
      expect(find.textContaining('连同一个 Wi-Fi 时才能同步'), findsOneWidget);
      await tapKey(tester, 'confirm-cancel');
      expect(node.settings.signalUrl, 'https://signal.test');
    });

    testWidgets('关后台要确认，关了以后开机启动不可用；权限按钮', (tester) async {
      final node = FakeNode();
      await open(tester, node);
      Future<void> toggle(String id) async {
        await tester.tap(find.descendant(of: key(id), matching: find.byType(CandySwitch)));
        await settle(tester);
      }

      await tapKey(tester, 'allow-notification');
      expect(find.text('已允许通知'), findsOneWidget);
      await tapKey(tester, 'battery-settings');
      expect(node.calls, ['notification', 'battery']);

      await toggle('keep-alive');
      expect(find.textContaining('只有打开 App 时才会同步'), findsOneWidget);
      await tapKey(tester, 'confirm-cancel');
      expect(node.settings.keepAlive, isTrue);
      await toggle('keep-alive');
      await tapKey(tester, 'confirm-ok');
      expect(node.settings.keepAlive, isFalse);
      final updates = node.calls.length;
      await toggle('start-on-boot');
      expect(node.calls.length, updates);
      await toggle('originals-wifi');
      expect(node.settings.originalsOnWifi, isFalse);
      expect(find.textContaining('原图就找不回来'), findsOneWidget);
    });

    testWidgets('安装包自带发现服务：不用填就连着，地址和口令都不显示；可以改用自己的、换回去、停用', (tester) async {
      const builtIn = 'https://built-in.test';
      final node = FakeNode(
        settings: const P2pSettings(signalUrl: builtIn, signalAccessKey: 'hidden', builtInSignal: true),
        builtInSignalUrl: builtIn,
        signalConnected: true,
      );
      await open(tester, node);
      expect(find.text('已连上作者的发现服务'), findsOneWidget);
      expect(find.textContaining('作者提供了一个'), findsOneWidget);
      expect(find.textContaining('built-in.test'), findsNothing);
      expect(find.text('hidden'), findsNothing);
      expect(key('signal-url'), findsNothing);
      expect(key('signal-key'), findsNothing);
      expect(find.textContaining('作者自费'), findsOneWidget);
      expect(key('signal-donate'), findsOneWidget);
      expect(key('signal-contact'), findsOneWidget);
      expect(find.textContaining('主要供试用'), findsOneWidget);
      expect(key('signal-use-built-in'), findsNothing);

      node
        ..running = false
        ..notifyListeners();
      await tester.pump();
      expect(find.textContaining('还没有设备直连的账本'), findsOneWidget);

      // 改用自己的：输入框是空的，不会把自带的地址带出来。
      await tapKey(tester, 'signal-custom');
      expect(find.textContaining('built-in.test'), findsNothing);
      expect(find.textContaining('现在还在用作者的发现服务'), findsOneWidget);
      await tester.enterText(key('signal-url'), 'https://mine.test');
      await tapKey(tester, 'signal-save');
      expect(node.settings.signalUrl, 'https://mine.test');

      await tapKey(tester, 'signal-use-built-in');
      expect((node.settings.signalUrl, node.settings.signalAccessKey), (builtIn, ''));
      expect(find.text('已换回作者的发现服务'), findsOneWidget);

      node.settings = const P2pSettings(signalUrl: builtIn, signalAccessKey: 'hidden', builtInSignal: true);
      node.notifyListeners();
      await tester.pump();
      expect(key('signal-url'), findsNothing);
      await tapKey(tester, 'signal-disable');
      await tester.tap(find.text('停用').last);
      await tester.pumpAndSettle();
      expect(node.settings.signalUrl, isEmpty);
    });

    testWidgets('保存失败有说明；大字体小屏不溢出', (tester) async {
      final node = FakeNode()..error = StateError('raw');
      await open(tester, node, textScale: 2, size: const Size(320, 568));
      await tester.scrollUntilVisible(key('signal-save'), 150, scrollable: find.byType(Scrollable).first);
      await tapKey(tester, 'signal-save');
      expect(find.text('保存失败，请重试。'), findsOneWidget);
      for (var i = 0; i < 6; i++) {
        await tester.drag(find.byType(ListView), const Offset(0, -400));
        await tester.pump();
      }
      expect(tester.takeException(), isNull);
    });
  });

  group('连接诊断', () {
    Future<void> open(WidgetTester tester, List<Override> overrides) =>
        pumpLedgerPage(tester, const DiagnosticsPage(), overrides: overrides);

    testWidgets('手机状态、没有记录、不是直连账本', (tester) async {
      await open(tester, [p2pNodeServiceProvider.overrideWithValue(FakeNode())]);
      expect(find.textContaining('没填发现服务地址'), findsOneWidget);
      expect(find.text('这本账没有用设备直连'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await open(tester, [
        p2pNodeServiceProvider.overrideWithValue(
          FakeNode(
            settings: const P2pSettings(signalUrl: 'https://s.test'),
            signalConnected: true,
            notificationAllowed: true,
            batteryUnrestricted: true,
          ),
        ),
        p2pLedgerServiceProvider.overrideWithValue(FakeP2pLedger()),
      ]);
      expect(find.text('已连上发现服务'), findsOneWidget);
      expect(find.text('还没有连接记录'), findsOneWidget);
      expect(_allText(tester), isNot(contains('s.test')));
    });

    testWidgets('最近的连接：新的在前，成功、失败、原因不明都说清楚', (tester) async {
      ConnectAttempt attempt(int hour, String name, {PathKind? path, P2pErrorCode? error, bool lan = false}) =>
          ConnectAttempt(
            at: DateTime(2026, 12, 23, hour),
            peerName: name,
            viaLan: lan,
            elapsed: const Duration(milliseconds: 1840),
            path: path,
            error: error,
          );
      await open(tester, [
        p2pNodeServiceProvider.overrideWithValue(FakeNode()),
        p2pLedgerServiceProvider.overrideWithValue(
          FakeP2pLedger(
            attempts: [
              attempt(8, '早', path: PathKind.host, lan: true),
              attempt(11, '晚', error: P2pErrorCode.directUnavailable),
              attempt(9, '跨网', path: PathKind.srflx),
              attempt(10, '不明'),
            ],
          ),
        ),
      ]);
      expect(find.text('连上了，两台手机在同一个网络'), findsOneWidget);
      expect(find.text('连上了，跨网络直接连接'), findsOneWidget);
      expect(find.text(P2pErrorCode.directUnavailable.text), findsOneWidget);
      expect(find.text('没有连上，请稍后再试。'), findsOneWidget);
      expect(find.textContaining('用时 1.8 秒'), findsNWidgets(4));
      expect(tester.getTopLeft(find.text('晚')).dy, lessThan(tester.getTopLeft(find.text('早')).dy));
    });
  });

  group('深色、大字体、小屏不溢出', () {
    const longName = '一个名字特别特别特别长的手机';

    Future<void> open(WidgetTester tester, Widget page, List<Override> overrides) => pumpLedgerPage(
      tester,
      page,
      members: [testMember(1, 'm-me', '小明'), testMember(2, 'm-her', '一个名字特别特别长的成员')],
      lastBackup: DateTime(2026, 12, 20, 9, 5),
      themeId: 'starlight-cocoa',
      textScale: 2,
      size: const Size(320, 568),
      overrides: overrides,
    );

    testWidgets('设备', (tester) async {
      await open(tester, const DevicesPage(), [
        p2pLedgerServiceProvider.overrideWithValue(
          FakeP2pLedger(
            devices: [
              testDevice('self', longName, self: true),
              testDevice('b', longName, member: 'm-her', online: true, last: DateTime(2026, 12, 23, 8, 30)),
              testDevice('c', longName, member: 'm-gone', error: P2pErrorCode.directUnavailable),
            ],
          ),
        ),
      ]);
      await expectScrollsClean(tester);
      expect(find.byType(Scrollable), findsWidgets);
    });

    testWidgets('扫码加入：扫码、核对数字、传账本、失败', (tester) async {
      final node = FakeNode();
      late ValueChanged<String> scan;
      await open(tester, const JoinPage(), [
        p2pNodeServiceProvider.overrideWithValue(node),
        ledgerManagerProvider.overrideWithValue(FakeLedgerManager([testLedger('a', '日常')])),
        qrScannerBuilderProvider.overrideWithValue(({required onCode, required onProblem}) {
          scan = onCode;
          return const Text('取景框');
        }),
      ]);
      await expectScrollsClean(tester);
      final session = FakePairing(const PairingStatus(PairingStep.connecting), joinedLedgerId: 'joined');
      node.sessions.add(session);
      scan('good');
      await settle(tester);
      for (final status in const [
        PairingStatus(PairingStep.confirmCode, code: '654321', remoteName: longName),
        PairingStatus(PairingStep.syncing, done: 12345, total: 67890),
        PairingStatus(PairingStep.done),
        PairingStatus(PairingStep.failed, error: P2pErrorCode.directUnavailable),
      ]) {
        session.emit(status);
        await tester.pump();
        await expectScrollsClean(tester);
      }
    });

    testWidgets('冲突记录', (tester) async {
      ConflictEntry entry(int id, {bool deleted = false}) => ConflictEntry(
        id: id,
        table: 'bills',
        rowUuid: 'u$id',
        lost: const {'title': '标题特别特别特别特别长的一笔账', 'amount': 123456789, 'note': '备注也很长很长很长很长', 'member_uuid': 'm-her'},
        kept: deleted ? const {} : const {'title': '另一个标题', 'amount': 2500, 'note': '', 'member_uuid': 'm-me'},
        lostDeviceName: longName,
        createdAt: DateTime(2026, 12, 23, 10),
        state: ConflictState.fresh,
        keptDeleted: deleted,
      );
      await open(tester, const ConflictsPage(), [
        p2pLedgerServiceProvider.overrideWithValue(
          FakeP2pLedger(conflicts: [entry(1), entry(2, deleted: true)]),
        ),
      ]);
      await expectScrollsClean(tester);
    });

    testWidgets('连接诊断', (tester) async {
      await open(tester, const DiagnosticsPage(), [
        p2pNodeServiceProvider.overrideWithValue(FakeNode()),
        p2pLedgerServiceProvider.overrideWithValue(
          FakeP2pLedger(
            attempts: [
              for (final error in [null, P2pErrorCode.directUnavailable])
                ConnectAttempt(
                  at: DateTime(2026, 12, 23, 8),
                  peerName: longName,
                  viaLan: false,
                  elapsed: const Duration(milliseconds: 12840),
                  path: error == null ? PathKind.srflx : null,
                  error: error,
                ),
            ],
          ),
        ),
      ]);
      await expectScrollsClean(tester);
    });

    testWidgets('直连与后台设置', (tester) async {
      await open(tester, const P2pSettingsPage(), [
        p2pNodeServiceProvider.overrideWithValue(
          FakeNode(settings: const P2pSettings(signalUrl: 'https://a-very-long-host-name.example.test')),
        ),
      ]);
      await expectScrollsClean(tester);
    });
  });

  test('地址校验', () {
    for (final ok in ['', 'https://a.test', 'wss://a.test/x', 'http://localhost:50011']) {
      expect(signalUrlProblem(ok), isNull, reason: ok);
    }
    for (final bad in ['a.test', 'ftp://a.test', 'https://', '随便写的']) {
      expect(signalUrlProblem(bad), isNotNull, reason: bad);
    }
  });
}
