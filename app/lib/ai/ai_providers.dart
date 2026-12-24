import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'ai_import_api.dart';

/// AI 识别 API 工厂；测试通过 override 注入假服务端。
final aiImportApiFactoryProvider = Provider<AiImportApiFactory>(
  (ref) => const HttpAiImportApiFactory(),
);
