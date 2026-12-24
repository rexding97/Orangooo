import 'dart:io';

import 'package:flutter/services.dart';

/// Android SAF 文件通道：把备份文件保存到用户选择的位置，或选择备份文件复制到缓存。
class BackupFileService {
  const BackupFileService._();

  static const MethodChannel _channel =
      MethodChannel('cn.rexding.chengtuan/file_picker');

  static Future<bool> saveFileFromPath({
    required String name,
    required String sourcePath,
    String mimeType = 'application/json',
  }) async {
    if (!Platform.isAndroid) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('saveFileFromPath', {
        'name': name,
        'path': sourcePath,
        'mimeType': mimeType,
      });
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<({String name, String path})?> pickBackupFile() async {
    if (!Platform.isAndroid) return null;
    try {
      final result =
          await _channel.invokeMethod<Map<Object?, Object?>>('pickBackupFile');
      if (result == null) return null;
      final name = (result['name'] ?? 'ledger-backup.json').toString();
      final path = (result['path'] ?? '').toString();
      if (path.isEmpty) return null;
      return (name: name, path: path);
    } catch (_) {
      return null;
    }
  }
}
