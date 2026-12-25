import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import '../core/services/app_info_service.dart';
import '../core/services/gallery_service.dart';
import '../core/services/image_picker_service.dart';
import '../core/services/screenshot_capture_service.dart';
import '../core/theme/app_themes.dart';
import '../core/theme/custom_theme.dart';
import '../core/theme/home_layout.dart';
import '../core/theme/theme_controller.dart';
import 'agent_actions.dart';
import 'assistant_api.dart';
import 'assistant_app.dart';

/// `app.run` 里改样子的事：只影响这台手机，直接做，能撤销。
const Set<String> assistantLooks = {
  'theme.create',
  'theme.update',
  'theme.delete',
  'theme.from_photo',
  'home.update',
  'bubble.update',
  'app.icon',
  'look.reset',
};

/// 颜色以外的三处，各有一个「现在什么样」，撤销和恢复原样都按它来。
const _parts = {'home.update': '首页', 'bubble.update': '悬浮团子', 'app.icon': '桌面图标'};

/// 跟着 `app.get` 的 look 一起给 AI。
const assistantLookHow =
    '都用 app.run，直接生效，能撤销。'
    '{"do":"theme.create","name":"海盐薄荷","dark":false,"colors":{"primary":"#5CC8B4","background":"#F3FBF9","accents":["#…","#…","#…","#…"]}} 配一套新颜色并换上：'
    '按用户说的感觉自己定颜色，不要让用户给色号；primary 用在按钮和进度条，background 是页面底色（浅色主题要很浅，深色主题 dark 写 true、底色要很深），'
    'accents 是图标圆底和图表的 4 个颜色，要互相分得开；想指定文字颜色再加 "text"。字看不清时手机会自己调开。'
    '{"do":"theme.update","name":"…","colors":{只写要改的},"new_name":"","dark":false} 改自己配的那套（「再淡一点」「底色别那么黄」照现在的色号改）；自带的不能改，用 theme.create 照着配一套新的。'
    '{"do":"theme.delete","name":"…"}。'
    '{"do":"theme.from_photo","name":"…"} 打开相册让用户选一张照片，按照片的颜色配一套，照片不会发出去。'
    '换成已经有的主题用 settings.update 的 theme。\n'
    '{"do":"home.update",只写要改的} 改首页（现在的样子看 home）："show":["汇总卡","成员筛选","标签筛选","账单列表"] 从上到下排，没写的就不显示，账单列表一定有，不显示汇总卡时会留一行换月份；'
    '"stats":[…] 汇总卡下面那排数字，最多 3 个，可以是 收入、退款返还、净结余、今天支出、日均支出、预算还剩、待报销、笔数；"jar":true 存钱罐图；'
    '"images":"大图|小图|不显示" 账单上的图；"card_tags":true 账单上的标签；"title":"左上角的名字，10 字以内";"greeting":"日期后面那句话，14 字以内，空着就不显示"。'
    '{"do":"bubble.update","size":36 到 72,"opacity":30 到 100,"x":0 到 100,"y":0 到 100} 改截屏记账的悬浮团子：大小（平时 52）、不透明度、中心点在屏幕上的位置（左上角是 0,0），"position":"默认" 放回原处；只写要改的。'
    '{"do":"app.icon","icon":"默认|夜里|线条|账本"} 换桌面上的 App 图标，只有这几个，不能现画。'
    '{"do":"look.reset","what":["颜色","首页","悬浮团子","桌面图标"]} 恢复原样，不写 what 就是全部；自己配的颜色还留着。\n'
    '用户一句话里说了几样，就一次输出几个 app.run。';

extension AssistantLooks on AssistantApp {
  ThemeController get _themes => ref.read(themeControllerProvider.notifier);
  ThemeState get _theme => ref.read(themeControllerProvider);

  Future<Map<String, dynamic>> look() async {
    Map<String, dynamic> colors(CustomTheme t) => {...t.toJson()..remove('id')};
    return {
      'theme': _theme.spec.name,
      'follow_system': _theme.followSystem,
      'my_themes': [for (final t in _theme.mine) colors(t)],
      'built_in': [
        for (final t in appThemes)
          {
            'name': t.name,
            'dark': t.isDark,
            'primary': CustomTheme.hex(t.colors.primary),
            'background': CustomTheme.hex(t.colors.bg),
            'accents': [
              for (final c in [t.colors.candy1, t.colors.candy2, t.colors.candy3, t.colors.candy4]) CustomTheme.hex(c),
            ],
          },
      ],
      'home': _homeWords(ref.read(homeLayoutProvider)),
      'bubble': (await _capture.getBubbleLook())?.toMap() ?? '这台手机没有悬浮团子',
      'app_icon': (await _info.launcherIcon())?.label ?? '这台手机不能换',
      'how': assistantLookHow,
    };
  }

