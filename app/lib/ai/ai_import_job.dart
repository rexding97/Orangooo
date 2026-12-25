import 'dart:async';

import 'dart:ui' show Rect;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:path/path.dart' as p;

import '../data/ledgers/ledger_providers.dart';
import '../data/providers.dart';
import '../sync/sync_providers.dart';
import '../core/services/gallery_service.dart';
import '../core/theme/theme_controller.dart';
import 'ai_channel.dart';
import 'ai_context_builder.dart';
import 'ai_draft_resolver.dart';
import 'ai_draft_store.dart';
import 'ai_image_preparer.dart';
import 'ai_import_api.dart';
import 'ai_import_models.dart';
import 'ai_server.dart';
import 'brain/ai_brain.dart';
import 'brain/amount_check.dart';
import 'ai_providers.dart';
import 'local_ocr_service.dart';

/// 识别时怎么判断笔数。入口只有一个，默认 [auto]；判断错了用户可以在结果页一键改判。
enum AiImportMode {
  /// 默认当成一笔，有明确证据才拆成多笔。
  auto,

  /// 用户点了「其实是同一笔」：只出 1 条草稿。
  single,

  /// 用户点了「拆成多笔」：按多笔拆分分组。
  batch;

  /// 一次最多选多少张图。
  static const int maxImages = 30;
}

enum AiJobStatus { queued, preparing, uploading, recognizing, ready, failed }

/// 和已有账单疑似重复的信息。
class AiDuplicateMatch {
  const AiDuplicateMatch({
    required this.billId,
    required this.title,
    required this.amountCents,
    required this.occurredAt,
    required this.strong,
    required this.reason,
    this.memberName,
  });

  final int billId;
  final String title;
  final int amountCents;
  final DateTime occurredAt;

  /// 强匹配（同一张截图已记过 / 金额和时间完全一样）：默认不保存。
  final bool strong;
  final String reason;
  final String? memberName;
}

/// 金额在原图上的位置，给用户对照用。
class AmountShot {
  const AmountShot({required this.image, required this.text, required this.box});

  /// 第几张图，从 0 数。
  final int image;

  /// 本机认出来的字。
  final String text;

  /// 在原图里的像素位置。
  final Rect box;

  /// 按核对结果里的出处取出位置；没有本机认字的位置时为空。
  static List<AmountShot> of(AmountCheck? check, List<List<OcrRow>> rows) => [
    for (final s in check?.sources ?? const <LineRef>[])
      if (s.image < rows.length && s.line <= rows[s.image].length)
        AmountShot(
          image: s.image,
          text: rows[s.image][s.line - 1].text,
          box: rows[s.image][s.line - 1].box,
        ),
  ];

  Map<String, dynamic> toJson() => {
    'image': image,
    'text': text,
    'box': [box.left, box.top, box.right, box.bottom],
  };

  static AmountShot? fromJson(Object? raw) => switch (raw) {
    {
      'image': final int image,
      'text': final String text,
      'box': [final num l, final num t, final num r, final num b],
    } =>
      AmountShot(
        image: image,
        text: text,
        box: Rect.fromLTRB(l.toDouble(), t.toDouble(), r.toDouble(), b.toDouble()),
      ),
    _ => null,
  };
}

/// 一条可编辑的草稿（识别结果解析到本地分类/账户后的状态）。
class AiDraftState {
  AiDraftState({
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
    this.categoryId,
    this.categoryPath,
    this.tagIds = const [],
    this.tagNames = const [],
    this.accountId,
    this.accountName,
    this.memberId,
    this.memberName,
    this.imageIndexes = const [],
    this.refundOf,
    this.reason = '',
    this.amountCheck,
    this.original = const {},
  });

  String type;
  int amountCents;

  /// 优惠前原价 / 优惠金额（分，仅支出）。
  int originalAmountCents;
  int discountCents;

  /// 截图上已经退到账的金额（分）；保存账单时另记一笔退款。
  int refundedCents;
  DateTime? refundedAt;
  DateTime? occurredAt;
  String merchant;
  String note;
  String title;
  int? categoryId;
  String? categoryPath;
  List<int> tagIds;
  List<String> tagNames;
  int? accountId;
  String? accountName;
  int? memberId;
  String? memberName;
  List<int> imageIndexes;
  int? refundOf;
  String reason;

