import 'ai_import_models.dart';
import 'brain/ai_brain.dart';
import 'brain/ai_model.dart';

/// AI 识别 API 契约；测试可注入假实现。
abstract class AiImportApi {
  Future<AiRecognizeResponse> recognize({
    required Map<String, dynamic> context,
    required List<AiUploadImage> images,
    void Function(int uploadedImages, int totalImages)? onProgress,
    bool Function()? isCancelled,
  });

  /// 取消正在进行的请求时调用，强制关闭底层连接。
  void close();
}

/// 可选能力：手机本地 OCR 后只上传脱敏文字。
abstract class AiTextRecognitionApi {
  bool get supportsTextRecognition;
  Future<AiRecognizeResponse> recognizeText({
    required Map<String, dynamic> context,
    required List<String> texts,
    bool Function()? isCancelled,
  });
}

abstract class AiImportApiFactory {
  AiImportApi create({required String baseUrl, required String token});
}

class HttpAiImportApiFactory implements AiImportApiFactory {
  const HttpAiImportApiFactory();

  @override
  AiImportApi create({required String baseUrl, required String token}) =>
      HttpAiImportApi(baseUrl: baseUrl, token: token);
}

/// 家里的服务器：说明书和检查在手机上，服务器只转发给模型；图片只在手机认不出字时才上传。
class HttpAiImportApi implements AiImportApi, AiTextRecognitionApi {
  HttpAiImportApi({required String baseUrl, required String token})
    : _model = ServerAiModel(baseUrl: baseUrl, token: token);

  final ServerAiModel _model;

  @override
  void close() => _model.close();

  @override
  bool get supportsTextRecognition => true;

  @override
  Future<AiRecognizeResponse> recognizeText({
    required Map<String, dynamic> context,
    required List<String> texts,
    bool Function()? isCancelled,
  }) {
    if (isCancelled?.call() == true) {
      throw const AiImportException('已取消', code: 'cancelled');
    }
    return recognizeTexts(_model, context: context, texts: texts);
  }

  @override
  Future<AiRecognizeResponse> recognize({
    required Map<String, dynamic> context,
    required List<AiUploadImage> images,
    void Function(int uploadedImages, int totalImages)? onProgress,
    bool Function()? isCancelled,
  }) async {
    if (isCancelled?.call() == true) {
      throw const AiImportException('已取消', code: 'cancelled');
    }
    final texts = await _model.ocr(images, onProgress: onProgress);
    return recognizeText(context: context, texts: texts, isCancelled: isCancelled);
  }
}
