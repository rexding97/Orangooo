import 'package:material_ui/material_ui.dart';

import '../../data/database/app_database.dart';
import '../theme/app_colors.dart';
import '../theme/app_tints.dart';
import '../utils/account_kind_ui.dart';
import 'candy_widgets.dart';

/// 选账户的底部弹层：账户按图标平铺，一眼能找到，点一个就返回它的 id。
///
/// 取消返回 null。给了 [noneLabel] 会多一个「不选」的格子，点它返回 0。
/// 每个格子的 key 是 `[keyPrefix]<id>`。
Future<int?> showAccountPicker(
  BuildContext context, {
  required String title,
  required List<Account> accounts,
  required String keyPrefix,
  int? selectedId,
  String? noneLabel,
}) {
  return showCandySheet<int>(
    context,
    builder: (ctx) {
      final c = ctx.colors;
      final scale = MediaQuery.textScalerOf(ctx).scale(1).clamp(1.0, 3.0);
      return ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.7),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Text(
                title,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800, color: c.text),
              ),
            ),
            Flexible(
              child: SingleChildScrollView(
                child: LayoutBuilder(
                  builder: (context, box) {
                    const gap = 8.0;
                    final columns = (box.maxWidth / (104 * scale)).floor().clamp(2, 4);
                    final width = (box.maxWidth - gap * (columns - 1)) / columns;
                    return Wrap(
                      spacing: gap,
                      runSpacing: gap,
                      children: [
                        for (final a in accounts)
                          SizedBox(
                            width: width,
                            child: _AccountTile(
                              key: ValueKey('$keyPrefix${a.id}'),
                              icon: AccountKindIcon(a.kind, size: 38, colorSlot: a.colorSlot),
                              name: a.name,
                              note: a.note.trim(),
                              selected: a.id == selectedId,
                              onTap: () => Navigator.of(ctx).pop(a.id),
                            ),
                          ),
                        if (noneLabel != null)
                          SizedBox(
                            width: width,
                            child: _AccountTile(
                              key: ValueKey('${keyPrefix}0'),
                              icon: Container(
                                width: 38,
                                height: 38,
                                decoration: BoxDecoration(color: c.surface2, shape: BoxShape.circle),
                                child: Icon(Icons.block_rounded, size: 19, color: c.text2),
                              ),
                              name: noneLabel,
                              note: '',
                              selected: false,
                              onTap: () => Navigator.of(ctx).pop(0),
                            ),
                          ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      );
    },
  );
}

class _AccountTile extends StatelessWidget {
  const _AccountTile({
    super.key,
    required this.icon,
    required this.name,
    required this.note,
    required this.selected,
    required this.onTap,
  });

  final Widget icon;
  final String name;
  final String note;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Semantics(
      container: true,
      button: true,
      selected: selected,
      child: Material(
        color: selected ? c.pTint : c.surface2.withValues(alpha: 0.5),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: selected ? c.primary : c.border, width: selected ? 1.5 : 1),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                icon,
                const SizedBox(height: 6),
                Text(
                  name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: c.text, height: 1.2),
                ),
                if (note.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    note,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w600, color: c.text2),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