  /// 金额核对结果；没有截图文字可核对时为 null。
  final AmountCheck? amountCheck;

  List<AmountShot> amountShots = const [];

  /// 用户点过「金额没错」，或自己改过金额。
  bool amountConfirmed = false;

  /// 金额还没核对，不能直接保存。
  bool get needsAmountConfirm => !amountConfirmed && amountCheck?.level == AmountCheckLevel.block;

  /// AI 当时填的内容，保存账单后留作每日总结的对比基准。
  final Map<String, String> original;

  /// 用户勾了「记住这家店」。
  bool remember = false;

  /// 疑似重复的已有账单，最像的在前。
  List<AiDuplicateMatch> duplicates = const [];
  AiDuplicateMatch? get duplicate => duplicates.firstOrNull;

  /// 用户（或强重复时默认）选择不保存这条。
  bool skip = false;

  /// 存到本机用。分类、账户等只存名字，读回来时重新对上本地的；重复账单也重新查。
  Map<String, dynamic> toJson() => {
    'type': type,
    'amount_cents': amountCents,
    'original_amount_cents': originalAmountCents,
    'discount_cents': discountCents,
    'refunded_cents': refundedCents,
    'refunded_at': refundedAt?.toIso8601String(),
    'occurred_at': occurredAt?.toIso8601String(),
    'merchant': merchant,
    'note': note,
    'title': title,
    'category': categoryPath,
    'tags': tagNames,
    'account': accountName,
    'member': memberName,
    'image_indexes': imageIndexes,
    'refund_of': refundOf,
    'reason': reason,
    'amount_check': amountCheck?.toJson(),
    'amount_shots': [for (final s in amountShots) s.toJson()],
    'amount_confirmed': amountConfirmed,
    'remember': remember,
    'original': original,
  };
}

/// 一次 AI 识别任务。识别在后台跑，用户可以离开页面做别的事，回来再确认草稿。
class AiJob {
  AiJob({required this.id, required this.imagePaths, this.mode = AiImportMode.auto,
    DateTime? createdAt,
    List<int?>? originals,
  })
    : createdAt = createdAt ?? DateTime.now(),
      originals = originals ?? [for (final path in imagePaths) GalleryService.originalOf(path)];

  final int id;
  AiImportMode mode;
  List<String> imagePaths;

  /// 每张图在手机相册里的编号，和 [imagePaths] 一一对应；不知道的为 null。
  final List<int?> originals;
  final DateTime createdAt;

  AiJobStatus status = AiJobStatus.queued;
  String progressText = '排队中…';
  double? progressValue;

  AiRecognizeResponse? response;
  String errorCode = '';
  String errorMessage = '';
  List<AiOcrImageInfo> ocrImages = const [];

  /// 认出了账单但没认出金额的笔数。
  int zeroAmountDrafts = 0;

  /// 实际发给 AI 的截图文字，一张图一段，给用户查看；只在内存里，不写进文件。
  List<String> sent = const [];

  /// 用户说「先留着」，或重启后读回来的：主页合成一行「有 N 笔待核对」。
  bool parked = false;

  /// 已经存到本机，重启不丢。
  bool stored = false;

  /// 「先存其他的」时已经存下的账单，查重时不算。
  Set<int> savedBillIds = {};

  /// 查过重复；第一次查到明显重复时默认不保存，之后听用户的。
  bool duplicatesChecked = false;

  /// 识别结果解析成的可编辑草稿，离开页面再回来编辑不丢。
  List<AiDraftState>? drafts;
  List<int>? unassigned;

  /// 草稿页正在显示这个任务（完成时不再弹「识别好了」提示）。
  bool viewing = false;

  bool get running =>
      status == AiJobStatus.preparing ||
      status == AiJobStatus.uploading ||
      status == AiJobStatus.recognizing;

  bool get active => status == AiJobStatus.queued || running;

  String get _key => '${createdAt.microsecondsSinceEpoch}';

  /// 每次重试/取消递增，旧的运行结果作废。
  int _generation = 0;
  AiImportApi? _api;
  bool _cancelled = false;
}

/// 识别任务事件：任务完成/失败时通知界面（主页据此弹提示）。
class AiJobEvent {
  const AiJobEvent(this.jobId, this.status);
  final int jobId;
  final AiJobStatus status;
}

