/// 发给 AI 之前遮住身份信息，AI 回答之后再还原。
///
/// 分三档：
/// 1. 记账用不到的直接略去：收货信息、单号、取件码、证件号；
/// 2. 有用但会暴露身份的换成代号（〔成员1〕〔人名1〕〔地点1〕〔隐私1〕），回来时换回原文；
/// 3. 金额、时间、商户、商品、银行名和卡尾号照常发。
///
/// 对照表只活在一次请求里：每次请求都会把要说的话整段重发、重新编号，所以不用保存，也不写日志。
/// 这是启发式规则，认不出没有标签的人名；靠用户自己填的遮挡词补上。
library;

import '../import/import_privacy.dart' show looksLikeFullName;

String _str(Object? v) => (v ?? '').toString().trim();

/// 称呼不暴露身份，换掉反而让 AI 看不懂「老婆买的」是谁。
const _kinship = {
  '我',
  '爸爸',
  '妈妈',
  '爸',
  '妈',
  '老爸',
  '老妈',
  '父亲',
  '母亲',
  '老公',
  '老婆',
  '丈夫',
  '妻子',
  '先生',
  '太太',
  '爱人',
  '对象',
  '男友',
  '女友',
  '儿子',
  '女儿',
  '宝宝',
  '宝贝',
  '孩子',
  '娃',
  '爷爷',
  '奶奶',
  '外公',
  '外婆',
  '姥姥',
  '姥爷',
  '公公',
  '婆婆',
  '岳父',
  '岳母',
  '哥哥',
  '姐姐',
  '弟弟',
  '妹妹',
  '家人',
  '全家',
  '大家',
  '共同',
  '共用',
  '家庭',
  '其他',
};

final _phoneRe = RegExp(r'(?<!\d)(?:\+?86[ -]?)?1[3-9]\d[ -]?\d{4}[ -]?\d{4}(?!\d)');
final _maskedPhoneRe = RegExp(r'\d{2,3}[ -]?\d{0,4}[*＊]{3,}\d{2,4}');

/// 平台打过码的姓名：「丁**（先生）」「张*」。
final _maskedNameRe = RegExp(r'\p{Script=Han}[*＊]+', unicode: true);
final _idCardRe = RegExp(r'(?<![0-9A-Za-z])\d{17}[0-9Xx](?![0-9A-Za-z])');
final _emailRe = RegExp(r'[A-Za-z0-9._%+*-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+');
final _plateRe = RegExp(r'[京沪粤浙苏皖鲁豫川湘鄂闽赣冀晋陕渝津黑吉辽蒙桂琼贵云藏甘青宁新][A-Z][·. ]?[A-Z0-9]{5,6}(?![A-Z0-9])');
final _groupedCardRe = RegExp(r'(?<!\d)[3-6]\d{3}(?:[ -]\d{4}){3}(?:[ -]?\d{1,3})?(?![\d.])');
final _longTokenRe = RegExp(r'(?<![0-9A-Za-z.])[0-9A-Za-z]{12,}(?![0-9A-Za-z.])');

/// 横线分段的长号码；日期区间和「0571-88886666」这种座机不算。
final _dashedCodeRe = RegExp(
  r'(?<![0-9A-Za-z.\-])(?!20\d{2}-\d{1,2}-\d{1,2}(?!\d))(?!0\d{2,3}-\d{7,8}(?![\d-]))(?=(?:-?\d){12,})\d+(?:-\d+)+(?![0-9A-Za-z.])',
);

/// 「翡翠小区 5-2-301」。
final _unitRe = RegExp(
  r'\p{Script=Han}{2,}?(?:小区|花园|公寓|家园|苑|园|城|府|里|湾|村) ?\d{1,3}-\d{1,2}-\d{2,4}(?![\d-])',
  unicode: true,
);
final _timestampRe = RegExp(
  r'^20\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])(?:[01]\d|2[0-3])[0-5]\d(?:[0-5]\d)?$',
);

/// 单号类：只留标签，AI 还能据此认出这是什么页面。
final _codeLabelRe = RegExp(
  r'((?:订单|交易|商户|商家|支付|流水|运单|快递|物流|转账|凭证|退款|取件|取餐|提货|核销|兑换|验证|参考|票|发票)'
  r'(?:订)?(?:编号|单号|号码|号|码)|券码|卡密|密码|身份证号?|证件号码?)'
  r'([:：\s]*)([0-9A-Za-z*][0-9A-Za-z* \-]{2,}[0-9A-Za-z*])',
);

