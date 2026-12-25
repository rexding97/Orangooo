// 免费试用时服务器只转发 App 自带的提示词。这里保证 App 现在用的都登记过。
import 'dart:convert';
import 'dart:io';

import 'package:chengtuan_ledger/ai/brain/ai_brain.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('所有系统提示词都在 server/trial_prompts.txt 里', () {
    final known = {
      for (final line in File('../server/trial_prompts.txt').readAsLinesSync()) line.split(' ').first,
    };
    final version = RegExp(r'^version: ([\d.]+)', multiLine: true)
        .firstMatch(File('pubspec.yaml').readAsStringSync())!
        .group(1);
    final missing = [
      for (final p in shippedSystemPrompts)
        if (sha256.convert(utf8.encode(p)).toString() case final hash when !known.contains(hash))
          '$hash ${DateTime.now().toIso8601String().substring(0, 10)} v$version 之后，${p.length} 字',
    ];
    expect(missing, isEmpty, reason: '把这几行加到 server/trial_prompts.txt 末尾，旧的不要删：\n${missing.join('\n')}\n');
  });
}
