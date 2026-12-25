import 'dart:typed_data';

import 'ai_time.dart';
import 'brain/amount_check.dart';

/// 规整 AI 识别出的优惠：保证 原价 = 实付 + 优惠，且只有支出才有优惠。
({int originalCents, int discountCents}) normalizeAiDiscount({
  required String type,
  required int amountCents,
  required int originalCents,
  required int discountCents,
}) {
  if (type != 'expense' || amountCents <= 0) {
    return (originalCents: 0, discountCents: 0);
  }
  var original = originalCents < 0 ? 0 : originalCents;
  var discount = discountCents < 0 ? 0 : discountCents;
  if (original > amountCents) {
    discount = original - amountCents;
  } else if (discount > 0 && original == 0) {
    original = amountCents + discount;
  } else {
    original = 0;
    discount = 0;
  }
  return (originalCents: original, discountCents: discount);
}

/// 一张待上传给 AI 识别的图片（已压缩）。
class AiUploadImage {
  const AiUploadImage({
    required this.filename,
    required this.bytes,
    this.contentType = 'image/jpeg',
  });

  final String filename;
  final Uint8List bytes;
  final String contentType;
}

/// 服务端返回的逐图 OCR 概览；502 时带 [ocrText] 供排查。
class AiOcrImageInfo {
  const AiOcrImageInfo({
    required this.index,
    required this.kind,
    required this.ocrChars,
    this.ocrText,
  });

  final int index;
  final String kind;
  final int ocrChars;
  final String? ocrText;

  factory AiOcrImageInfo.fromJson(Map<String, dynamic> json) => AiOcrImageInfo(
        index: (json['index'] as num?)?.toInt() ?? 0,
        kind: (json['kind'] ?? 'other').toString(),
        ocrChars: (json['ocr_chars'] as num?)?.toInt() ?? 0,
        ocrText: json['ocr_text']?.toString(),
      );
}

/// 服务端返回的一条草稿账单。
class AiRecognizeDraft {
  const AiRecognizeDraft({
    required this.type,
    required this.amountCents,
    this.originalAmountCents = 0,
    this.discountCents = 0,
    this.refundedCents = 0,
    this.refundedAt,
    this.occurredAt,
    this.merchant = '',
    this.note = '',
    this.title = '',
    this.category,
    this.tags = const [],
    this.account,
    this.member,
    this.imageIndexes = const [],
    this.refundOf,
    this.confidence,
    this.reason = '',
    this.amountCheck,
  });

  final String type;
  final int amountCents;

  /// 优惠前原价（分）；没有优惠为 0。
  final int originalAmountCents;

  /// 优惠金额（分）；没有优惠为 0。
  final int discountCents;

  /// 截图上已经退到账的金额（分）；[amountCents] 是退款前的实付。
  final int refundedCents;
  final DateTime? refundedAt;
  final DateTime? occurredAt;
  final String merchant;
  final String note;
  final String title;
  final String? category;
  final List<String> tags;
  final String? account;
  final String? member;
  final List<int> imageIndexes;
  final int? refundOf;
  final double? confidence;
  final String reason;

  /// 金额核对结果；没有截图文字可核对时为 null。
  final AmountCheck? amountCheck;