  ScreenshotCaptureService get _capture => ref.read(screenshotCaptureServiceProvider);
  AppInfoService get _info => ref.read(appInfoServiceProvider);

  Map<String, dynamic> _homeWords(HomeLayout h) => {
    'show': [for (final b in h.blocks) b.label],
    'stats': [for (final s in h.stats) s.label],
    'images': h.images.label,
    'jar': h.jar,
    'card_tags': h.cardTags,
    'title': h.title,
    'greeting': h.greeting,
  };

  /// 现在什么样；这台手机没有的部分是空。
  Future<Object?> _now(String part) async => switch (part) {
    'home.update' => ref.read(homeLayoutProvider).toJson(),
    'bubble.update' => (await _capture.getBubbleLook())?.toMap(),
    _ => (await _info.launcherIcon())?.id,
  };

  Object _plain(String part) => switch (part) {
    'home.update' => const HomeLayout().toJson(),
    'bubble.update' => const BubbleLook().toMap(),
    _ => LauncherIcon.standard.id,
  };

  Future<void> _put(String part, Object look) async {
    switch (part) {
      case 'home.update':
        await ref.read(homeLayoutProvider.notifier).setLayout(HomeLayout.fromJson(look));
      case 'bubble.update':
        final want = BubbleLook.fromMap(look as Map);
        if (await _capture.setBubbleLook(want) != want) throw const AgentActionException('手机没有改成');
        ref.invalidate(bubbleLookProvider);
      default:
        final want = LauncherIcon.values.firstWhere((i) => i.id == look);
        if (await _info.setLauncherIcon(want) != want) throw const AgentActionException('手机没有换成');
        ref.invalidate(launcherIconProvider);
    }
  }

  static bool _same(Object? a, Object? b) => jsonEncode(a) == jsonEncode(b);

  static T _word<T>(Object? raw, List<T> all, String Function(T) label, String what) =>
      all.where((e) => label(e) == '$raw'.trim()).firstOrNull ??
      (throw AgentActionException('$what 没有「$raw」，只能是：${all.map(label).join('、')}'));

  static bool _flag(Object? raw, String what) =>
      raw is bool ? raw : (throw AgentActionException('$what 只能是 true 或 false'));

  static String _short(Object? raw, int max, String what, {bool empty = false}) {
    final text = '${raw ?? ''}'.trim();
    if (text.length > max || (text.isEmpty && !empty)) throw AgentActionException('$what 要在 $max 个字以内');
    return text;
  }

  HomeLayout _homeFrom(Map<String, dynamic> a, HomeLayout old) {
    List<T> words<T>(String key, List<T> all, String Function(T) label) {
      final raw = a[key];
      if (raw is! List) throw AgentActionException('$key 要写成数组');
      return {for (final r in raw) _word(r, all, label, key)}.toList();
    }

    final blocks = a.containsKey('show') ? words('show', HomeBlock.values, (b) => b.label) : old.blocks;
    final stats = a.containsKey('stats') ? words('stats', HomeStat.values, (s) => s.label) : old.stats;
    if (stats.length > HomeLayout.maxStats) throw const AgentActionException('stats 最多 ${HomeLayout.maxStats} 个，放不下');
    return HomeLayout(
      blocks: [...blocks, if (!blocks.contains(HomeBlock.bills)) HomeBlock.bills],
      stats: stats,
      images: a.containsKey('images') ? _word(a['images'], HomeImages.values, (i) => i.label, 'images') : old.images,
      jar: a.containsKey('jar') ? _flag(a['jar'], 'jar') : old.jar,
      cardTags: a.containsKey('card_tags') ? _flag(a['card_tags'], 'card_tags') : old.cardTags,
      title: a.containsKey('title') ? _short(a['title'], 10, 'title') : old.title,
      greeting: a.containsKey('greeting') ? _short(a['greeting'], 14, 'greeting', empty: true) : old.greeting,
    );
  }

