import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/ledgers/ledger_providers.dart';
import '../data/providers.dart';
import '../sync/sync_providers.dart';
import '../core/theme/theme_controller.dart';
import 'ai_channel.dart';
import 'ai_context_builder.dart';
import 'ai_image_preparer.dart';
import 'ai_import_api.dart';
import 'ai_import_models.dart';
import 'ai_server.dart';
import 'brain/ai_brain.dart';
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

  /// AI 当时填的内容，保存账单后留作每日总结的对比基准。
  final Map<String, String> original;

  /// 用户勾了「记住这家店」。
  bool remember = false;

  /// 疑似重复的已有账单；null 表示没发现重复。
  AiDuplicateMatch? duplicate;

  /// 用户（或强重复时默认）选择不保存这条。
  bool skip = false;
}

/// 一次 AI 识别任务。识别在后台跑，用户可以离开页面做别的事，回来再确认草稿。
class AiJob {
  AiJob({required this.id, required this.imagePaths, this.mode = AiImportMode.auto})
    : createdAt = DateTime.now();

  final int id;
  AiImportMode mode;
  final List<String> imagePaths;
  final DateTime createdAt;

  AiJobStatus status = AiJobStatus.queued;
  String progressText = '排队中…';
  double? progressValue;

  AiRecognizeResponse? response;
  String errorCode = '';
  String errorMessage = '';
  List<AiOcrImageInfo> ocrImages = const [];

  /// 草稿页把识别结果解析成可编辑草稿后存在这里，离开页面再回来编辑不丢。
  List<AiDraftState>? drafts;
  List<int>? unassigned;

  /// 草稿页正在显示这个任务（完成时不再弹「识别好了」提示）。
  bool viewing = false;

  bool get running =>
      status == AiJobStatus.preparing ||
      status == AiJobStatus.uploading ||
      status == AiJobStatus.recognizing;

  bool get active => status == AiJobStatus.queued || running;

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

  @override
  List<AiJob> build() {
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
    state = [
      for (final j in state)
        if (j.id != id) j,
    ];
    _pump();
  }

  void setViewing(int id, bool viewing) {
    final job = byId(id);
    if (job == null) return;
    job.viewing = viewing;
  }

  /// 草稿页编辑草稿后调用，让主页的任务条刷新。
  void notifyChanged() => _touch();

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

      // 1) 手机本地 OCR（Android ML Kit）：图片不出手机，只把文字交给 AI。
      List<String>? localTexts;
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
          final t = await LocalOcrService.recognizeText(paths[i]);
          if (_stale(job, gen)) return;
          if (t != null) anySuccess = true;
          if (t != null && t.trim().isNotEmpty) anyNonEmpty = true;
          texts.add((t ?? '').trim());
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
      _update(job, gen, () {
        job.response = resp;
        job.status = AiJobStatus.ready;
        job.progressValue = null;
      });
      _emit(job, AiJobStatus.ready);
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