/// 管理所有 AI 识别任务；同一时间最多跑 2 个（与服务端并发上限一致），其余排队。
class AiJobsController extends Notifier<List<AiJob>> {
  static const int maxRunning = 2;

  int _nextId = 1;
  bool _disposed = false;

  /// 与 state 同步的任务列表（dispose 时不能再读 state）。
  final List<AiJob> _tracked = <AiJob>[];
  final StreamController<AiJobEvent> _events =
      StreamController<AiJobEvent>.broadcast();

  Stream<AiJobEvent> get events => _events.stream;

  AiDraftStore? _store;

  /// 上次留下的读完了没有。
  Future<void> restored = Future.value();

  @override
  List<AiJob> build() {
    _store = AiDraftStore(ref.read(mediaStoreProvider).rootDir);
    restored = Future.microtask(_restore);
    ref.onDispose(() {
      _disposed = true;
      for (final job in _tracked) {
        job._cancelled = true;
        job._api?.close();
      }
      _events.close();
    });
    return const [];
  }

  AiJob? byId(int id) {
    for (final j in state) {
      if (j.id == id) return j;
    }
    return null;
  }

  /// 读回上次还没确认的草稿。
  Future<void> _restore() async {
    if (_disposed) return;
    for (final (:key, :json) in _store!.readAll()) {
      try {
        if ((json['drafts'] as List).isEmpty) {
          _store!.delete(key);
          continue;
        }
        final job = await _readJob(key, json);
        if (_disposed) return;
        if (state.any((j) => j._key == key)) continue;
        _tracked.add(job);
        state = [...state, job];
      } catch (_) {
        // 这一份读不出来，不影响其他的。
      }
    }
  }

  Future<AiJob> _readJob(String key, Map<String, dynamic> json) async {
    final raw = [for (final d in json['drafts'] as List) Map<String, dynamic>.from(d as Map)];
    final job = AiJob(
      id: _nextId++,
      imagePaths: [for (final n in json['images'] as List) _store!.imagePath(key, '$n')],
      mode: AiImportMode.values.asNameMap()['${json['mode']}'] ?? AiImportMode.auto,
      createdAt: DateTime.fromMicrosecondsSinceEpoch(int.parse(key)),
      originals: (json['originals'] as List?)?.cast<int?>(),
    );
    final drafts = await resolveAiDrafts(
      ref.read(appDatabaseProvider),
      [for (final d in raw) AiRecognizeDraft.fromJson(d)],
      myMemberUuid: ref.read(ledgerIdentityProvider).memberUuid,
      imageCount: job.imagePaths.length,
      foldRefunds: false,
    );
    for (final (i, d) in drafts.indexed) {
      d
        ..amountShots = [
          for (final s in raw[i]['amount_shots'] as List? ?? const []) ?AmountShot.fromJson(s),
        ]
        ..amountConfirmed = raw[i]['amount_confirmed'] == true
        ..remember = raw[i]['remember'] == true;
      d.original
        ..clear()
        ..addAll(Map<String, String>.from(raw[i]['original'] as Map? ?? const {}));
    }
    return job
      ..status = AiJobStatus.ready
      ..parked = true
      ..stored = true
      ..zeroAmountDrafts = json['zero_amount_drafts'] as int? ?? 0
      ..savedBillIds = {...(json['saved_bill_ids'] as List? ?? const []).cast<int>()}
      ..drafts = drafts
      ..unassigned = [...(json['unassigned'] as List? ?? const []).cast<int>()];
  }

  /// 刚识别好：截图另存一份，再把草稿写下来。
  Future<void> _keep(AiJob job, int gen) async {
    if (job.drafts?.isEmpty ?? true) return save(job.id);
    try {
      final paths = await _store!.keepImages(job._key, job.imagePaths);
      if (_stale(job, gen)) {
        if (byId(job.id) == null) _store!.delete(job._key);
        return;
      }
      job.imagePaths = List.unmodifiable(paths);
      job.stored = true;
      save(job.id);
    } catch (_) {
      // 存不下（空间不够等）就和以前一样只留在内存里。
    }
  }

