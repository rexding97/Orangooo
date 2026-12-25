import 'package:chengtuan_ledger/startup_failed.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('账本打不开：说明账还在、不要卸载，能复制错误、能退出；小屏大字不溢出', (tester) async {
    tester.view.physicalSize = const Size(320 * 2, 640 * 2);
    tester.view.devicePixelRatio = 2;
    tester.platformDispatcher.textScaleFactorTestValue = 1.6;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    var exited = 0;
    await tester.pumpWidget(StartupFailedApp(error: 'SqliteException(13): database or disk is full', onExit: () => exited++));
    expect(tester.takeException(), isNull);
    expect(find.textContaining('不要卸载 App'), findsOneWidget);
    final exit = find.byKey(const ValueKey('startup-exit'));
    await tester.scrollUntilVisible(exit, 100);
    await tester.ensureVisible(exit);
    await tester.pump();
    await tester.tap(exit);
    expect(exited, 1);
    final copy = find.byKey(const ValueKey('startup-copy'));
    await tester.scrollUntilVisible(copy, 100);
    await tester.ensureVisible(copy);
    await tester.pump();
    await tester.tap(copy);
    await tester.pump();
    expect(copied, contains('disk is full'));
  });
}