  BubbleLook _bubbleFrom(Map<String, dynamic> a, BubbleLook old) {
    int? number(String key, int min, int max) {
      if (a[key] == null) return null;
      final v = a[key] is num ? (a[key] as num).round() : null;
      if (v == null || v < min || v > max) throw AgentActionException('$key 要在 $min 到 $max 之间');
      return v;
    }

    final home = '${a['position'] ?? ''}'.trim() == '默认';
    final x = number('x', 0, 100), y = number('y', 0, 100);
    return BubbleLook(
      size: number('size', BubbleLook.minSize, BubbleLook.maxSize) ?? old.size,
      opacity: number('opacity', BubbleLook.minOpacity, 100) ?? old.opacity,
      // 只说了左右或上下，另一边照旧；没摆过就按默认位置算。
      x: home ? null : x ?? old.x ?? (y == null ? null : 92),
      y: home ? null : y ?? old.y ?? (x == null ? null : 40),
    );
  }

  static String _show(Object? v) => switch (v) {
    true => '显示',
    false => '不显示',
    final List<Object?> l => l.isEmpty ? '不显示' : l.join('、'),
    '' || null => '不显示',
    _ => '$v',
  };

  List<AgentDiffLine> _diffHome(HomeLayout a, HomeLayout b) {
    const names = {
      'show': '从上到下',
      'stats': '汇总数字',
      'images': '账单图片',
      'jar': '存钱罐',
      'card_tags': '账单标签',
      'title': '左上角',
      'greeting': '日期后面',
    };
    final x = _homeWords(a), y = _homeWords(b);
    return [
      for (final e in names.entries)
        if (!_same(x[e.key], y[e.key])) AgentDiffLine(e.value, _show(x[e.key]), _show(y[e.key])),
    ];
  }

  List<AgentDiffLine> _diffBubble(BubbleLook a, BubbleLook b) {
    String at(BubbleLook l) => l.x == null ? '默认' : '横 ${l.x}% 竖 ${l.y}%';
    return [
      if (a.size != b.size) AgentDiffLine('大小', '${a.size}', '${b.size}'),
      if (a.opacity != b.opacity) AgentDiffLine('不透明度', '${a.opacity}%', '${b.opacity}%'),
      if (at(a) != at(b)) AgentDiffLine('位置', at(a), at(b)),
    ];
  }

  String _themeName(Object? raw, {String except = ''}) {
    final name = '${raw ?? ''}'.trim();
    if (name.isEmpty || name.length > 12) throw const AgentActionException('配色的名字要 1 到 12 个字');
    if (appThemes.any((t) => t.name == name) || _theme.mine.any((t) => t.name == name && t.id != except)) {
      throw AgentActionException('已经有「$name」了，换个名字；要改它就用 theme.update');
    }
    return name;
  }

  CustomTheme _mine(Object? raw) {
    final name = '${raw ?? ''}'.trim();
    return _theme.mine.where((t) => t.name == name).firstOrNull ??
        (throw AgentActionException(
          appThemes.any((t) => t.name == name)
              ? '「$name」是自带的，不能改也不能删，用 theme.create 照着配一套新的'
              : '没有「$name」这套配色，自己配的有：${_theme.mine.isEmpty ? '还没有' : _theme.mine.map((t) => t.name).join('、')}',
        ));
  }

  CustomTheme _paint(Object? raw, {required String id, required String name, required bool dark, CustomTheme? from}) {
    final colors = raw is Map ? raw : const {};
    ui.Color? color(String key) {
      if (colors[key] == null) return null;
      return CustomTheme.parseColor(colors[key]) ?? (throw AgentActionException('$key 要写成 #RRGGBB'));
    }

    final accents = colors['accents'];
    return CustomTheme(
      id: id,
      name: name,
      dark: dark,
      primary: color('primary') ?? from?.primary ?? (throw const AgentActionException('colors 里要有 primary')),
      background: color('background') ?? from?.background ?? (throw const AgentActionException('colors 里要有 background')),
      accents: accents is List
          ? [
              for (final a in accents.take(4))
                CustomTheme.parseColor(a) ?? (throw const AgentActionException('accents 每个都要写成 #RRGGBB')),
            ]
          : from?.accents ?? const [],
      text: color('text') ?? from?.text,
    );
  }

  String _newId() => '${CustomTheme.idPrefix}${DateTime.now().microsecondsSinceEpoch}';

