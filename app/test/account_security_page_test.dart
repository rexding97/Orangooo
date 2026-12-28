// 「密码和设备」页：登录的设备、修改密码、注销账号。
import 'package:chengtuan_ledger/core/router/app_router.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_contracts.dart';
import 'package:chengtuan_ledger/data/ledgers/ledger_providers.dart';
import 'package:chengtuan_ledger/features/ledgers/ledger_widgets.dart';
import 'package:chengtuan_ledger/features/settings/account_page.dart';
import 'package:chengtuan_ledger/features/settings/account_security_page.dart';
import 'package:chengtuan_ledger/sync/server_account.dart';
import 'package:chengtuan_ledger/sync/server_ledgers.dart';
import 'package:chengtuan_ledger/sync/sync_models.dart';
import 'package:chengtuan_ledger/sync/sync_providers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ledger_ui_fakes.dart';
import 'sync_test_helpers.dart';
import 'test_fonts.dart';

class _Ledgers extends ServerLedgers {
  _Ledgers(FakeLedgerManager manager, ServerAccount account)
    : super(manager: manager, remote: () => account.remote);
  List<LocalLedger> local = [];
  @override
  Future<List<LocalLedger>> following(ServerCredentials account) async => local;
}

void main() {
  setUpAll(loadTestFonts);

  late FakeSyncBackend server;
  late ServerAccount account;
  late _Ledgers ledgers;
  setUp(() {
    server = FakeSyncBackend();
    server.devices.addAll([
      const AccountDevice(id: 1, name: 'Xiaomi 17', current: true),
      AccountDevice(id: 2, name: '旧手机', lastSeen: DateTime(2026, 12, 1, 9, 5)),
    ]);
  });

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pumpAndSettle();
  }

  Future<void> open(
    WidgetTester tester, {
    Widget page = const AccountSecurityPage(),
    double textScale = 1,
    Size size = const Size(390, 1800),
  }) async {
    account = (await tester.runAsync(() => testAccount(FakeSyncApiFactory(server))))!;
    final manager = FakeLedgerManager([testLedger('a', '日常')]);
    ledgers = _Ledgers(manager, account);
    await pumpLedgerPage(
      tester,
      page,
      textScale: textScale,
      size: size,
      overrides: [
        serverAccountProvider.overrideWithValue(account),
        syncApiFactoryProvider.overrideWithValue(FakeSyncApiFactory(server)),
        ledgerManagerProvider.overrideWithValue(manager),
        serverLedgersProvider.overrideWithValue(ledgers),
      ],
    );
    await settle(tester);
  }

  bool enabled(WidgetTester tester, String k) => tester.widget<PageButton>(key(k)).onTap != null;

  Future<void> tap(WidgetTester tester, String k) async {
    await tester.ensureVisible(key(k));
    await tapKey(tester, k);
    await settle(tester);
  }

  testWidgets('账号页能进来', (tester) async {
    await open(tester, page: const AccountPage());
    await tap(tester, 'account-security');
    expect(find.text('→ ${AppRoutes.accountSecurity}'), findsOneWidget);
  });

  testWidgets('设备：这台不能退；退另一台要确认', (tester) async {
    await open(tester);
    expect(find.text('这台手机'), findsOneWidget);
    expect(find.textContaining('上次使用：12月1日'), findsOneWidget);
    expect(key('account-device-remove-1'), findsNothing);
    await tap(tester, 'account-device-remove-2');
    await tap(tester, 'confirm-cancel');
    expect(server.managed, isNot(contains('revoke 2')));
    await tap(tester, 'account-device-remove-2');
    await tap(tester, 'confirm-ok');
    expect(server.managed, contains('revoke 2'));
    expect(key('account-device-2'), findsNothing);
  });

  testWidgets('改密码：两遍不一样不发出去；服务器说不对就提示；成功后清空', (tester) async {
    await open(tester);
    expect(enabled(tester, 'password-save'), isFalse);
    await tester.enterText(key('password-old'), 'old');
    await tester.enterText(key('password-new'), 'new-pass-1');
    await tester.enterText(key('password-again'), 'new-pass-2');
    await tester.pump();
    await tap(tester, 'password-save');
    expect(find.text('两次输入的新密码不一样'), findsOneWidget);
    expect(server.managed, ['devices']);

    await tester.enterText(key('password-again'), 'new-pass-1');
    await tester.pump();
    server.manageError = const SyncException('wrong_password', statusCode: 403);
    await tap(tester, 'password-save');
    expect(find.text('当前密码不对'), findsOneWidget);
    server.manageError = const SyncException('password_too_short', statusCode: 400);
    await tap(tester, 'password-save');
    expect(find.textContaining('至少要 8 位'), findsOneWidget);
    server.manageError = null;
    await tap(tester, 'password-save');
    expect(server.managed, contains('password old new-pass-1'));
    expect(key('password-error'), findsNothing);
    expect(enabled(tester, 'password-save'), isFalse, reason: '填过的已经清空');
  });

  testWidgets('注销：本机还有跟着的账本就不让继续；处理完说清删什么、留什么，要密码和再确认', (tester) async {
    LedgerSummary book(String name, int members) => LedgerSummary(
      uuid: name,
      name: name,
      memberUuid: 'm',
      role: 'owner',
      memberCount: members,
      active: false,
    );
    server.ledgers.addAll([book('私房账', 1), book('一家人', 2)]);
    await open(tester);
    ledgers.local = [testLedger('s', '日常', mode: LedgerMode.server)];
    await tap(tester, 'delete-prepare');
    expect(tester.widget<NoticeBox>(key('delete-blocked')).text, contains('「日常」'));
    expect(key('delete-confirm'), findsNothing);

    ledgers.local = [];
    await tap(tester, 'delete-prepare');
    expect(tester.widget<BodyText>(key('delete-mine')).text, '会永久删除：「私房账」');
    expect(tester.widget<BodyText>(key('delete-shared')).text, contains('「一家人」'));
    expect(enabled(tester, 'delete-confirm'), isFalse);
    await tester.enterText(key('delete-password'), 'demo-pass');
    await tester.pump();
    await tap(tester, 'delete-confirm');
    expect(find.textContaining('历史备份按服务器的保留策略清除'), findsOneWidget);
    await tap(tester, 'confirm-cancel');
    expect(server.managed, ['devices']);

    // 停在这里时又冒出一本：重新拦下。
    ledgers.local = [testLedger('s', '新下载的', mode: LedgerMode.server)];
    await tap(tester, 'delete-confirm');
    await tap(tester, 'confirm-ok');
    expect(key('delete-blocked'), findsOneWidget);
    expect(server.managed, ['devices']);

    ledgers.local = [];
    await tap(tester, 'delete-prepare');
    await tap(tester, 'delete-confirm');
    await tap(tester, 'confirm-ok');
    expect(server.managed, ['devices', 'delete demo-pass']);
    expect(account.lastKnown, isNull);
  });

  testWidgets('老服务端：说明不支持，不当成登录过期', (tester) async {
    server.manageError = const SyncException('404 page not found', statusCode: 404);
    await open(tester);
    expect(find.textContaining('服务器版本太旧'), findsOneWidget);
    expect(account.signedIn, isTrue);
  });

  testWidgets('大字体小屏不溢出', (tester) async {
    await open(tester, textScale: 2, size: const Size(320, 568));
    await expectScrollsClean(tester);
  });
}