  /// 把草稿现在的样子写到本机；草稿页每次改动后调用。
  void save(int id) {
    final job = byId(id);
    final drafts = job?.drafts;
    if (job == null || drafts == null || !job.stored) return;
    try {
      _store!.write(job._key, {
        'mode': job.mode.name,
        'images': [for (final path in job.imagePaths) p.basename(path)],
        'originals': job.originals,
        'zero_amount_drafts': job.zeroAmountDrafts,
        'saved_bill_ids': job.savedBillIds.toList(),
        'unassigned': job.unassigned ?? const [],
        'drafts': [for (final d in drafts) d.toJson()],
      });
    } catch (_) {
      // 空间不够等：内存里的草稿照常用。
    }
  }

  void _forget(AiJob job) {
    try {
      _store!.delete(job._key);
    } catch (_) {
      // 删不掉的下次打开还会出现，可以再丢弃一次。
    }
  }

  /// 先不处理，留在主页「有 N 笔待核对」里。
  void park(int id) {
    byId(id)?.parked = true;
    save(id);
    _touch();
  }

  void _touch() => state = List<AiJob>.of(state);

  /// 新建任务并开始（或排队）识别，返回任务 id。
  int start(List<String> imagePaths) {
    final job = AiJob(
      id: _nextId++,
      imagePaths: List<String>.unmodifiable(imagePaths),
    );
    _tracked.add(job);
    state = [...state, job];
    _pump();
    return job.id;
  }

  /// 失败后重试；传 [mode] 表示用户改判了笔数，按新的方式重新识别。
  void retry(int id, {AiImportMode? mode}) {
    final job = byId(id);
    if (job == null || job.active) return;
    if (mode != null) job.mode = mode;
    job._generation++;
    job._cancelled = false;
    job.status = AiJobStatus.queued;
    job.progressText = '排队中…';
    job.progressValue = null;
    job.response = null;
    job.errorCode = '';
    job.errorMessage = '';
    job.ocrImages = const [];
    job.drafts = null;
    job.unassigned = null;
    job.duplicatesChecked = false;
    job.parked = false;
    _touch();
    _pump();
  }

  /// 取消（识别中）或丢弃（已完成）任务。
  void remove(int id) {
    final job = byId(id);
    if (job == null) return;
    job._generation++;
    job._cancelled = true;
    job._api?.close();
    job._api = null;
    _tracked.remove(job);
    _forget(job);
    state = [
      for (final j in state)
        if (j.id != id) j,
    ];
    _pump();
  }

  void setViewing(int id, bool viewing) {
    if (_disposed) return;
    final job = byId(id);
    if (job == null) return;
    job.viewing = viewing;
  }

  /// 草稿页编辑草稿后调用，让主页的任务条刷新。
  void notifyChanged(int id) {
    save(id);
    _touch();
  }

  /// 把识别结果解析成可编辑的草稿，图片归到各条草稿里。
  Future<void> _resolve(
    AiJob job,
    int gen,
    AiRecognizeResponse resp,
    List<List<OcrRow>> rows,
  ) async {
    final total = job.imagePaths.length;
    final drafts = await resolveAiDrafts(
      ref.read(appDatabaseProvider),
      resp.drafts,
      myMemberUuid: ref.read(ledgerIdentityProvider).memberUuid,
      imageCount: total,
    );
    if (_stale(job, gen)) return;
    final used = {for (final d in drafts) ...d.imageIndexes};
    final unassigned = [
      for (final i in resp.unassignedImageIndexes)
        if (i >= 0 && i < total && used.add(i)) i,
      for (var i = 0; i < total; i++)
        if (used.add(i)) i,
    ];
    // 单笔记账（或批量只识别出一条账单）：所有图片都属于这一笔，没归进去的也并进来。
    final singleBill =
        job.mode == AiImportMode.single || (drafts.length == 1 && drafts.first.type != 'refund');
    if (singleBill && drafts.isNotEmpty) {
      drafts.first.imageIndexes = [...drafts.first.imageIndexes, ...unassigned];
      unassigned.clear();
    }
    for (final d in drafts) {
      d.amountShots = AmountShot.of(d.amountCheck, rows);
    }
    job
      ..zeroAmountDrafts = resp.zeroAmountDrafts
      ..sent = resp.sent
      ..drafts = drafts
      ..unassigned = unassigned;
  }