/// 能对上具体某个人的号码：只在写明是什么号时才遮，光一串数字可能是商品或金额。
const _personalLabel =
    r'(?<![A-Za-z])(微信(?:号|ID)|QQ(?:\s*号码?)?|护照(?:号码?)?|通行证(?:号码?)?|(?:社保|医保|就诊|会员)卡?(?:号码?|编号)|'
    r'(?:病历|门诊|住院|病案|登记)号|(?:用户|客户|会员|用电|用水|燃气)(?:户号|编号)|户号|学号|工号|用户(?:名|ID)|UID|账号)';
// OCR 会把同一个号码拆成多组，每组都很短。前一组已是完整号码时，后面的是金额、日期或用量，不能吞掉。
const _personalValue =
    r'([:：\s]*)(?!\d[\d,]*\.\d|20\d\d-\d\d?-\d)([0-9A-Za-z][0-9A-Za-z_\-]*'
    r'(?:(?<=(?<![0-9A-Za-z])[0-9A-Za-z]{1,5})\s+\d{2,5}(?!\d|[.,:：/\-]\d|\s*[元年月日度]))*)';
final _personalNoRe = RegExp(_personalLabel + _personalValue, caseSensitive: false);
final _personalLabelOnlyRe = RegExp(_personalLabel + r'[\s:：]*$', caseSensitive: false);
final _personalNextRe = RegExp(r'^()' + _personalValue);
final _codeLabelOnlyRe = RegExp(
  r'(?:订单编号|(?:订单|交易|商户|商家|支付|流水|运单|快递|转账)(?:单)?号|取件码|券码|提货码|核销码)[:：]?$',
);
final _codeOnlyRe = RegExp(r'^[0-9A-Za-z\- ]{5,}(?:复制)?$');

final _deliveryLabelRe = RegExp(r'(收货信息|收货地址|收件地址|收件信息|配送地址|寄件地址|寄件信息|送货地址|联系地址|家庭住址)[:：\s]*(.*)$');
final _regionRe = RegExp(r'[省市区县镇乡]|街道|小区');

/// 带门牌的地址；「1号店」「2号线」不算。只许数字两边有空格，免得把同一行后面的内容吞进来。
final _addressRe = RegExp(
  r'\p{Script=Han}{1,}?(?:省|市|区|县|镇|乡|街道|路|街|大道|巷|弄|村|苑|园|小区|公寓|大厦|广场|城|中心|花园)'
  r'[\p{Script=Han}0-9A-Za-z#（）()\-]{0,24}?'
  r' ?[0-9]{1,5}[A-Za-z]? ?(?:号(?!店|线|会员|链接|色|选手)|栋|幢|座|室|单元|弄|房)'
  r'(?:\p{Script=Han}{0,4} ?[0-9]{1,5} ?(?:号|栋|幢|座|室|单元|楼|层|房))*'
  r'(?:[0-9]{3,4}(?![0-9.元]))?\p{Script=Han}{0,12}',
  unicode: true,
);
final _tripRe = RegExp(
  r'(起点|终点|上车点|上车地点|下车点|下车地点|出发地|目的地|到达地)([:：\s]+)([\p{Script=Han}A-Za-z0-9（）()·\-]{2,30})',
  unicode: true,
);
final _tripWord = RegExp(r'^(起点|终点|上车|下车|出发|目的地|到达)');

const _personLabel =
    r'(收货人|收件人|寄件人|联系人|乘车人|乘机人|乘客|入住人|就诊人|患者姓名|患者|持卡人|付款人|收款人|对方账户|发票抬头|姓名|户名|配送骑手|配送员|快递员|司机)';
