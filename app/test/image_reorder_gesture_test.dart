import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:chengtuan_ledger/core/theme/app_themes.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/features/add_bill/widgets/image_order_grid.dart';
import 'package:chengtuan_ledger/features/image_order/image_order_sheet.dart';

/// 真实手势回归测试：在纵向滚动页面里长按拖动图片换位置。
/// 回归用例：模拟真实长按拖动，确认图片顺序可以调整（不只检查提示文字）。
void main() {
  late Directory tmp;
  late MediaStore store;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('reorder_test');
    store = MediaStore(tmp);
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  Future<List<String>> pumpGrid(WidgetTester tester) async {
    final order = [for (var i = 0; i < 10; i++) '/fake/img_$i.png'];
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(themeSpecById('cream-strawberry')),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => SingleChildScrollView(
              child: Column(
                children: [
                  const SizedBox(height: 300),
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: ImageReorderGrid(
                      images: [for (final p in order) DraftImage.picked(p)],
                      mediaStore: store,
                      onReorder: (from, to) => setState(() {
                        final item = order.removeAt(from);
                        order.insert(to.clamp(0, order.length), item);
                      }),
                      onRemove: (_) {},
                      onAdd: () {},
                    ),
                  ),
                  const SizedBox(height: 1200),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return order;
  }

  Finder tile(int n) => find.text('$n');

  Future<void> longPressDrag(
    WidgetTester tester,
    Offset from,
    Offset to, {
    Offset jitter = Offset.zero,
  }) async {
    final g = await tester.startGesture(from);
    // 手指按住时的自然抖动（真机上几乎不可能纹丝不动）。
    if (jitter != Offset.zero) {
      await tester.pump(const Duration(milliseconds: 60));
      await g.moveBy(jitter);
    }
    await tester.pump(const Duration(milliseconds: 600));
    for (var i = 1; i <= 10; i++) {
      await g.moveTo(Offset.lerp(from, to, i / 10)!);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await tester.pumpAndSettle();
  }

  testWidgets('长按第 1 张拖到第 4 张的位置，顺序改变', (tester) async {
    final order = await pumpGrid(tester);
    await longPressDrag(
      tester,
      tester.getCenter(tile(1)),
      tester.getCenter(tile(4)),
    );
    expect(order.first, '/fake/img_1.png');
    expect(order[3], '/fake/img_0.png');
  });

  testWidgets('按住时手指有轻微抖动（约 8px）也能拖动', (tester) async {
    final order = await pumpGrid(tester);
    await longPressDrag(
      tester,
      tester.getCenter(tile(1)),
      tester.getCenter(tile(4)),
      jitter: const Offset(3, 8),
    );
    expect(order[3], '/fake/img_0.png', reason: '轻微抖动不应让外层滚动抢走手势');
  });

  testWidgets('往前拖：第 6 张拖到第 2 张的位置', (tester) async {
    final order = await pumpGrid(tester);
    await longPressDrag(
      tester,
      tester.getCenter(tile(6)),
      tester.getCenter(tile(2)),
    );
    expect(order[1], '/fake/img_5.png');
    expect(order[0], '/fake/img_0.png');
  });

  testWidgets('调整顺序面板：按住把手直接拖（无需长按）把第 1 张拖到第 3 位', (tester) async {
    List<Object>? result;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(themeSpecById('cream-strawberry')),
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: TextButton(
                onPressed: () async => result = await showImageOrderSheet(
                  context,
                  images: [
                    for (var i = 0; i < 5; i++)
                      OrderableImage(id: 'a$i', file: null, seed: 's$i'),
                  ],
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    final handle = find.byKey(const ValueKey('order-handle-0'));
    final target = tester.getCenter(find.byKey(const ValueKey('order-handle-2')));
    final g = await tester.startGesture(tester.getCenter(handle));
    await tester.pump(const Duration(milliseconds: 50)); // 不等长按
    for (var i = 1; i <= 12; i++) {
      await g.moveTo(Offset.lerp(tester.getCenter(handle), target + const Offset(0, 20), i / 12)!);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('image-order-done')));
    await tester.pumpAndSettle();
    expect(result, ['a1', 'a2', 'a0', 'a3', 'a4']);
  });

  testWidgets('调整顺序面板：顺序没变点完成返回 null（不写库）', (tester) async {
    List<Object>? result = const ['sentinel'];
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(themeSpecById('cream-strawberry')),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async => result = await showImageOrderSheet(
                context,
                images: [OrderableImage(id: 1, file: null, seed: 'x'), OrderableImage(id: 2, file: null, seed: 'y')],
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('image-order-done')));
    await tester.pumpAndSettle();
    expect(result, isNull);
  });
}