  Future<AgentPreparedAction> prepareLook(AgentAction action, String what) async {
    final args = action.arguments;
    AgentPreparedAction card(String summary, List<AgentDiffLine> diff, Map<String, dynamic> data) => AgentPreparedAction(
      action: action,
      summary: summary,
      preview: '',
      diff: diff,
      normalized: {'do': what, ...data},
      direct: true,
    );
    void room() {
      if (_theme.mine.length >= CustomTheme.maxCount) {
        throw const AgentActionException('自己配的已经有 ${CustomTheme.maxCount} 套了，先删掉不要的');
      }
    }

    switch (what) {
      case 'theme.create':
        room();
        final theme = _paint(args['colors'], id: _newId(), name: _themeName(args['name']), dark: args['dark'] == true);
        return card('配一套新颜色', [AgentDiffLine('主题', _theme.spec.name, theme.name)], {'theme': theme.toJson()});
      case 'theme.update':
        final old = _mine(args['name']);
        final rename = '${args['new_name'] ?? ''}'.trim();
        final next = _paint(
          args['colors'],
          id: old.id,
          name: rename.isEmpty ? old.name : _themeName(rename, except: old.id),
          dark: args['dark'] is bool ? args['dark'] as bool : old.dark,
          from: old,
        );
        final a = old.toJson(), b = next.toJson();
        const names = {'name': '名字', 'dark': '深色', 'primary': '主色', 'background': '底色', 'accents': '点缀色', 'text': '文字'};
        String show(Object? v) => switch (v) {
          null => '自动',
          true => '是',
          false => '否',
          final List<Object?> l => l.isEmpty ? '自动' : l.join(' '),
          _ => '$v',
        };
        final diff = [
          for (final e in names.entries)
            if (show(a[e.key]) != show(b[e.key])) AgentDiffLine(e.value, show(a[e.key]), show(b[e.key])),
        ];
        if (diff.isEmpty && _theme.themeId == old.id) throw const AgentActionException('没有变化');
        return card('调整「${old.name}」的颜色', diff, {'theme': b, 'old': a});
      case 'theme.delete':
        final old = _mine(args['name']);
        return card('删除配色「${old.name}」', [AgentDiffLine('配色', old.name, '删除')], {'old': old.toJson()});
      case 'home.update':
        final old = ref.read(homeLayoutProvider), next = _homeFrom(args, old);
        if (next == old) throw const AgentActionException('没有变化');
        return card('改首页', _diffHome(old, next), {'new': next.toJson()});
      case 'bubble.update':
        final old = await _capture.getBubbleLook();
        if (old == null) throw const AgentActionException('这台手机没有悬浮团子');
        final next = _bubbleFrom(args, old);
        if (next == old) throw const AgentActionException('没有变化');
        return card('改悬浮团子', _diffBubble(old, next), {'new': next.toMap()});
      case 'app.icon':
        final old = await _info.launcherIcon();
        if (old == null) throw const AgentActionException('这台手机不能换桌面图标');
        final next = _word(args['icon'], LauncherIcon.values, (i) => i.label, 'icon');
        if (next == old) throw AgentActionException('已经是「${next.label}」了');
        return card('换桌面图标', [AgentDiffLine('桌面图标', old.label, next.label)], {'new': next.id});
      case 'look.reset':
        const all = ['颜色', '首页', '悬浮团子', '桌面图标'];
        final raw = args['what'];
        final what = raw is List && raw.isNotEmpty ? {for (final w in raw) _word(w, all, (s) => s, 'what')} : {...all};
        final parts = <String>[];
        for (final e in _parts.entries) {
          final now = await _now(e.key);
          if (what.contains(e.value) && now != null && !_same(now, _plain(e.key))) parts.add(e.key);
        }
        final color = what.contains('颜色') && _theme.themeId != defaultThemeId;
        if (parts.isEmpty && !color) throw const AgentActionException('本来就是原来的样子，没有要恢复的');
        return card(
          '恢复原样',
          [for (final w in [if (color) '颜色', for (final p in parts) _parts[p]!]) AgentDiffLine(w, '改过的', '原来的样子')],
          {'parts': parts, 'color': color},
        );
      default:
        room();
        return card('按照片配颜色', const [], {'name': _themeName(args['name'] ?? '照片配色')});
    }
  }

