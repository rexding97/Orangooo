/// 协议统一使用 UTC ISO-8601 毫秒时间串。
String isoUtc(DateTime time) {
  final u = time.toUtc();
  String two(int v) => v.toString().padLeft(2, '0');
  String three(int v) => v.toString().padLeft(3, '0');
  return '${u.year.toString().padLeft(4, '0')}-${two(u.month)}-${two(u.day)}'
      'T${two(u.hour)}:${two(u.minute)}:${two(u.second)}'
      '.${three(u.millisecond)}Z';
}

DateTime parseUtcIso(String value) => DateTime.parse(value).toUtc();

String isoFromEpochSeconds(int seconds) =>
    isoUtc(DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true));

int isoToEpochSeconds(String value) =>
    parseUtcIso(value).millisecondsSinceEpoch ~/ 1000;
