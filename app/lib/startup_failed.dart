import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// 启动时账本打不开：说清楚账还在、别卸载、怎么办，而不是一直停在启动画面。
///
/// 这时账本和主题都没读出来，所以不用 App 里的任何东西，颜色直接写在这里。
class StartupFailedApp extends StatelessWidget {
  const StartupFailedApp({super.key, required this.error, this.onExit = _exit});

  final Object error;
  final VoidCallback onExit;

  // 界面关掉后进程可能还留着，再点图标还是这一页；要真的退出，下次才会重新打开账本。
  static void _exit() => exit(0);

  @override
  Widget build(BuildContext context) {
    const ink = Color(0xFF4A3F3A), sub = Color(0xFF6F625B), coral = Color(0xFFFF8A7E);
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        backgroundColor: const Color(0xFFFFF9F2),
        body: SafeArea(
          child: Builder(
            builder: (context) => ListView(
              padding: const EdgeInsets.fromLTRB(24, 72, 24, 24),
              children: [
                const Icon(Icons.menu_book_rounded, size: 44, color: coral),
                const SizedBox(height: 16),
                const Text(
                  '账本没能打开',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: ink),
                ),
                const SizedBox(height: 14),
                const Text(
                  '账本文件还在手机里。\n\n'
                  '1. 先看看手机存储空间是不是满了，清出一些。\n'
                  '2. 点「退出」，再重新打开。\n'
                  '3. 还是不行，不要卸载 App，也不要清除数据，那样账本会真的没了。复制下面的错误信息，反馈给作者。',
                  style: TextStyle(fontSize: 14, height: 1.7, color: ink),
                ),
                const SizedBox(height: 22),
                FilledButton(
                  key: const ValueKey('startup-exit'),
                  onPressed: onExit,
                  style: FilledButton.styleFrom(
                    backgroundColor: coral,
                    foregroundColor: ink,
                    minimumSize: const Size.fromHeight(48),
                  ),
                  child: const Text('退出', style: TextStyle(fontWeight: FontWeight.w800)),
                ),
                const SizedBox(height: 8),
                TextButton(
                  key: const ValueKey('startup-copy'),
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: '$error'));
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已复制')));
                  },
                  child: const Text('复制错误信息', style: TextStyle(color: ink)),
                ),
                const SizedBox(height: 12),
                Text(
                  '$error',
                  maxLines: 8,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 11, color: sub),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
