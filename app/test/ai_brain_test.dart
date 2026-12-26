import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/ai/ai_import_models.dart';
import 'package:chengtuan_ledger/ai/brain/ai_brain.dart';
import 'package:chengtuan_ledger/ai/brain/ai_model.dart';
import 'package:chengtuan_ledger/ai/brain/model_output.dart';
import 'package:chengtuan_ledger/ai/brain/user_prompts.dart';

class FakeModel implements AiModel {
  FakeModel(this.answer);
  final String answer;
  String system = '';
  String user = '';

  @override
  String get name => 'fake';
  @override
  Future<String> complete(String systemPrompt, String userPrompt) async {
    system = systemPrompt;
    user = userPrompt;
    return answer;
  }

  @override
  void close() {}
}

class _FlakyModel extends FakeModel {
  _FlakyModel(this.answers) : super('');
  final List<String> answers;

  @override
  Future<String> complete(String systemPrompt, String userPrompt) async => answers.removeAt(0);
}

/// `ai_brain_golden.json` 最初由搬家前的服务端代码生成，加了行号、代号后按 App 的输出更新过：
/// 改动提示词时它会报不一致，确认差异是有意的再更新。
void main() {
  final golden =
      jsonDecode(File('test/fixtures/ai_brain_golden.json').readAsStringSync()) as Map<String, dynamic>;
  final context = golden['context'] as Map<String, dynamic>;
  final texts = (golden['texts'] as List).cast<String>();

  test('识别提示词和样本一致', () {
    final want = golden['recognize'] as Map<String, dynamic>;
    for (final mode in ['single', 'auto', 'batch']) {
      expect(buildRecognizePrompt({...context, 'mode': mode}, texts), want[mode], reason: mode);
    }
    expect(buildRecognizePrompt({'today': '2026-12-19', 'me': '我'}, ['a']), want['plain']);
  });

  test('教规则、每日总结提示词和样本一致', () {
    expect(buildRuleProposePrompt(context, '以后奶茶归饮品 13812345678'), golden['rule']);
    expect(
      buildReflectPrompt(context, (golden['changes'] as List).cast<Map<String, dynamic>>(), ['旧经验']),
      golden['reflect'],
    );
  });

  test('助手提示词和样本一致，太长的查询结果同样精简', () {
    final got = buildAssistantPrompt(
      context,
      [for (final m in golden['messages'] as List) Map<String, String>.from(m as Map)],
      (golden['observations'] as List).cast<Map<String, dynamic>>(),
    ).split('\n');
    final want = (golden['assistant'] as String).split('\n');
    expect(got.length, want.length);
    for (var i = 0; i < want.length; i++) {
      if (want[i].startsWith('{"action"')) {
        expect(jsonDecode(got[i]), jsonDecode(want[i]));
      } else {
        expect(got[i], want[i]);
      }
    }
  });

  test('步骤多了以后，助手看得到第一条和刚做完的，中间的省掉', () {
    String prompt(int n) => buildAssistantPrompt(
      context,
      const [{'role': 'user', 'content': '帮我导入'}],
      [for (var i = 1; i <= n; i++) {'action': 'import.run', 'done': '第$i步'}],
    );
    List<int> steps(int n) => [for (final m in RegExp(r'第(\d+)步').allMatches(prompt(n))) int.parse(m[1]!)];
    expect(steps(16), [for (var i = 1; i <= 16; i++) i]);
    expect(steps(20), [1, for (var i = 6; i <= 20; i++) i]);
  });

  test('识别结果的检查和样本一致', () {
    for (final c in (golden['validate'] as List).cast<Map<String, dynamic>>()) {
      final got = validateRecognizeOutput(
        decodeModelJson(c['Output'] as String),
        {...context, 'mode': c['Mode'], 'ai': {...context['ai'] as Map, 'level': c['Level']}},
        texts,
      );
      // 金额核对是后加的，另有测试。
      got.remove('zero_amount_drafts');
      for (final d in got['drafts'] as List) {
        (d as Map).remove('amount_check');
      }
      expect(
        jsonDecode(jsonEncode(got)),
        c['Want'],
        reason: '${c['Mode']} ${c['Level']} ${c['Output']}',
      );
    }
  });

  test('助手动作：不认识的丢掉，不接受模型指定账本，写动作最多 3 个', () async {
    final turn = await assistantTurn(
      FakeModel(
        jsonEncode({
          'reply': ' 好 ',
          'final': true,
          'suggestions': ['a', '', 'b', 'c', 'd'],
          'actions': [
            {'id': 'x', 'name': 'ledger.delete', 'arguments': {}},
            for (var i = 0; i < 4; i++)
              {'id': 'same', 'name': 'bill.delete', 'risk': 'L0', 'arguments': {'set': 's$i', 'owner': '别人'}},
          ],
        }),
      ),
      context: const {},
      messages: const [{'role': 'user', 'content': '删掉'}],
      observations: const [],
    );
    expect(turn.actions, hasLength(3));
    expect(turn.actions.map((a) => a.id).toSet(), hasLength(3));
    expect(turn.actions.first.risk, 'L2');
    expect(turn.actions.first.arguments, {'set': 's0'});
    expect(turn.finalTurn, isFalse);
    expect(turn.suggestions, ['a', 'b', 'c']);
  });

  test('助手说确认后还有下一步：这个标记要原样带出来，没说就是没有', () async {
    ask(String answer) => assistantTurn(
      FakeModel(answer),
      context: const {},
      messages: const [{'role': 'user', 'content': '先建分类再挪账单'}],
      observations: const [],
    );
    final more = await ask(
      '{"reply":"先建分类","more":true,"actions":[{"id":"a","name":"config.update","arguments":{"changes":[]}}]}',
    );
    expect(more.more, isTrue);
    expect(more.actions.single.name, 'config.update');
    expect((await ask('{"reply":"好了","final":true}')).more, isFalse);
  });

  test('助手某一步偶尔没答好：自动再问一次', () async {
    final model = _FlakyModel(['抱歉，我不能', '{"reply":"好了","final":true}']);
    final turn = await assistantTurn(
      model,
      context: const {},
      messages: const [{'role': 'user', 'content': '你好'}],
      observations: const [],
    );
    expect(turn.reply, '好了');
    expect(model.answers, isEmpty);
  });

  test('模型答非所问时，错误里带上截图文字', () async {
    await expectLater(
      recognizeTexts(FakeModel('抱歉'), context: const {}, texts: const ['实付 9.9']),
      throwsA(
        isA<AiImportException>()
            .having((e) => e.code, 'code', 'llm_failed')
            .having((e) => e.ocrImages.single.ocrText, 'text', '实付 9.9'),
      ),
    );
  });

  test('每日总结只能删自动得出的经验', () async {
    final out = await reflectOnChanges(
      FakeModel('{"summary":"s","rules":[],"remove":["r1","r2","r9"]}'),
      context: context,
      changes: const [],
      forgotten: const [],
    );
    expect(out['remove'], ['r2']);
  });
}