const _personValue = r'([\p{Script=Han}A-Za-z*·]{1,20})';
final _personLabelRe = RegExp(_personLabel + r'([:：\s]+)' + _personValue, unicode: true);
// 「联系司机」「打赏司机」是按钮，标签必须在行首。
final _personLabelOnlyRe = RegExp(r'^[^\p{L}\d]*' + _personLabel + r'[\s:：]*$', unicode: true);
final _personNextRe = RegExp(
  r'^()([:：\s]*)(?!实付|应付|金额|支付|合计|付款|交易|商品|订单|收款|商家|微信|开票|税号'
  r'|已支付|总计|性别|年龄|电话|手机|余额|零钱|\p{Script=Han}*(?:银行|信用卡|储蓄卡|咖啡|奶茶|快车|专车))'
  '$_personValue',
  unicode: true,
);
final _transferRe = RegExp(
  r'((?:转账|红包|微信转账|二维码收款)[\s\-—–－]*(?:来自|转给|付给|给))([\s:：]*)' + _personValue,
  unicode: true,
);

/// 「向王小明转账」。付款不算：「向瑞幸咖啡付款」后面是商户，遮了会认不出分类。
final _transferToRe = RegExp(
  r'(向)(\s*)(?!商家|对方|好友|朋友|银行|他人|亲友|微信|支付宝|余额宝|零钱通|\p{Script=Han}{0,4}[卡户])'
  r'(\p{Script=Han}{2,6}?)(?=\s*(?:转账|发红包|发起转账))',
  unicode: true,
);

/// 后面还接着字的多半是商品，例如「女士内裤」。
final _titledRe = RegExp(
  r'(?<!\p{Script=Han})\p{Script=Han}{1,3}(?:先生|女士|小姐)(?=您|你|的|(?!\p{Script=Han}))',
  unicode: true,
);

/// 「王小明 138****5678」：整行只有姓名和平台打过码的电话。没打码的可能是「充值 138…」，只遮号码。
final _contactRe = RegExp(
  r'^[^\p{L}\d]*(?!电话|手机|联系|客服|充值)\p{Script=Han}{1,3}(?![号码卡话])\p{Script=Han}[ ,，]*[+\d][\d*＊ -]{8,18}[^\p{L}\d]*$',
  unicode: true,
);
final _riderRe = RegExp(r'(配送骑手)()(\p{Script=Han}{2,4})(?=[^\p{L}\d]*$)', unicode: true);

/// 地址写不下折到下一行的那半截：只有地名，没有别的内容。
final _addressTailRe = RegExp(r'^[\p{Script=Han}0-9A-Za-z（）()\- ]{2,30}$', unicode: true);
final _companyRe = RegExp(r'公司|超市|商店|商行|餐厅|饭店|药房|医院|中心|旗舰|便利|有限|店$');

final _moneyRe = RegExp(r'[¥￥] ?\d[\d,]*(?:\.\d+)?|(?<![\d.])\d[\d,]*\.\d{1,2}(?![\d.])');

const _open = '〔';
const _close = '〕';
const _kinds = '成员|人名|地点|隐私';

/// AI 有时会把括号换成别的样子，或干脆丢掉。
final _bracketTokenRe = RegExp(
  '(?:〔|(?<!\\[)\\[|【|（|\\()\\s*($_kinds)\\s*(\\d+)\\s*(?:〕|\\]|】|）|\\))',
);
final _bareTokenRe = RegExp('($_kinds)(\\d+)(?!\\d)');
final _hiddenRe = RegExp('$_open(手机号 尾号\\d{4}|卡号 尾号\\d{4}|[^〔〕\\n]{1,8})$_close');

/// 提示词里出现代号时，附在说明书后面。
const privacyPromptNote = '''


【代号】为保护隐私，手机把人名、地点等换成了代号，例如〔成员1〕〔人名1〕〔地点1〕〔隐私1〕。把它们当成普通名称，用到时连括号原样照抄，不要改写、翻译、合并或猜是谁；手机会换回原文。〔已略〕〔收货信息〕〔手机号 尾号1234〕这类表示内容没有发给你，不要写进结果，也不要因此认为截图不完整。''';

