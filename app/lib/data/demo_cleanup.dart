import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'database/app_database.dart';
import 'database/tables.dart';
import 'ledgers/ledger_preferences.dart';
import 'media/media_store.dart';

/// 演示数据的轻量登记表（SharedPreferences，不动数据库结构）。
///
/// 新写入的演示账单会把 uuid 记在这里，清空时按 uuid 精确识别。
/// 旧版本写入、没有登记过的演示账单，由 [DemoDataCleanup] 用固定特征兜底识别。
class DemoDataRegistry {
  DemoDataRegistry._();

  static const String billUuidsKey = 'demo.billUuids';

  /// 清空过演示数据后置为 true，供“自动导入演示数据”之类的逻辑判断，
  /// 保证 App 重启后不会再把演示数据自动灌回来。
  static const String autoSeedDisabledKey = 'demo.autoSeedDisabled';
  static const String clearedAtKey = 'demo.clearedAt';

  static List<String> readBillUuids(SharedPreferences prefs) =>
      List<String>.unmodifiable(prefs.getStringList(billUuidsKey) ?? const []);

  /// 记住一批演示账单的 uuid（追加去重）。
  static Future<void> rememberBillUuids(
    SharedPreferences prefs,
    Iterable<String> uuids,
  ) async {
    final merged = <String>{
      ...readBillUuids(prefs),
      ...uuids.where((uuid) => uuid.isNotEmpty),
    };
    await prefs.setStringList(billUuidsKey, merged.toList(growable: false));
  }

  /// 给拿不到预注入 [SharedPreferences] 的场景用（失败时静默忽略，不影响写演示数据）。
  static Future<void> rememberBillUuidsFromPrefs(
    Iterable<String> uuids, {
    String localId = AppDatabase.firstLedgerId,
  }) async {
    try {
      final prefs = LedgerPreferences.scope(await SharedPreferences.getInstance(), localId);
      await rememberBillUuids(prefs, uuids);
    } catch (_) {
      // 测试或后台场景可能没有 SharedPreferences 插件；演示数据本身不受影响。
    }
  }

  static Future<void> forgetBillUuids(
    SharedPreferences prefs,
    Iterable<String> uuids,
  ) async {
    final removed = uuids.toSet();
    final remaining = readBillUuids(prefs)
        .where((uuid) => !removed.contains(uuid))
        .toList(growable: false);
    if (remaining.isEmpty) {
      await prefs.remove(billUuidsKey);
    } else {
      await prefs.setStringList(billUuidsKey, remaining);
    }
  }

  static Future<void> markCleared(SharedPreferences prefs) async {
    await prefs.setBool(autoSeedDisabledKey, true);
    await prefs.setString(clearedAtKey, DateTime.now().toIso8601String());
  }

  /// 自动导入演示数据的逻辑应先检查这个开关。
  static bool isAutoSeedDisabled(SharedPreferences prefs) =>
      prefs.getBool(autoSeedDisabledKey) ?? false;

  static Future<bool> isAutoSeedDisabledFromPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return isAutoSeedDisabled(prefs);
    } catch (_) {
      return false;
    }
  }
}

/// “清空演示数据”前的预览统计。
class DemoDataStats {
  const DemoDataStats({
    required this.billCount,
    required this.refundCount,
    required this.attachmentCount,
    required this.uniqueImageCount,
  });

  static const empty = DemoDataStats(
    billCount: 0,
    refundCount: 0,
    attachmentCount: 0,
    uniqueImageCount: 0,
  );

  final int billCount;
  final int refundCount;
  final int attachmentCount;

  /// 去重后的图片数量（按 sha256）。
  final int uniqueImageCount;

  bool get isEmpty =>
      billCount == 0 && refundCount == 0 && attachmentCount == 0;
}

/// 清空演示数据的结果。
class DemoCleanupResult {
  const DemoCleanupResult({
    required this.deletedBillCount,
    required this.deletedRefundCount,
    required this.deletedAttachmentCount,
    required this.deletedImageCount,
    required this.deletedFileCount,
    required this.keptSharedImageCount,
  });

  static const none = DemoCleanupResult(
    deletedBillCount: 0,
    deletedRefundCount: 0,
    deletedAttachmentCount: 0,
    deletedImageCount: 0,
    deletedFileCount: 0,
    keptSharedImageCount: 0,
  );

  final int deletedBillCount;
  final int deletedRefundCount;
  final int deletedAttachmentCount;

  /// 实际删掉了文件的图片数（按 sha256 去重）。
  final int deletedImageCount;

  /// 实际删掉的文件个数（原图 + 缩略图）。
  final int deletedFileCount;

  /// 仍被其他账单 / 附件引用，因此保留的图片数。
  final int keptSharedImageCount;

  bool get isEmpty => deletedBillCount == 0 && deletedAttachmentCount == 0;
}

/// 识别并清理演示数据。只删演示账单，以及这些账单 / 退款的附件，
/// 用户自己记的账、自己加的图片（或与演示共用的图片）不会被动到。
class DemoDataCleanup {
  DemoDataCleanup({
    required this.db,
    required this.mediaStore,
    required SharedPreferences prefs,
  }) : prefs = LedgerPreferences.scope(prefs, db.localId);

