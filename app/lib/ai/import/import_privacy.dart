import 'import_file.dart';

/// 账单文件里谁是人、谁是店，文字规则分不出来，要看是哪一列、哪种交易。
/// 这里只负责找出名字，换成代号由 `PrivacyMask` 做，和截图识别是同一套。

final _partyHeader = RegExp(
  r'^(?:交易对方|交易对手|对手方|对手户名|对方|对方名称|对方名字|收/?付款方|收付款人|商户/对方|交易方)$',
);
final _personHeader = RegExp(
  r'^(?:对方户名|对方姓名|对方昵称|对方账户名|收款人|付款人|收款人姓名|付款人姓名|收件人|收货人|联系人|姓名|户名|昵称|微信昵称|成员|记账人|经手人|使用人)$',
);
final _accountHeader = RegExp(r'^(?:对方账号|对方账户|收款账号|付款账号|联系方式|微信号)$');
final _typeHeader = RegExp(r'^(?:交易类型|类型|交易分类|分类|类别|摘要|交易摘要|用途|交易方式)$');
final _noteHeader = RegExp(r'^(?:商品|商品说明|商品名称|交易说明|说明|备注|附言)$');

final _transfer = RegExp('转账|红包|群收款|AA收款|亲属卡|亲情卡|亲友|代付|汇款|转入|转出|借款');
final _transferNote = RegExp('^(?:微信)?转账|^转给|^付给|^收到转账');
final _qr = RegExp('二维码|收钱码|收款码');

/// 表格上方的「微信昵称：[王小橙]」「姓名：王小橙」。
final _owner = RegExp(r'^(?:微信昵称|昵称|真实姓名|姓名|户名|账户名|客户名称|客户姓名|持卡人)\s*[:：]?\s*\[?([^\],，\[]*)\]?$');

/// 明显是机构。转账、红包里昵称什么样的都有，只认这些才放过。
final _company = RegExp(
  r'公司|超市|商店|商行|商贸|餐厅|餐饮|饭店|药房|药店|医院|有限|旗舰|便利|银行|基金|证券|保险|集团|物业|酒店|学校|大学|幼儿园|科技|网络'
  r'|咖啡|奶茶|火锅|美团|京东|淘宝|天猫|拼多多|饿了么|滴滴|抖音|支付宝|微信|余额宝|零钱通|信用卡|平台|官方|(?:店|馆|铺|超市|商城)$',
);

/// 小店也常用个人收款码：名字里带这些字的按店处理，好让 AI 分得出类。
final _shop = RegExp(
  '[店馆铺坊屋吧厅楼阁轩记城社摊堂园餐饭菜面粉粥饼包鸡鸭鱼肉虾蟹果蔬鲜食酒茶饮奶烤煮锅串米油盐药诊洗修车电网书花宠发衣鞋布]|小吃|快递|停车|便民|超市|文具|五金|早点|家政',
);

const _brands = {
  '王老吉', '周黑鸭', '李宁', '安踏', '杨国福', '张小泉', '周大福', '周大生', '周六福', '周生生', '江小白', '许留山',
  '鲍师傅', '康师傅', '高德', '万达', '华为', '金拱门', '马应龙', '陶陶居', '方太', '余额宝',
};

final _surnamed = RegExp(
  '^(?:欧阳|上官|司马|诸葛|皇甫|尉迟|公孙|慕容|司徒|夏侯|东方|令狐|'
  '[赵钱孙李周吴郑王冯陈褚卫蒋沈韩杨朱秦尤许何吕施张孔曹严华金魏陶姜戚谢邹喻柏窦章苏潘葛范彭鲁韦马方俞任袁柳史唐费岑薛雷贺倪汤滕殷罗毕郝邬安常乐于傅康伍余元顾孟黄穆萧尹姚邵汪祁毛禹狄贝臧计成戴谈宋茅庞熊纪舒屈项祝董梁杜阮蓝闵季贾江童颜郭梅盛林钟徐邱骆高夏蔡田樊胡凌霍万支柯管卢莫房解应宗丁宣邓单洪左石崔吉龚程邢裴陆荣翁段侯武刘景龙叶黎白蒲赖卓蔺屠乔阴翟谭姬申冉桂牛寿边燕冀尚农温庄晏柴瞿阎连习艾向古易廖庾终步都耿满匡国文寇广东欧师巩聂冷辛简饶曾沙鞠关游权覃])'
  r'\p{Script=Han}{1,2}$',
  unicode: true,
);

/// 看起来是「姓 + 一两个字」的中文名。这样的名字夹在一句话里也要遮。
bool looksLikeFullName(String s) => _surnamed.hasMatch(s) && !_brands.contains(s);

bool _blank(String s) => s.isEmpty || !s.contains(RegExp(r'\p{L}|\p{So}', unicode: true));