class PrivacyMask {
  /// [members] 按成员列表的顺序；[words] 是用户自己填的遮挡词。
  /// [people] 是账单文件里找出来的人名和昵称，可能有几千个。
  PrivacyMask({
    Iterable<String> members = const [],
    Iterable<String> words = const [],
    Iterable<String> people = const [],
  }) {
    for (final raw in people) {
      final name = raw.trim();
      if (_isAlias(name)) (_people[name.codeUnitAt(0)] ??= []).add(name);
    }
    for (final list in _people.values) {
      list.sort((a, b) => b.length.compareTo(a.length));
    }
    var i = 0;
    for (final raw in members) {
      final name = raw.trim();
      i++;
      if (_isAlias(name)) _names[name] = '$_open成员$i$_close';
    }
    var w = 0;
    for (final raw in words) {
      final word = raw.trim();
      if (word.runes.length < 2 || _names.containsKey(word)) continue;
      _names[word] = '$_open隐私${++w}$_close';
    }
    if (_names.isNotEmpty) {
      // 长的在前：「翡翠城东苑」要先于「翡翠城」。
      final sorted = _names.keys.toList()..sort((a, b) => b.length.compareTo(a.length));
      _namesRe = RegExp(sorted.map(_wordPattern).join('|'));
    }
  }

  /// 从发给 AI 的上下文里取成员和遮挡词。
  factory PrivacyMask.of(Map<String, dynamic> context) {
    Iterable<String> strings(Object? v) => v is List ? v.map(_str) : const [];
    return PrivacyMask(
      members: strings(context['members']),
      words: strings(context[privateWordsKey]),
      people: strings(context[privatePeopleKey]),
    );
  }

  /// 上下文里放遮挡词的键；只给手机自己用，不写进提示词。
  static const privateWordsKey = 'private_words';

  /// 账单文件里的人名，同样不写进提示词。
  static const privatePeopleKey = 'private_people';

  /// 第一个字 → 以它开头的名字，长的在前。名字多，不能拼成一条正则逐个试。
  final _people = <int, List<String>>{};

  final _names = <String, String>{};
  RegExp? _namesRe;
  final _tokenOf = <String, String>{};
  final _valueOf = <String, String>{};
  final _count = <String, int>{};
  bool _hidden = false;

  /// 这次有没有遮住东西。
  bool get used => _hidden || _valueOf.isNotEmpty;

  static bool _isAlias(String name) => name.runes.length >= 2 && !_kinship.contains(name);

  /// 英文名要整词匹配，免得「Rex」命中「Rexona」。
  static String _wordPattern(String w) {
    final e = RegExp.escape(w);
    final head = RegExp(r'^[0-9A-Za-z]').hasMatch(w) ? r'(?<![0-9A-Za-z])' : '';
    final tail = RegExp(r'[0-9A-Za-z]$').hasMatch(w) ? r'(?![0-9A-Za-z])' : '';
    return '$head$e$tail';
  }

  String _token(String kind, String value) => _tokenOf.putIfAbsent('$kind|$value', () {
    final n = _count[kind] = (_count[kind] ?? 0) + 1;
    final token = '$_open$kind$n$_close';
    _valueOf[token] = value;
    return token;
  });

  static String _hide0(String what) => '$_open$what$_close';

  String _hide(String what) {
    _hidden = true;
    return _hide0(what);
  }

  static final _letter = RegExp(r'[\p{L}\p{N}]', unicode: true);

  /// 「李小团」这样的全名夹在句子里也换；昵称可能就是普通的词，前后没有别的字时才换。
  String _peopleIn(String s) {
    if (_people.isEmpty) return s;
    bool letterAt(int i) => i >= 0 && i < s.length && _letter.hasMatch(s[i]);
    final out = StringBuffer();
    var i = 0;
    while (i < s.length) {
      if (s[i] == _open) {
        final end = s.indexOf(_close, i);
        if (end > 0) {
          out.write(s.substring(i, end + 1));
          i = end + 1;
          continue;
        }
      }
      final name = _people[s.codeUnitAt(i)]
          ?.where((n) =>
              s.startsWith(n, i) &&
              ((n.length > 2 && looksLikeFullName(n)) || (!letterAt(i - 1) && !letterAt(i + n.length))))
          .firstOrNull;
      out.write(name == null ? s[i] : _token('人名', name));
      i += name?.length ?? 1;
    }
    return out.toString();
  }

  /// 只换成员名和遮挡词。整段提示词拼好后再过一遍，结构化的名称（成员列表、分类名）也不会漏。
  String names(String s) {
    final re = _namesRe;
    if (re == null) return _peopleIn(s);
    return _peopleIn(s.replaceAllMapped(re, (m) {
      final word = m.group(0)!;
      final token = _names[word]!;
      _valueOf[token] = word;
      return token;
    }));
  }