  void _pump() {
    var running = state.where((j) => j.running).length;
    for (final job in state) {
      if (running >= maxRunning) break;
      if (job.status != AiJobStatus.queued) continue;
      running++;
      job.status = AiJobStatus.preparing;
      job.progressText = '正在准备图片…';
      unawaited(_run(job, job._generation));
    }
  }

  bool _stale(AiJob job, int gen) =>
      _disposed ||
      job._cancelled ||
      job._generation != gen ||
      byId(job.id) == null;

  void _update(AiJob job, int gen, void Function() change) {
    if (_stale(job, gen)) return;
    change();
    _touch();
  }

  Future<void> _run(AiJob job, int gen) async {
    try {
      await ref.read(syncServiceProvider).init();
      if (_stale(job, gen)) return;
      final channel = AiChannelSettings.load(ref.read(sharedPreferencesProvider));
      final paths = job.imagePaths;
      if (paths.isEmpty) {
        throw const AiImportException('没有选择图片', code: 'no_images');
      }
      if (channel.isCustom) {
        if (channel.apiKey.trim().isEmpty ||
            channel.baseUrl.trim().isEmpty ||
            channel.model.trim().isEmpty) {
          throw const AiImportException(
            '请先到「我的 › AI 渠道」填好自己的 AI（Base URL / API Key / 模型）',
            code: 'ai_not_configured',
          );
        }
      } else {
        await ref.read(aiServerProvider).open();
        if (_stale(job, gen)) return;
      }

      // 1) 手机本地 OCR：图片不出手机，只把文字交给 AI。
      List<String>? localTexts;
      final rows = <List<OcrRow>>[];
      if (paths.isNotEmpty) {
        final texts = <String>[];
        var anySuccess = false;
        var anyNonEmpty = false;
        for (var i = 0; i < paths.length; i++) {
          _update(job, gen, () {
            job.status = AiJobStatus.preparing;
            job.progressText = '正在本地识别文字 ${i + 1} / ${paths.length}';
            job.progressValue = paths.isEmpty ? 0 : (i + 1) / paths.length;
          });
          final t = await LocalOcrService.recognize(paths[i]);
          if (_stale(job, gen)) return;
          if (t != null) anySuccess = true;
          if (t != null && t.isNotEmpty) anyNonEmpty = true;
          rows.add(t ?? const []);
          texts.add(rows.last.map((r) => r.text).join('\n'));
        }
        if (anySuccess && anyNonEmpty) localTexts = texts;
      }
      if (_stale(job, gen)) return;

      final identity = ref.read(ledgerIdentityProvider);
      // 2) 组装 context（分类/标签/账户/成员/hints + 模式 + AI 偏好/规则/记忆）。
      final contextMap = await buildAiImportContext(
        ref.read(appDatabaseProvider),
        myMemberUuid: identity.memberUuid,
        ownerUsername: identity.ownerKey,
        relevantTo: localTexts?.join('\n'),
      );
      contextMap['mode'] = job.mode.name;
      if (_stale(job, gen)) return;

      AiRecognizeResponse resp;
      if (channel.isCustom) {
        if (localTexts == null) {
          throw const AiImportException(
            '自己的 AI 渠道需要手机本地 OCR，但当前设备没有识别出文字；可以换用服务器的 AI，或检查图片',
            code: 'local_ocr_unavailable',
          );
        }
        _update(job, gen, () {
          job.status = AiJobStatus.recognizing;
          job.progressText = '自己的 AI 正在理解账单…（共 ${paths.length} 张）';
          job.progressValue = null;
        });
        final client = DirectAiClient(channel);
        try {
          resp = await recognizeTexts(client, context: contextMap, texts: localTexts);
        } finally {
          client.close();
        }
        if (_stale(job, gen)) return;
      } else {
        final server = await ref.read(aiServerProvider).open();
        if (_stale(job, gen)) return;
        final api = ref
            .read(aiImportApiFactoryProvider)
            .create(baseUrl: server.baseUrl, token: server.token);
        job._api = api;
        if (localTexts != null &&
            api is AiTextRecognitionApi &&
            (api as AiTextRecognitionApi).supportsTextRecognition) {
          _update(job, gen, () {
            job.status = AiJobStatus.recognizing;
            job.progressText = 'AI 正在理解账单…（共 ${paths.length} 张）';
            job.progressValue = null;
          });
          resp = await (api as AiTextRecognitionApi).recognizeText(
            context: contextMap,
            texts: localTexts,
            isCancelled: () => _stale(job, gen),
          );
        } else {
          // 回退：非 Android 或本地 OCR 不可用时压缩上传图片，由服务端 OCR。
          final uploads = <AiUploadImage>[];
          for (var i = 0; i < paths.length; i++) {
            _update(job, gen, () {
              job.status = AiJobStatus.preparing;
              job.progressText = '正在压缩图片 ${i + 1} / ${paths.length}';
              job.progressValue = (i + 1) / paths.length;
            });
            try {
              uploads.add(await prepareAiUploadImage(paths[i], index: i));
            } catch (e) {
              throw AiImportException('读取图片失败：$e', code: 'image_read');
            }
            if (_stale(job, gen)) return;
          }
          _update(job, gen, () {
            job.status = AiJobStatus.uploading;
            job.progressText = '正在上传 0 / ${uploads.length}';
            job.progressValue = 0;
          });
          resp = await api.recognize(
            context: contextMap,
            images: uploads,
            onProgress: (sent, total) {
              _update(job, gen, () {
                if (sent >= total) {
                  job.status = AiJobStatus.recognizing;
                  job.progressText = 'AI 正在识别账单…（共 ${uploads.length} 张）';
                  job.progressValue = null;
                } else {
                  job.status = AiJobStatus.uploading;
                  job.progressText = '正在上传 $sent / $total';
                  job.progressValue = total == 0 ? 1 : sent / total;
                }
              });
            },
            isCancelled: () => _stale(job, gen),
          );
        }
        api.close();
        if (job._api == api) job._api = null;
        if (_stale(job, gen)) return;
      }
      await _resolve(job, gen, resp, rows);
      _update(job, gen, () {
        job.response = resp;
        job.status = AiJobStatus.ready;
        job.progressValue = null;
      });
      _emit(job, AiJobStatus.ready);
      unawaited(_keep(job, gen));
    } on AiImportException catch (e) {
      _closeApi(job);
      if (_stale(job, gen) || e.isCancelled) return;
      _update(job, gen, () {
        job.status = AiJobStatus.failed;
        job.errorCode = e.code;
        job.errorMessage = aiErrorMessageFor(e);
        job.ocrImages = e.ocrImages;
        job.progressValue = null;
      });
      _emit(job, AiJobStatus.failed);
    } catch (e) {
      _closeApi(job);
      if (_stale(job, gen)) return;
      _update(job, gen, () {
        job.status = AiJobStatus.failed;
        job.errorCode = 'unknown';
        job.errorMessage = '识别失败：$e';
        job.progressValue = null;
      });
      _emit(job, AiJobStatus.failed);
    } finally {
      if (!_disposed) _pump();
    }
  }

