import 'dart:io';
import 'dart:ui' as ui;

import '../core/services/gallery_service.dart';
import '../core/services/image_picker_service.dart';
import '../core/theme/app_themes.dart';
import '../core/theme/custom_theme.dart';
import '../core/theme/theme_controller.dart';
import 'agent_actions.dart';
import 'assistant_api.dart';
import 'assistant_app.dart';

/// `app.run` 里改样子的事：只影响这台手机，直接做，能撤销。
const Set<String> assistantLooks = {'theme.create', 'theme.update', 'theme.delete', 'theme.from_photo'};

/// 跟着 `app.get` 的 look 一起给 AI。
const assistantLookHow =
    '都用 app.run，直接生效，能撤销。'
    '{"do":"theme.create","name":"海盐薄荷","dark":false,"colors":{"primary":"#5CC8B4","background":"#F3FBF9","accents":["#…","#…","#…","#…"]}} 配一套新颜色并换上：'
    '按用户说的感觉自己定颜色，不要让用户给色号；primary 用在按钮和进度条，background 是页面底色（浅色主题要很浅，深色主题 dark 写 true、底色要很深），'
    'accents 是图标圆底和图表的 4 个颜色，要互相分得开；想指定文字颜色再加 "text"。字看不清时手机会自己调开。'
    '{"do":"theme.update","name":"…","colors":{只写要改的},"new_name":"","dark":false} 改自己配的那套（「再淡一点」「底色别那么黄」照现在的色号改）；自带的不能改，用 theme.create 照着配一套新的。'
    '{"do":"theme.delete","name":"…"}。'
    '{"do":"theme.from_photo","name":"…"} 打开相册让用户选一张照片，按照片的颜色配一套，照片不会发出去。'
    '换成已经有的主题用 settings.update 的 theme。';

extension AssistantLooks on AssistantApp {
  ThemeController get _themes => ref.read(themeControllerProvider.notifier);
  ThemeState get _theme => ref.read(themeControllerProvider);

  Map<String, dynamic> look() {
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
      'how': assistantLookHow,
    };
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

    switch (v['do'] as String) {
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
    final old = CustomTheme.fromJson(undo['old']), made = CustomTheme.fromJson(undo['new']);
    final before = '${undo['before']}';
    // 之后自己又换过别的主题，就不动现在用的。
    final wearing = made == null ? _theme.themeId == defaultThemeId : _theme.themeId == made.id;
    if (old != null) {
      await _themes.saveMine(old);
    } else if (made != null) {
      await _themes.deleteMine(made.id);
    }
    if (wearing) {
      final there = appThemeSpecs.containsKey(before) || _theme.mine.any((t) => t.id == before);
      await _themes.setTheme(there ? before : defaultThemeId);
    }
    return '已恢复成原来的样子';
  }
}
