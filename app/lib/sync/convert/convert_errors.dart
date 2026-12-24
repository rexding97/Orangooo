import 'dart:io';

import '../../data/database/ledger_lock.dart';
import '../sync_models.dart';
import 'convert_contracts.dart';

/// 出错时统一换成 [ConvertException]，界面直接显示。
Future<T> guardConvert<T>(Future<T> Function() body, String fallback) async {
  try {
    return await body();
  } on ConvertException {
    rethrow;
  } catch (e) {
    throw ConvertException(convertMessage(e, fallback));
  }
}

/// 只给用户看得懂的中文，不带出地址、路径等细节。
String convertMessage(Object e, String fallback) => switch (e) {
  ConvertException(:final message) => message,
  LedgerReadOnlyException(:final message) => message,
  SyncOfflineException() => '连不上服务器，请检查网络后重试。',
  SyncException(statusCode: 401) => '用户名或密码不正确，或者登录已过期。',
  SyncException(statusCode: 409) || SyncException(message: 'username_taken') =>
    '这个用户名已经被注册了，换一个试试。',
  SyncException(:final message) when _chinese.hasMatch(message) => message,
  SyncException() => '服务器没有接受这次操作，请稍后重试。',
  FileSystemException() => '读写手机存储失败，可能是空间不够。',
  _ => '$e'.contains('disk is full') ? '手机空间不够了，请清理后重试。' : fallback,
};

final _chinese = RegExp(r'[\u4e00-\u9fff]');
