import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/services/app_news.dart';
import '../../core/widgets/candy_widgets.dart';
import '../ledgers/ledger_widgets.dart';
import 'note_body.dart';

/// 作者发的公告。打开这一页就算都看过了。
class NoticesPage extends ConsumerStatefulWidget {
  const NoticesPage({super.key});

  @override
  ConsumerState<NoticesPage> createState() => _NoticesPageState();
}

class _NoticesPageState extends ConsumerState<NoticesPage> {
  late final AppNews _news = ref.read(appNewsProvider);

  /// 刚进来时没看过的；标成看过以后，这一页上的「新」还留着。
  final _fresh = <String>{};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _news.load();
      if (_news.feed == null) await _news.check();
      if (!mounted) return;
      setState(() => _fresh.addAll([for (final n in _news.unread) n.id]));
      await _news.markNoticesRead();
    });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _news,
    builder: (context, _) => LedgerPageShell(
      title: '公告',
      children: [
        if (_news.notices.isEmpty)
          StatusBlock(
            icon: Icons.campaign_outlined,
            title: _news.checking
                ? '正在看…'
                : _news.checkError.isNotEmpty
                ? _news.checkError
                : '还没有公告',
            text: '有要告诉大家的事会写在这里。',
          ),
        for (final n in _news.notices)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: LedgerCard(
              key: ValueKey('notice-${n.id}'),
              highlight: _fresh.contains(n.id),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(child: CardTitle(n.title)),
                      if (_fresh.contains(n.id)) const CandyTag('新'),
                    ],
                  ),
                  BodyText(n.date),
                  NoteBody(n.body),
                ],
              ),
            ),
          ),
      ],
    ),
  );
}
