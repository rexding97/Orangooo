import 'package:material_ui/material_ui.dart';

/// 读取失败时提供当前查询的重试入口，不把异常详情显示给用户。
class LoadFailure extends StatelessWidget {
  const LoadFailure({super.key, required this.message, required this.onRetry});

  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(liveRegion: true, child: Text(message, textAlign: TextAlign.center)),
          TextButton(onPressed: onRetry, child: const Text('重试')),
        ],
      ),
    ),
  );
}
