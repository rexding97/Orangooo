import 'dart:convert';

import 'package:drift/drift.dart' show DataClass;

/// 编辑期间记录或关联被改动。调用方在写入事务内抛出，页面保留输入。
class EditConflict implements Exception {
  const EditConflict(this.subject);

  final String subject;
  String get message => '$subject已变化或已删除，请重新打开后再修改';
}

/// 自己刚推送的记录会从服务器原样拉回，只改写这几列，不代表别人动过。
const _echoed = {'createdAt', 'updatedAt', 'deviceId'};

String _content(DataClass row) {
  final json = row.toJson()..removeWhere((key, _) => _echoed.contains(key));
  return '${row.runtimeType}${jsonEncode(json, toEncodable: (v) => v is Enum ? v.name : v.toString())}';
}

/// 修订号和全部业务内容都相同。同一修订号的不同内容仍算变化。
bool sameContent(DataClass? a, DataClass? b) =>
    identical(a, b) || (a != null && b != null && _content(a) == _content(b));

/// 按顺序逐行比较，用于顺序本身有意义的清单。
bool sameContentList(List<DataClass> a, List<DataClass> b) =>
    a.length == b.length && a.indexed.every((e) => sameContent(e.$2, b[e.$1]));

/// 不计顺序比较一组记录。
bool sameContentSet(Iterable<Object> a, Iterable<Object> b) {
  final left = {for (final row in a) _content(row as DataClass)};
  final right = {for (final row in b) _content(row as DataClass)};
  return left.length == right.length && left.containsAll(right);
}
