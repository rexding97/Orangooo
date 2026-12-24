import 'package:material_ui/material_ui.dart';

import '../../data/database/tables.dart';
import '../icons/category_icon.dart';

String accountKindLabel(AccountKind kind) {
  switch (kind) {
    case AccountKind.wechat:
      return '微信';
    case AccountKind.alipay:
      return '支付宝';
    case AccountKind.debit:
      return '储蓄卡';
    case AccountKind.credit:
      return '信用卡';
    case AccountKind.cash:
      return '现金';
    case AccountKind.other:
      return '其他';
  }
}

String accountKindAsset(AccountKind kind) => 'assets/icons/account-${kind.name}.svg';

/// 启动时一起预加载，第一帧就有图。
final List<String> accountKindAssets = [for (final kind in AccountKind.values) accountKindAsset(kind)];

/// 账户的小图标：和分类图标一个画风，自带圆底，不用再套底色。
///
/// 给了 [colorSlot]（账户自己的颜色）圆底就用它，同类型的几个账户靠颜色分开；
/// 不给就是这个类型默认的颜色。
class AccountKindIcon extends StatelessWidget {
  const AccountKindIcon(this.kind, {super.key, this.size = 24, this.colorSlot});

  /// 可选的颜色数。
  static const int colorCount = 4;

  final AccountKind kind;
  final double size;
  final int? colorSlot;

  @override
  Widget build(BuildContext context) {
    final slot = colorSlot;
    return buildThemedSvgAsset(
      context,
      accountKindAsset(kind),
      size: size,
      variant: slot == null ? '' : 'slot${slot % colorCount}',
      prepare: slot == null ? null : (raw) => raw.replaceAll('--account-bg', '--candy-${slot % colorCount + 1}'),
    );
  }
}