  final AppDatabase db;
  final MediaStore mediaStore;
  final SharedPreferences prefs;

  Set<String>? _demoAssetHashesCache;

  /// 不删除任何东西，只统计当前能识别出的演示数据。
  Future<DemoDataStats> inspect() async {
    final snapshot = await _collect();
    final images = snapshot.attachments.map((a) => a.sha256).toSet();
    return DemoDataStats(
      billCount: snapshot.bills.length,
      refundCount: snapshot.refunds.length,
      attachmentCount: snapshot.attachments.length,
      uniqueImageCount: images.length,
    );
  }

  /// 清空演示数据：删库里的演示账单 / 退款 / 附件，删它们独占的媒体文件。
  Future<DemoCleanupResult> clear() async {
    final snapshot = await _collect();
    if (snapshot.bills.isEmpty && snapshot.attachments.isEmpty) {
      await DemoDataRegistry.markCleared(prefs);
      return DemoCleanupResult.none;
    }

    final attachmentIds = snapshot.attachments.map((a) => a.id).toList();
    final billIds = snapshot.bills.map((b) => b.id).toList();

    // 删除前先记下每个 sha 对应的文件相对路径（原图 + 缩略图）。
    final pathsBySha = <String, Set<String>>{};
    for (final attachment in snapshot.attachments) {
      pathsBySha
          .putIfAbsent(attachment.sha256, () => <String>{})
          .addAll([attachment.originalPath, attachment.thumbPath]);
    }

    await db.transaction(() async {
      if (attachmentIds.isNotEmpty) {
        await (db.delete(db.attachments)
              ..where((a) => a.id.isIn(attachmentIds)))
            .go();
      }
      if (billIds.isNotEmpty) {
        await (db.delete(db.billTags)
              ..where((bt) => bt.billId.isIn(billIds)))
            .go();
        await (db.delete(db.refunds)..where((r) => r.billId.isIn(billIds))).go();
        await (db.delete(db.bills)..where((b) => b.id.isIn(billIds))).go();
      }
    });

    var deletedImageCount = 0;
    var deletedFileCount = 0;
    var keptSharedImageCount = 0;
    for (final entry in pathsBySha.entries) {
      final remaining = await _countAttachmentsWithSha(entry.key);
      if (remaining > 0) {
        keptSharedImageCount++;
        continue;
      }
      var removedForThisSha = false;
      for (final relativePath in entry.value) {
        final file = File(p.join(mediaStore.rootDir.path, relativePath));
        if (!await file.exists()) continue;
        try {
          await file.delete();
          removedForThisSha = true;
          deletedFileCount++;
        } catch (_) {
          // 单个文件删除失败不阻断其余清理。
        }
      }
      if (removedForThisSha) deletedImageCount++;
    }

    await DemoDataRegistry.forgetBillUuids(
      prefs,
      snapshot.bills.map((b) => b.uuid),
    );
    await DemoDataRegistry.markCleared(prefs);

    return DemoCleanupResult(
      deletedBillCount: snapshot.bills.length,
      deletedRefundCount: snapshot.refunds.length,
      deletedAttachmentCount: snapshot.attachments.length,
      deletedImageCount: deletedImageCount,
      deletedFileCount: deletedFileCount,
      keptSharedImageCount: keptSharedImageCount,
    );
  }

  Future<int> _countAttachmentsWithSha(String sha256) async {
    final countExpression = db.attachments.id.count();
    final row = await (db.selectOnly(db.attachments)
          ..addColumns([countExpression])
          ..where(db.attachments.sha256.equals(sha256)))
        .getSingleOrNull();
    return row?.read(countExpression) ?? 0;
  }