  /// 遮住一段自由文字。不增减行数：金额核对要靠行号对回原文。
  String text(String s) {
    if (s.isEmpty) return s;
    final out = <String>[];
    var pending = '';
    String? numberLabel;
    var personLabel = false;
    for (final raw in s.split('\n')) {
      final line = raw.trimRight();
      final previous = pending;
      final afterAddress = out.isNotEmpty && out.last.endsWith(_hide0('收货信息'));
      pending = _codeLabelOnlyRe.hasMatch(line)
          ? 'code'
          : (_deliveryLabelRe.firstMatch(line)?.group(2)?.trim().isEmpty ?? false)
          ? 'delivery'
          : '';
      if (previous == 'code' && _codeOnlyRe.hasMatch(line.trim()) && line.contains(RegExp(r'\d'))) {
        out.add(_hide('已略'));
      } else if (previous == 'delivery' && _looksLikeDelivery(line)) {
        out.add(_keepMoney(line, _hide('收货信息')));
      } else if ((afterAddress || previous == 'delivery') &&
          _addressTailRe.hasMatch(line) &&
          _regionRe.hasMatch(line) &&
          !_deliveryLabelRe.hasMatch(line) &&
          !_moneyRe.hasMatch(line)) {
        out.add(_hide('收货信息'));
      } else {
        out.add(_keepMoney(raw, _line(names(raw), numberLabel, personLabel)));
      }
      // 仅在同一张图的下一条非空行生效，保留中间所有空行和原行号。
      if (line.isNotEmpty) {
        numberLabel = _personalLabelOnlyRe.firstMatch(line)?.group(1);
        personLabel = _personLabelOnlyRe.hasMatch(line);
      }
    }
    return out.join('\n');
  }

  static bool _looksLikeDelivery(String line) =>
      _phoneRe.hasMatch(line) ||
      _maskedPhoneRe.hasMatch(line) ||
      RegExp(r'[省市区县镇乡路街].*\d|\d ?[号栋幢室]').hasMatch(line);

  String _line(String line, String? numberLabel, bool personLabel) {
    final hasPhone = _phoneRe.hasMatch(line) || _maskedPhoneRe.hasMatch(line);
    // 「张*，86-138****5678，广东省广州市…」这样的整行都是收货信息。
    if (hasPhone && _regionRe.hasMatch(line.replaceAll(_moneyRe, ''))) {
      final label = _deliveryLabelRe.firstMatch(line);
      if (label != null || line.contains(RegExp('[,，]'))) return _hide('收货信息');
    }
    if (_maskedPhoneRe.hasMatch(line) && _contactRe.hasMatch(line)) return _hide('收货信息');
    if (_maskedPhoneRe.hasMatch(line) && _maskedNameRe.hasMatch(line)) return _hide('收货信息');
    if (line.contains('@')) line = line.replaceAllMapped(_emailRe, (_) => _hide('邮箱'));
    if (numberLabel != null) {
      line = line.replaceFirstMapped(_personalNextRe, (m) => _personalNumber(m, numberLabel));
    }
    if (personLabel) line = line.replaceFirstMapped(_personNextRe, _person);
    return line
        .replaceAllMapped(_deliveryLabelRe, (m) {
          final value = m.group(2)!.trim();
          // 没有门牌的地址也算，例如「某某医院北门外卖柜」；太短的是「修改」这类按钮。
          return value.isEmpty || (value.runes.length < 5 && !_looksLikeDelivery(value))
              ? m.group(0)!
              : '${m.group(1)} ${_hide('收货信息')}';
        })
        .replaceAllMapped(_codeLabelRe, (m) {
          return m.group(3)!.contains(RegExp(r'[\d*]'))
              ? '${m.group(1)} ${_hide('已略')}'
              : m.group(0)!;
        })
        .replaceAllMapped(_personalNoRe, _personalNumber)
        .replaceAllMapped(_idCardRe, (_) => _hide('证件号'))
        .replaceAllMapped(_maskedPhoneRe, (m) {
          final d = m.group(0)!.replaceAll(RegExp(r'\D'), '');
          return d.length < 4 ? _hide('手机号') : _hide('手机号 尾号${_last4(d)}');
        })
        .replaceAllMapped(_phoneRe, (m) => _hide('手机号 尾号${_last4(m.group(0)!)}'))
        .replaceAllMapped(_groupedCardRe, (m) => _hide('卡号 尾号${_last4(m.group(0)!)}'))
        .replaceAllMapped(_longTokenRe, (m) {
          final v = m.group(0)!;
          final digits = v.replaceAll(RegExp(r'\D'), '');
          // 「iPhone16ProMax256GB」是商品，「20261224123045」是时间。
          final code = digits.length >= 8 || (digits.length >= 6 && v == v.toUpperCase());
          if (!code || _timestampRe.hasMatch(v)) return v;
          final card = digits.length == v.length && v.length >= 16 && v.length <= 19;
          return card && line.contains(RegExp('卡|银行')) ? _hide('卡号 尾号${_last4(v)}') : _hide('单号');
        })
        .replaceAllMapped(_dashedCodeRe, (_) => _hide('单号'))
        .replaceAllMapped(_plateRe, (_) => _hide('车牌'))
        .replaceAllMapped(_tripRe, (m) {
          final place = m.group(3)!;
          return _tripWord.hasMatch(place)
              ? m.group(0)!
              : '${m.group(1)}${m.group(2)}${_token('地点', place)}';
        })
        .replaceAllMapped(_unitRe, (m) => _token('地点', m.group(0)!))
        .replaceAllMapped(_addressRe, (m) => _token('地点', m.group(0)!))
        .replaceAllMapped(_transferRe, _person)
        .replaceAllMapped(_transferToRe, _person)
        .replaceAllMapped(_riderRe, _person)
        .replaceAllMapped(_personLabelRe, _person)
        .replaceAllMapped(_titledRe, (m) => _token('人名', m.group(0)!));
  }