/// 找出文件里的人名、昵称和对方账号。[known] 是账本里的分类、账户等名称，和它们同名的不算。
Set<String> importPeople(ImportFile file, {Set<String> known = const {}}) {
  final out = <String>{};
  final common = {...known};
  void add(String raw) {
    // 「收款人：李小团」只要冒号后面的。
    final name = raw.split(RegExp('[:：]')).last.trim();
    if (_blank(name) || name.runes.length < 2 || name.length > 60) return;
    out.add(name);
    // 「橙子(*小团)」里前面那段也会单独出现。
    final head = name.split(RegExp('[(（]')).first.trim();
    if (head != name && head.runes.length >= 2 && !_blank(head)) out.add(head);
  }

  for (final table in file.tables) {
    var party = const <int>[], person = const <int>[], account = const <int>[], type = const <int>[], note = const <int>[];
    var found = false;
    for (final (i, row) in table.rows.indexed) {
      if (!found) {
        for (final (j, cell) in row.indexed) {
          final m = _owner.firstMatch(cell.trim());
          if (m == null) continue;
          final value = m.group(1)!.trim();
          if (value.isNotEmpty) {
            add(value);
          } else if (!cell.contains('[') && row.where((c) => c.trim().isNotEmpty).length <= 4 && j + 1 < row.length) {
            add(row[j + 1]);
          }
        }
        if (i > 60) continue;
        final heads = [for (final c in row) c.replaceAll(RegExp(r'\s|[（(].*[）)]'), '')];
        List<int> at(RegExp re) => [for (final (j, h) in heads.indexed) if (re.hasMatch(h)) j];
        final columns = [at(_partyHeader), at(_personHeader), at(_accountHeader)];
        // 「姓名：王小橙」那种说明行也有一格对得上，至少三列才算表头。
        if (heads.where((h) => h.isNotEmpty).length < 3 || columns.every((c) => c.isEmpty)) continue;
        [party, person, account] = columns;
        type = at(_typeHeader);
        note = at(_noteHeader);
        common.addAll([for (final c in row) c.trim()]);
        found = true;
        continue;
      }
      String cell(int j) => j < row.length ? row[j].trim() : '';
      for (final j in account) {
        add(cell(j));
      }
      for (final j in person) {
        if (!_company.hasMatch(cell(j))) add(cell(j));
      }
      if (party.isEmpty) continue;
      final kind = [for (final j in type) cell(j)].join(' ');
      common.addAll([for (final j in type) cell(j)]);
      final transfer = _transfer.hasMatch(kind) || note.any((j) => _transferNote.hasMatch(cell(j)));
      final qr = _qr.hasMatch(kind) || note.any((j) => _qr.hasMatch(cell(j)));
      for (final j in party) {
        final v = cell(j);
        if (_company.hasMatch(v)) continue;
        if (transfer || v.contains('*') || (qr && !_shop.hasMatch(v))) {
          add(v);
        } else if ((qr || type.isEmpty) && looksLikeFullName(v)) {
          add(v);
        }
      }
    }
  }
  return out.difference(common);
}

final _nameWords = RegExp(
  '微信支付|微信|支付宝|京东|淘宝|天猫|拼多多|美团|抖音|银行|信用卡|储蓄卡|随手记|钱迹|鲨鱼记账|一木记账|挖财|账单|明细|流水|交易|对账单|记账|导出|支出|收入|报销',
);

/// 文件名里常有姓名、手机号。只留看得出来源的词和扩展名。
String safeFileName(String name) {
  final ext = RegExp(r'\.[A-Za-z0-9]{1,5}$').firstMatch(name)?.group(0) ?? '';
  final words = {for (final m in _nameWords.allMatches(name)) m.group(0)!}.join();
  return '${words.isEmpty ? '文件' : words}$ext';
}

final _word = RegExp('[0-9A-Za-z*@._-]');

/// 截到 [max] 个字以内，不把号码或名字从中间切开：剩下半截就认不出来、遮不住了。
String clipPrivate(String text, int max, Set<String> people, {String suffix = '…'}) {
  if (text.length <= max) return text;
  var end = max;
  for (final name in people) {
    final from = max - name.length;
    final at = text.indexOf(name, from < 0 ? 0 : from);
    if (at >= 0 && at < max && at + name.length > end) end = at + name.length;
  }
  if (_word.hasMatch(text[end - 1])) {
    while (end < text.length && end < max + 60 && _word.hasMatch(text[end])) {
      end++;
    }
  }
  // 不切断表情这类占两个编码单元的字。
  if (end < text.length && (text.codeUnitAt(end) & 0xfc00) == 0xdc00) end++;
  return end >= text.length ? text : '${text.substring(0, end)}$suffix';
}