  Future<_DemoSnapshot> _collect() async {
    final registeredUuids = DemoDataRegistry.readBillUuids(prefs).toSet();
    final allBills = await db.select(db.bills).get();
    final activeBills = allBills.where((b) => b.deletedAt == null).toList();

    // ---- 旧数据兜底：没有登记 uuid 的演示账单 ----
    final legacyIds = <int>{};

    // 额外生成的演示账单：`演示账单 #N` + `演示商户 #N`。
    final extraMatches = activeBills.where(_isLegacyExtraDemo).toList();
    legacyIds.addAll(extraMatches.map((b) => b.id));

    // 最初那 6 条固定演示账单：字段组合必须完全一致。
    final canonicalMatches =
        activeBills.where(_isLegacyCanonicalDemo).toList();
    if (canonicalMatches.isNotEmpty) {
      var hasEvidence = extraMatches.isNotEmpty || canonicalMatches.length >= 3;
      if (!hasEvidence) {
        final demoHashes = await _demoAssetHashes();
        if (demoHashes.isNotEmpty) {
          final hit = await (db.select(db.attachments)
                ..where(
                  (a) =>
                      a.deletedAt.isNull() &
                      a.sha256.isIn(demoHashes.toList(growable: false)),
                )
                ..limit(1))
              .get();
          hasEvidence = hit.isNotEmpty;
        }
      }
      if (hasEvidence) {
        legacyIds.addAll(canonicalMatches.map((b) => b.id));
      }
    }

    final demoBills = allBills
        .where(
          (b) => registeredUuids.contains(b.uuid) || legacyIds.contains(b.id),
        )
        .toList();
    if (demoBills.isEmpty) {
      return const _DemoSnapshot(bills: [], refunds: [], attachments: []);
    }

    final billIds = demoBills.map((b) => b.id).toList(growable: false);
    final refunds = await (db.select(db.refunds)
          ..where((r) => r.billId.isIn(billIds)))
        .get();
    final refundIds = refunds.map((r) => r.id).toList(growable: false);

    final attachments = <Attachment>[];
    attachments.addAll(
      await (db.select(db.attachments)
            ..where(
              (a) =>
                  a.ownerType.equalsValue(AttachmentOwnerType.bill) &
                  a.ownerId.isIn(billIds),
            ))
          .get(),
    );
    if (refundIds.isNotEmpty) {
      attachments.addAll(
        await (db.select(db.attachments)
              ..where(
                (a) =>
                    a.ownerType.equalsValue(AttachmentOwnerType.refund) &
                    a.ownerId.isIn(refundIds),
              ))
            .get(),
      );
    }

    return _DemoSnapshot(
      bills: demoBills,
      refunds: refunds,
      attachments: attachments,
    );
  }

  /// 演示数据最初导入的 8 张示例图的 sha256（仅用于识别旧数据）。
  Future<Set<String>> _demoAssetHashes() async {
    final cached = _demoAssetHashesCache;
    if (cached != null) return cached;
    final hashes = <String>{};
    try {
      for (var i = 1; i <= 8; i++) {
        final data = await rootBundle.load('assets/demo/demo_$i.png');
        final bytes = data.buffer.asUint8List(
          data.offsetInBytes,
          data.lengthInBytes,
        );
        hashes.add(sha256.convert(bytes).toString());
      }
    } catch (_) {
      // 读不到示例资源（例如裁剪过的测试环境）时不影响其余识别方式。
    }
    _demoAssetHashesCache = hashes;
    return hashes;
  }

  static final List<_LegacyCanonicalDemo> _canonicalDemoBills = [
    const _LegacyCanonicalDemo(
      type: BillType.expense,
      amountCents: 1800,
      note: '下午茶，和老公一起',
      merchant: '喜茶 · 多肉葡萄',
      account: '微信支付',
    ),
    const _LegacyCanonicalDemo(
      type: BillType.expense,
      amountCents: 2200,
      note: '工作日午餐',
      merchant: '食堂 · 番茄牛腩饭',
      account: '微信支付',
    ),
    const _LegacyCanonicalDemo(
      type: BillType.expense,
      amountCents: 200,
      note: '通勤',
      merchant: '公交 · 通勤',
      account: '支付宝',
    ),
    const _LegacyCanonicalDemo(
      type: BillType.expense,
      amountCents: 12900,
      note: '淘宝冬装',
      merchant: '毛绒外套',
      account: '支付宝',
    ),
    const _LegacyCanonicalDemo(
      type: BillType.expense,
      amountCents: 15650,
      note: '周末囤货',
      merchant: '超市采购',
      account: '微信支付',
    ),
    const _LegacyCanonicalDemo(
      type: BillType.income,
      amountCents: 800000,
      note: '12月工资',
      merchant: '工资',
      account: '银行卡',
    ),
  ];

  static bool _isLegacyCanonicalDemo(Bill bill) =>
      _canonicalDemoBills.any((demo) => demo.matches(bill));

  static final RegExp _extraNotePattern = RegExp(r'^演示账单 #(\d+)$');
  static final RegExp _extraMerchantPattern = RegExp(r'^演示商户 #(\d+)$');

  static bool _isLegacyExtraDemo(Bill bill) {
    if (bill.type != BillType.expense) return false;
    final noteMatch = _extraNotePattern.firstMatch(bill.note);
    final merchantMatch = _extraMerchantPattern.firstMatch(bill.merchant);
    return noteMatch != null &&
        merchantMatch != null &&
        noteMatch.group(1) == merchantMatch.group(1);
  }
}

class _LegacyCanonicalDemo {
  const _LegacyCanonicalDemo({
    required this.type,
    required this.amountCents,
    required this.note,
    required this.merchant,
    required this.account,
  });

  final BillType type;
  final int amountCents;
  final String note;
  final String merchant;
  final String account;

  bool matches(Bill bill) =>
      bill.type == type &&
      bill.amount == amountCents &&
      bill.note == note &&
      bill.merchant == merchant &&
      bill.account == account;
}

class _DemoSnapshot {
  const _DemoSnapshot({
    required this.bills,
    required this.refunds,
    required this.attachments,
  });

  final List<Bill> bills;
  final List<Refund> refunds;
  final List<Attachment> attachments;
}