  void _closeApi(AiJob job) {
    job._api?.close();
    job._api = null;
  }

  void _emit(AiJob job, AiJobStatus status) {
    if (!_disposed && !_events.isClosed) {
      _events.add(AiJobEvent(job.id, status));
    }
  }
}

String aiErrorMessageFor(AiImportException e) {
  switch (e.code) {
    case 'ai_not_configured':
      return '服务器还没配置 AI（需要配置 DeepSeek）；也可以到「我的 › AI 渠道」改用自己的 AI';
    case 'llm_failed':
      return 'AI 识别失败，可以查看 OCR 原文后重试';
    case 'not_logged_in':
      return '请先登录账号，或到「我的 › AI 渠道」改用自己的 AI';
    case 'local_ocr_unavailable':
      return '自己的 AI 渠道需要手机本地 OCR，但当前没有识别出文字；可换用服务器的 AI，或检查图片';
    case 'not_supported':
      return '服务器版本太旧，还不支持本地 OCR 文字识别，请更新服务端';
    case 'unauthorized':
      return '登录已过期，请到「我的 › 账号」重新登录';
    case 'too_large':
      return '图片太多或太大，请减少图片数量后重试';
    case 'timeout':
      return '识别超时，请稍后重试';
    default:
      return e.message;
  }
}

final aiJobsProvider = NotifierProvider<AiJobsController, List<AiJob>>(
  AiJobsController.new,
);
