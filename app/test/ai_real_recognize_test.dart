// 用真实的 AI 识别一批截图文字，看行号、代号和金额核对好不好用。平时不跑，要给环境变量：
//
//   LEDGER_AI_SAMPLES=样本.json LEDGER_AI_URL=http://127.0.0.1:50009 LEDGER_AI_TOKEN=登录拿到的 token \
//     flutter test test/ai_real_recognize_test.dart
//
// 不给 URL 时什么都不发，只把要发的内容写到样本旁边的 要发的内容.txt，供人先检查。
// 样本：{"members": ["…"], "samples": [{"id": "01", "saved": 990, "texts": ["每张图的文字"]}]}
// 样本来自真实截图时不要放进仓库。

import 'dart:convert';
import 'dart:io';

import 'package:chengtuan_ledger/ai/ai_context_builder.dart';
import 'package:chengtuan_ledger/ai/brain/ai_brain.dart';
import 'package:chengtuan_ledger/ai/brain/ai_model.dart';
import 'package:chengtuan_ledger/ai/brain/user_prompts.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

/// 顺手留下模型的原始回答。
class _Recorder implements AiModel {
  _Recorder(this.inner);
  final AiModel inner;
  String raw = '';

  @override
  String get name => inner.name;
  @override
  void close() => inner.close();
  @override
  Future<String> complete(String systemPrompt, String userPrompt) async =>
      raw = await inner.complete(systemPrompt, userPrompt);
}

void main() {
  final env = Platform.environment;
  final path = env['LEDGER_AI_SAMPLES'] ?? '';
  final url = env['LEDGER_AI_URL'] ?? '';

  test('真实 AI 识别', () async {
    final file = File(path);
    final input = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    final db = AppDatabase(NativeDatabase.memory(), deviceId: 'real-ai');
    addTearDown(db.close);
    await seedIfNeeded(db);
    final context = await buildAiImportContext(db);
    final members = (input['members'] as List).cast<String>();
    context
      ..['mode'] = env['LEDGER_AI_MODE'] ?? 'single'
      ..['members'] = members
      ..['me'] = members.firstOrNull ?? '';
    final out = StringBuffer();
    final report = <Map<String, Object?>>[];
    Future<void> one(Map<String, dynamic> s) async {
      final texts = (s['texts'] as List).cast<String>();
      if (url.isEmpty) {
        out.write('######## ${s['id']}\n${buildRecognizePrompt(context, texts)}\n');
        return;
      }
      final model = _Recorder(ServerAiModel(baseUrl: url, token: env['LEDGER_AI_TOKEN'] ?? ''));
      try {
        final r = await recognizeTexts(model, context: context, texts: texts);
        report.add({
          'id': s['id'],
          'saved': s['saved'],
          'raw': model.raw,
          'drafts': [
            for (final d in r.drafts)
              {'amount': d.amountCents, 'note': d.note, 'title': d.title, 'merchant': d.merchant, 'member': d.member, 'check': d.amountCheck?.toJson()},
          ],
        });
      } catch (e) {
        report.add({'id': s['id'], 'error': '$e', 'raw': model.raw});
      }
      model.close();
    }

    // 一次发 5 笔，省时间又不至于把服务器挤爆。
    final samples = (input['samples'] as List).cast<Map<String, dynamic>>();
    for (var i = 0; i < samples.length; i += 5) {
      await Future.wait(samples.skip(i).take(5).map(one));
    }
    report.sort((a, b) => '${a['id']}'.compareTo('${b['id']}'));
    final dir = file.parent.path;
    if (url.isEmpty) {
      File('$dir/要发的内容.txt').writeAsStringSync(out.toString());
    } else {
      File('$dir/结果.json').writeAsStringSync(const JsonEncoder.withIndent(' ').convert(report));
    }
  }, skip: path.isEmpty ? '没有配置真实 AI' : false, timeout: const Timeout(Duration(minutes: 20)));
}