  factory AiRecognizeDraft.fromJson(Map<String, dynamic> json) {
    final rawType = (json['type'] ?? 'expense').toString();
    final type = const ['expense', 'income', 'refund'].contains(rawType)
        ? rawType
        : 'expense';
    final occurred = parseAiTime(json['occurred_at']);
    final amountCents = (json['amount_cents'] as num?)?.toInt() ?? 0;
    final discount = normalizeAiDiscount(
      type: type,
      amountCents: amountCents,
      originalCents: (json['original_amount_cents'] as num?)?.toInt() ?? 0,
      discountCents: (json['discount_cents'] as num?)?.toInt() ?? 0,
    );
    final refunded = type == 'expense'
        ? ((json['refunded_cents'] as num?)?.toInt() ?? 0).clamp(0, amountCents < 0 ? 0 : amountCents)
        : 0;
    return AiRecognizeDraft(
      type: type,
      amountCents: amountCents,
      refundedCents: refunded,
      refundedAt: refunded > 0 ? parseAiTime(json['refunded_at']) : null,
      originalAmountCents: discount.originalCents,
      discountCents: discount.discountCents,
      occurredAt: occurred,
      merchant: (json['merchant'] ?? '').toString(),
      note: (json['note'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      category: json['category']?.toString(),
      tags: [
        for (final t in (json['tags'] as List? ?? const []))
          if (t != null && t.toString().trim().isNotEmpty) t.toString(),
      ],
      account: json['account']?.toString(),
      member: json['member']?.toString(),
      imageIndexes: [
        for (final i in (json['image_indexes'] as List? ?? const []))
          if (i is num) i.toInt(),
      ],
      refundOf: (json['refund_of'] as num?)?.toInt(),
      confidence: (json['confidence'] as num?)?.toDouble(),
      reason: (json['reason'] ?? '').toString(),
      amountCheck: AmountCheck.fromJson(json['amount_check']),
    );
  }
}

/// 只有一笔消费、其余全是它的退款时，把退款并进这一笔（[AiRecognizeDraft.refundedCents]），
/// 这样能直接进确认页。旧服务端仍会把退款拆成单独的草稿。
List<AiRecognizeDraft> foldSameOrderRefunds(List<AiRecognizeDraft> drafts) {
  final main = drafts.indexWhere((d) => d.type == 'expense');
  if (main < 0 || drafts.length < 2) return drafts;
  final d = drafts[main];
  final refunds = [for (var i = 0; i < drafts.length; i++) if (i != main) drafts[i]];
  if (refunds.any((r) => r.type != 'refund' || r.refundOf != main)) return drafts;
  final total = refunds.fold<int>(d.refundedCents, (sum, r) => sum + r.amountCents);
  if (total > d.amountCents) return drafts;
  return [
    AiRecognizeDraft(
      type: d.type,
      amountCents: d.amountCents,
      originalAmountCents: d.originalAmountCents,
      discountCents: d.discountCents,
      refundedCents: total,
      refundedAt: d.refundedAt ?? refunds.map((r) => r.occurredAt).nonNulls.firstOrNull,
      occurredAt: d.occurredAt,
      merchant: d.merchant,
      note: d.note,
      title: d.title,
      category: d.category,
      tags: d.tags,
      account: d.account,
      member: d.member,
      imageIndexes: {...d.imageIndexes, for (final r in refunds) ...r.imageIndexes}.toList(),
      confidence: d.confidence,
      reason: d.reason,
      amountCheck: d.amountCheck,
    ),
  ];
}

class AiRecognizeResponse {
  const AiRecognizeResponse({
    required this.images,
    required this.drafts,
    required this.unassignedImageIndexes,
    this.model = '',
    this.elapsedMs = 0,
    this.zeroAmountDrafts = 0,
    this.sent = const [],
  });

  final List<AiOcrImageInfo> images;
  final List<AiRecognizeDraft> drafts;

  /// AI 认出了账单但没认出金额、因此没有生成草稿的笔数，要告诉用户。
  final int zeroAmountDrafts;

  /// 实际发给 AI 的截图文字（已遮挡），一张图一段，给用户查看用；不写日志、不上传。
  final List<String> sent;
  final List<int> unassignedImageIndexes;
  final String model;
  final int elapsedMs;

  factory AiRecognizeResponse.fromJson(Map<String, dynamic> json) {
    return AiRecognizeResponse(
      images: [
        for (final item in (json['images'] as List? ?? const []))
          if (item is Map) AiOcrImageInfo.fromJson(Map<String, dynamic>.from(item)),
      ],
      drafts: [
        for (final item in (json['drafts'] as List? ?? const []))
          if (item is Map)
            AiRecognizeDraft.fromJson(Map<String, dynamic>.from(item)),
      ],
      unassignedImageIndexes: [
        for (final item in (json['unassigned_image_indexes'] as List? ?? const []))
          if (item is num) item.toInt(),
      ],
      model: (json['model'] ?? '').toString(),
      elapsedMs: (json['elapsed_ms'] as num?)?.toInt() ?? 0,
      zeroAmountDrafts: (json['zero_amount_drafts'] as num?)?.toInt() ?? 0,
      sent: [for (final t in json['sent'] as List? ?? const []) '$t'],
    );
  }
}

/// AI 导入相关的统一异常；[code] 用于界面区分错误类型。
class AiImportException implements Exception {
  const AiImportException(
    this.message, {
    this.code = 'unknown',
    this.statusCode,
    this.ocrImages = const [],
    this.elapsedMs,
  });

  final String message;
  final String code;
  final int? statusCode;
  final List<AiOcrImageInfo> ocrImages;
  final int? elapsedMs;

  bool get isNotConfigured => code == 'ai_not_configured';
  bool get isLlmFailed => code == 'llm_failed';
  bool get isCancelled => code == 'cancelled';
  bool get isUnauthorized => statusCode == 401 || code == 'unauthorized';

  @override
  String toString() => message;
}

/// 外网转发（内网穿透/反向代理）在 AI 处理太久时会主动断开，并返回一个
/// 非 JSON 的 404/502/504 页面。服务端自己的错误都是 JSON，所以「等了很久 +
/// 非 JSON 错误」基本可以判断是中途被转发层断开，而不是服务器版本旧。
const relayCutoffMessage = 'AI 处理时间太长，连接被网络中转断开了，请重试';

bool looksLikeRelayCutoff(int status, Map<String, dynamic>? body, Duration elapsed) =>
    body == null &&
    elapsed >= const Duration(seconds: 15) &&
    (status == 404 || status == 502 || status == 503 || status == 504);