  Future<AgentExecution> executeLook(Map<String, dynamic> v) async {
    final before = _theme.themeId;
    // 跟随系统而系统正好是深色时，换了也看不到，得说一声。
    AgentExecution done(String text, Map<String, dynamic> undo) {
      final note = _theme.followSystem ? '。现在跟随系统深色，系统是深色时看不到这套' : '';
      return AgentExecution(
        cardSummary: '$text$note',
        observationSummary: '$text$note',
        undo: {'action': 'app.run', 'look': v['do'], 'before': before, ...undo},
      );
    }

    Future<AgentExecution> wear(CustomTheme theme) async {
      await _themes.saveMine(theme);
      await _themes.setTheme(theme.id);
      return done('已换上「${theme.name}」，以后在「主题与外观」里也能选', {'new': theme.toJson()});
    }

    /// 改几处（颜色以外），记下每处改之前和改成了什么。
    Future<Map<String, dynamic>> change(Map<String, Object> next) async {
      final parts = <String, dynamic>{};
      for (final e in next.entries) {
        final old = await _now(e.key);
        await _put(e.key, e.value);
        parts[e.key] = {'old': old, 'new': await _now(e.key)};
      }
      return {'parts': parts};
    }

    final what = v['do'] as String;
    if (_parts.containsKey(what)) {
      final undo = await change({what: v['new'] as Object});
      return AgentExecution(
        cardSummary: what == 'app.icon' ? '已换好，桌面上过几秒会变；有的手机要到桌面重新摆一下图标' : '已改好',
        observationSummary: '已改好',
        undo: {'action': 'app.run', 'look': what, ...undo},
      );
    }
    switch (what) {
      case 'look.reset':
        final undo = await change({for (final p in v['parts'] as List) p as String: _plain(p)});
        if (v['color'] == true) await _themes.setTheme(defaultThemeId);
        return AgentExecution(
          cardSummary: '已恢复成原来的样子',
          observationSummary: '已恢复成原来的样子',
          undo: {'action': 'app.run', 'look': what, 'before': before, ...undo},
        );
      case 'theme.create':
        return wear(CustomTheme.fromJson(v['theme'])!);
      case 'theme.update':
        final next = CustomTheme.fromJson(v['theme'])!;
        await _themes.saveMine(next);
        await _themes.setTheme(next.id);
        return done('「${next.name}」已经调好', {'old': v['old'], 'new': v['theme']});
      case 'theme.delete':
        await _themes.deleteMine('${(v['old'] as Map)['id']}');
        return done('已删除', {'old': v['old']});
      default:
        final path = await _pickPhoto();
        if (path == null) throw const AgentActionException('没有选照片，颜色没变');
        final p = paletteOf(await _pixels(path));
        return wear(
          CustomTheme(
            id: _newId(),
            name: v['name'] as String,
            primary: p.primary,
            background: p.background,
            accents: p.accents,
            dark: p.dark,
          ),
        );
    }
  }

  Future<String?> _pickPhoto() async {
    final picked = await ref.read(galleryServiceProvider).pick(limit: 1);
    if (picked != null) return picked.paths.firstOrNull;
    return (await ref.read(imagePickerServiceProvider).pickMultiple(limit: 1)).firstOrNull?.path;
  }

  Future<List<ui.Color>> _pixels(String path) async {
    final codec = await ui.instantiateImageCodec(await File(path).readAsBytes(), targetWidth: 64);
    final image = (await codec.getNextFrame()).image;
    final data = (await image.toByteData())!;
    image.dispose();
    return [
      for (var i = 0; i + 3 < data.lengthInBytes; i += 4)
        ui.Color.fromARGB(255, data.getUint8(i), data.getUint8(i + 1), data.getUint8(i + 2)),
    ];
  }

  Future<String> undoLook(Map<String, dynamic> undo) async {
    if (undo['parts'] case final Map<Object?, Object?> parts) {
      var kept = 0;
      for (final e in parts.entries) {
        final (part, change) = ('${e.key}', e.value as Map);
        // 后来又改过的，不盖掉。
        if (!_same(await _now(part), change['new'])) {
          kept++;
        } else if (change['old'] case final Object old) {
          await _put(part, old);
        }
      }
      if (undo['before'] != null && _theme.themeId == defaultThemeId) await _wearAgain('${undo['before']}');
      return kept == 0 ? '已恢复成刚才的样子' : '后来又改过的没有动，其他的恢复了';
    }
    final old = CustomTheme.fromJson(undo['old']), made = CustomTheme.fromJson(undo['new']);
    final before = '${undo['before']}';
    // 之后自己又换过别的主题，就不动现在用的。
    final wearing = made == null ? _theme.themeId == defaultThemeId : _theme.themeId == made.id;
    if (old != null) {
      await _themes.saveMine(old);
    } else if (made != null) {
      await _themes.deleteMine(made.id);
    }
    if (wearing) await _wearAgain(before);
    return '已恢复成原来的样子';
  }

  /// 换回以前那套；已经删掉的就用默认的。
  Future<void> _wearAgain(String id) {
    final there = appThemeSpecs.containsKey(id) || _theme.mine.any((t) => t.id == id);
    return _themes.setTheme(there ? id : defaultThemeId);
  }
}
