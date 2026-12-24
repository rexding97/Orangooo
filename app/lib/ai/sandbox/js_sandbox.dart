import 'dart:async';
import 'dart:isolate';

import 'js_runtime.dart';
import 'js_syntax.dart';

/// 一次运行的结果。
class JsRunResult {
  const JsRunResult({this.printed = '', this.values = const {}, this.error = ''});

  /// 程序 print 出来的内容。
  final String printed;

  /// 运行后要留下的变量，普通数据（Map / List / String / num / bool / null）。
  final Map<String, Object?> values;

  /// 出错的原因（带行号），会原样告诉 AI；为空表示成功。
  final String error;
}

/// 在后台线程的隔离环境里跑一段 JavaScript。
///
/// 程序只看得到 [globals] 和 [natives]，结束后取回 [keep] 里的变量。出错时变量不取回，
/// 原来的数据不受影响。
Future<JsRunResult> runJsSandbox(
  String code, {
  Map<String, Object?> globals = const {},
  Map<String, JsNative> natives = const {},
  List<String> keep = const [],
  Duration timeout = const Duration(seconds: 10),
}) async {
  final port = ReceivePort();
  final isolate = await Isolate.spawn((SendPort out) {
    Isolate.exit(out, _run(code, globals, natives, keep, timeout));
  }, port.sendPort, onError: port.sendPort, onExit: port.sendPort);
  try {
    // 正则卡死时解释器自己停不下来，从外面强行结束。
    final message = await port.first.timeout(timeout + const Duration(seconds: 2));
    if (message is JsRunResult) return message;
    return const JsRunResult(error: '程序意外中断了，换个简单的写法');
  } on TimeoutException {
    isolate.kill(priority: Isolate.immediate);
    return JsRunResult(error: '程序跑了 ${timeout.inSeconds} 秒还没结束，已停止；检查死循环或太复杂的正则');
  } finally {
    port.close();
  }
}

JsRunResult _run(
  String code,
  Map<String, Object?> globals,
  Map<String, JsNative> natives,
  List<String> keep,
  Duration timeout,
) {
  final js = JsRuntime(timeout: timeout);
  globals.forEach((k, v) => js.setGlobal(k, JsRuntime.fromData(v)));
  natives.forEach(js.setNative);
  final String error;
  try {
    js.run(code);
    return JsRunResult(
      printed: js.printed,
      values: {for (final k in keep) k: js.toData(js.getGlobal(k))},
    );
  } on JsSyntaxError catch (e) {
    error = '$e';
  } on JsThrow catch (e) {
    error = '第 ${e.line} 行出错：${js.text(e.value)}';
  } on JsLimit catch (e) {
    error = e.message;
  } on Error catch (e) {
    error = '第 ${js.line} 行的写法处理不了（$e），换个写法';
  }
  return JsRunResult(printed: js.printed, error: error);
}