  String _personalNumber(Match m, [String? previousLabel]) {
    final label = previousLabel ?? m.group(1)!;
    final value = m.group(3)!;
    // 微信号可以全是字母，QQ Music 等商品名保留。
    if (value.length < 5 || _timestampRe.hasMatch(value) ||
        (!label.startsWith('微信') && value.replaceAll(RegExp(r'\D'), '').length < 4)) {
      return m.group(0)!;
    }
    return m.group(1)! + m.group(2)! + _hide('已略');
  }

  String _person(Match m) {
    final name = m.group(3)!;
    if (_companyRe.hasMatch(name) || _kinship.contains(name)) return m.group(0)!;
    return '${m.group(1)}${m.group(2)}${_token('人名', name)}';
  }

  static String _last4(String s) {
    final d = s.replaceAll(RegExp(r'\D'), '');
    return d.substring(d.length - 4);
  }

  /// 保底：不管哪条规则出错，这一行里的金额一个都不能少。
  static String _keepMoney(String before, String after) {
    if (identical(before, after) || before == after) return after;
    final left = [for (final m in _moneyRe.allMatches(after)) m.group(0)!];
    final lost = [
      for (final m in _moneyRe.allMatches(before))
        if (!left.remove(m.group(0)!)) m.group(0)!,
    ];
    return lost.isEmpty ? after : '$after ${lost.join(' ')}';
  }

  /// 把 AI 回答里的代号换回原文；对不上的代号去掉，不猜是谁。
  dynamic restore(dynamic v) => switch (v) {
    String() => _restore(v),
    List() => [for (final e in v) restore(e)],
    Map() => <String, dynamic>{for (final e in v.entries) '${e.key}': restore(e.value)},
    _ => v,
  };

  String _restore(String s) {
    if (!used) return s;
    return s
        .replaceAllMapped(
          _bracketTokenRe,
          (m) =>
              _valueOf['$_open${m.group(1)}${m.group(2)}$_close'] ??
              (m.group(0)!.startsWith(_open) ? '' : m.group(0)!),
        )
        .replaceAllMapped(
          _bareTokenRe,
          (m) => _valueOf['$_open${m.group(1)}${m.group(2)}$_close'] ?? m.group(0)!,
        )
        .replaceAllMapped(_hiddenRe, (m) {
          final what = m.group(1)!;
          return what.contains('尾号') ? what : '';
        });
  }
}
