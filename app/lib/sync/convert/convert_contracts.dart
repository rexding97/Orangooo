import 'package:flutter/foundation.dart';

import '../../data/ledgers/ledger_contracts.dart';
import '../server_account.dart';

/// 转化前给用户看的检查结果。
@immutable
class ConvertPlan {
  const ConvertPlan({
    required this.from,
    required this.to,
    this.recordCount = 0,
    this.imageCount = 0,
    this.missingOriginals = 0,
    this.pendingCount = 0,
    this.demoData = false,
    this.unsyncedDevices = const [],
  });

  final LedgerMode from;
  final LedgerMode to;
  final int recordCount;
  final int imageCount;

  /// 本机没有、需要先补下载的原图。
  final int missingOriginals;
  final int pendingCount;

  /// 有演示数据时不允许转化。
  final bool demoData;

  /// 连不上、可能还有改动没传过来的设备名。
  final List<String> unsyncedDevices;
}

enum ConvertStep { backup, syncFirst, fetchOriginals, prepare, uploadRecords, uploadImages, verify, switchOver, done }

@immutable
class ConvertProgress {
  const ConvertProgress(this.step, {this.done = 0, this.total = 0});

  final ConvertStep step;
  final int done;
  final int total;
}

/// 转成服务器同步时用的账号，和服务器上新账本的名字。
class ServerTarget {
  const ServerTarget({required this.account, required this.ledgerName});

  final ServerCredentials account;
  final String ledgerName;
}

class ConvertException implements Exception {
  const ConvertException(this.message, {this.damagedImages = 0});
  final String message;

  /// 因为手机上的原图坏了、又没取到完好的而停下时的张数；核对页靠它让用户确认。
  final int damagedImages;
  @override
  String toString() => message;
}

abstract interface class LedgerConverter {
  Future<ConvertPlan> plan(String localId, LedgerMode to);

  /// 失败时抛 [ConvertException]，账本停在原来的方式，数据不变。
  /// [acceptMissing] 表示用户确认过「有的原图拿不到、有的设备没同步完」。
  Stream<ConvertProgress> convert(
    String localId,
    LedgerMode to, {
    ServerTarget? server,
    bool acceptMissing = false,
  });

  /// App 中途被杀后，下次打开时放弃未完成的转化。
  Future<void> abandon(String localId);

  /// 换新版后接不回原来的同步时，把账本留在本机当作单独的一本，恢复可写。
  Future<void> releaseHandoff(String localId);
}

@immutable
class ImportPlan {
  const ImportPlan({
    required this.newBills,
    required this.duplicateBills,
    required this.matchedCategories,
    required this.newCategories,
    required this.matchedTags,
    required this.newTags,
    required this.sourceMembers,
    required this.targetMembers,
  });

  final int newBills;
  final int duplicateBills;
  final int matchedCategories;
  final int newCategories;
  final int matchedTags;
  final int newTags;

  /// 成员 uuid → 名字。
  final Map<String, String> sourceMembers;
  final Map<String, String> targetMembers;
}

/// 把一本账并入另一本；来源账本保留不动。
abstract interface class LedgerImporter {
  Future<ImportPlan> plan({required String sourceId, required String targetId});

  /// [members]：来源成员 uuid → 目标成员 uuid；值为 null 表示在目标账本里新建同名成员。
  Future<void> run({
    required String sourceId,
    required String targetId,
    required Map<String, String?> members,
  });
}
