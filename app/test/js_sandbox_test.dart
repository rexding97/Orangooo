import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/ai/sandbox/js_runtime.dart';
import 'package:chengtuan_ledger/ai/sandbox/js_sandbox.dart';

void main() {
  // `js_cases.json` 的答案由 Node.js 跑出来，解释器要和它一致。
  final cases = (jsonDecode(File('test/fixtures/js_cases.json').readAsStringSync()) as List)
      .cast<Map<String, dynamic>>();
  for (final c in cases) {
    final code = c['code'] as String;
    test('和 Node.js 一致：$code', () {
      final js = JsRuntime();
      if (c.containsKey('threw')) {
        expect(() => js.run(code), throwsA(isA<JsThrow>()));
      } else {
        expect(js.toData(js.run(code)), c['want']);
      }
    });
  }

  test('没有文件、网络、定时器和系统能力', () async {
    final r = await runJsSandbox('''
      const names = ["require", "process", "fetch", "XMLHttpRequest", "WebSocket", "setTimeout", "import",
        "globalThis", "window", "eval", "Function", "constructor", "__proto__"];
      print(typeof require, typeof process, typeof fetch, typeof XMLHttpRequest, typeof setTimeout,
        typeof globalThis, typeof eval, typeof Function, typeof ({}).constructor, typeof "".constructor);
    ''');
    expect(r.error, isEmpty);
    expect(r.printed.trim().split(' ').toSet(), {'undefined'});
  });

  test('取回变量；出错时说清第几行，不取回', () async {
    final ok = await runJsSandbox(
      'draft = tables[0].rows.map((r) => ({ n: r[0], v: Number(r[1]) }));\nprint(draft.length, draft[0]);',
      globals: {
        'tables': [
          {'rows': [['a', '1.5'], ['b', '2']]},
        ],
        'draft': <Object?>[],
      },
      keep: ['draft'],
    );
    expect(ok.error, isEmpty);
    expect(ok.printed, '2 {"n":"a","v":1.5}\n');
    expect(ok.values['draft'], [{'n': 'a', 'v': 1.5}, {'n': 'b', 'v': 2}]);

    Future<String> error(String code) async => (await runJsSandbox(code, keep: ['draft'])).error;
    expect(await error('let a = 1;\nlet b = a.x.y;'), '第 2 行出错：TypeError: 读不到 undefined 的属性 y');
    expect(await error('const r = {};\n\nr.name.trim()'), contains('第 3 行出错'));
    expect(await error('foo(1)'), contains('变量 foo 没有定义'));
    expect(await error('let x = {;'), startsWith('第 1 行语法错误'));
    expect(await error('class A {}'), contains('不支持 class'));
    expect(await error('const a = 1; a = 2'), contains('const'));
    expect(await error('throw new Error("自己抛的")'), contains('自己抛的'));
  });

  test('死循环、无限递归、吃内存、卡死的正则都会停，程序自己拦不住', () async {
    const quick = Duration(milliseconds: 500);
    Future<String> error(String code) async => (await runJsSandbox(code, timeout: quick)).error;
    expect(await error('while (true) {}'), contains('死循环'));
    expect(await error('try { while (true) {} } catch (e) { print(1) }'), contains('死循环'));
    expect(await error('function f() { return f() } f()'), contains('太深'));
    expect(await error('let s = "x"; for (;;) s += s'), contains('已停止'));
    expect(await error('const a = []; for (;;) a.push([1,2,3])'), contains('已停止'));
    expect(await error('/(a+)+b/.test("a".repeat(60))'), contains('已停止'));
  });

  test('几千行的数据处理得过来', () async {
    final watch = Stopwatch()..start();
    final r = await runJsSandbox(
      '''
      const [head, ...body] = rows;
      const list = body.map((r) => Object.fromEntries(head.map((h, i) => [h, r[i]])));
      const by = {};
      for (const r of list) {
        const m = r["时间"].match(/(\\d+)-(\\d+)-(\\d+)/);
        const key = m[1] + "-" + m[2].padStart(2, "0");
        by[key] = (by[key] || 0) + Number(r["金额"].replace(/[¥,]/g, ""));
      }
      out = Object.entries(by).sort(([a], [b]) => a < b ? -1 : 1).map(([k, v]) => k + ":" + v.toFixed(2));
      ''',
      globals: {
        'rows': [
          ['时间', '金额', '商户'],
          for (var i = 0; i < 8000; i++) ['2026-${i % 12 + 1}-03', '¥1,000.25', '示例$i'],
        ],
        'out': null,
      },
      keep: ['out'],
    );
    expect(r.error, isEmpty);
    expect((r.values['out']! as List).length, 12);
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
  });
}
