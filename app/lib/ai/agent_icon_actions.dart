import '../core/icons/drawn_icon.dart';
import '../core/icons/icon_catalog.dart';
import '../data/providers.dart';
import '../data/repositories/category_repository.dart';
import 'agent_actions.dart';
import 'agent_config_actions.dart';
import 'assistant_api.dart';
import 'assistant_app.dart';

/// 助手自己画的分类图标：先给几个点子，用户挑中才换上，全家都能看到。
const assistantIconTask = 'icon.draw';

/// 跟着 `app.get` 的 icons 一起给 AI。
const assistantIconHow =
    '用 app.run {"do":"icon.draw","icons":[{"category":"一级/二级","ideas":[{"name":"4 字以内","draw":"SVG 元素"}]}]}，手机把样子摆出来让用户挑，挑中才换上，不要说已经换好了。'
    '给一个分类画就出 3 个不同的点子；一次给几个分类画（最多 6 个）每个出 1 到 2 个，画法统一。想换圆底颜色加 "color":1 到 4（黄绿蓝紫，按主题会变）。内置图标里已经有合适的，用 config.update 的 category.icon。\n'
    '画布 64×64，手机会垫好彩色圆底（圆心 32,32 半径 30）并给所有元素加 2.5 粗的深色圆头描边，你只画圆底上面的东西，主体放在 12 到 52 之间，不出圈。\n'
    "只能用 path、circle、ellipse、rect、g，属性用单引号。颜色只能写：white（主体）、main、c1（黄）、c2（绿）、c3（蓝）、c4（紫）、dark（深色）、none。\n"
    '风格：圆润、简单、一眼认出是什么。选最有代表性的东西画，一个大的主体加最多两个小配件，4 到 9 个元素。\n'
    "1. 主体是一块封闭的形状，fill='white'，宽或高至少 28；点缀 1 到 2 种颜色，用 fill 填在封闭的形状里。不要写 stroke 颜色。\n"
    "2. 细长的东西（竿、柄、管子）画成 5 以上宽的圆角矩形或封闭形状，不要只画一条线；要斜着就用 g 的 transform='rotate(…)' 把整个东西一起转。\n"
    "3. 小脸画在主体的空白处：两个 stroke='none' fill='dark' 半径 1.6 的圆相距 9 到 12，嘴在眼睛下面 3 到 5。不能压到别的线条和颜色；主体没有空白处就不画脸。\n"
    '4. 各部分要接上，不要有飘着的零件；整体居中，左右上下留白差不多。\n'
    "例子，宠物猫：<path d='M16 25l-3-13 13 6.5z' fill='white'/><path d='M48 25l3-13-13 6.5z' fill='white'/><circle cx='32' cy='35' r='18' fill='white'/><circle cx='25.5' cy='34' r='1.7' fill='dark' stroke='none'/><circle cx='38.5' cy='34' r='1.7' fill='dark' stroke='none'/><path d='M29 40.5q1.5 2 3 0q1.5 2 3 0' fill='none'/>\n"
    "例子，奶茶：<path d='M36 20l5-9' fill='none' stroke-width='3'/><rect x='20' y='16' width='24' height='5' rx='2.5' fill='white'/><path d='M22 21h20l-2.6 25.5a4 4 0 0 1-4 3.5h-6.8a4 4 0 0 1-4-3.5z' fill='white'/><circle cx='27.5' cy='34' r='1.6' fill='dark' stroke='none'/><circle cx='36.5' cy='34' r='1.6' fill='dark' stroke='none'/><path d='M30 37.2q2 2 4 0' fill='none'/>";

/// 卡片上一个分类的几个点子；[picked] 是用户挑中的那个，空表示这个分类不换。
class IconChoice {
  const IconChoice({required this.title, required this.ideas, required this.picked});

  final String title;
  final List<({String name, DrawnIcon icon})> ideas;
  final int? picked;

  /// 从动作参数里读，准备和显示用同一份；没挑过的默认第一个。
  static List<IconChoice> of(Map<String, dynamic> args) {
    if (args['do'] != assistantIconTask) return const [];
    // 只给一个分类画时，AI 常把外面那层省掉。
    final raw = args['icons'] ?? [args];
    if (raw is! List || raw.isEmpty) throw const FormatException('icons 必须是数组，至少一项');
    if (raw.length > 6) throw const FormatException('一次最多给 6 个分类画');
    final picks = args['picked'];
    return [
      for (final (i, item) in raw.indexed)
        if (item is! Map)
          throw const FormatException('icons 每一项要写成 {"category","ideas"}')
        else
          IconChoice(
            title: '${item['category'] ?? ''}'.trim(),
            ideas: _ideas(item),
            picked: picks is! List
                ? 0
                : picks[i] == null
                ? null
                : readAgentInt(picks[i]) ?? (throw const FormatException('picked 必须是整数')),
          ),
    ];
  }

  static List<({String name, DrawnIcon icon})> _ideas(Map<Object?, Object?> item) {
    final raw = item['ideas'];
    if (raw is! List || raw.isEmpty) throw const FormatException('ideas 必须是数组，至少一项');
    final color = item['color'];
    final out = <({String name, DrawnIcon icon})>[];
    String? wrong;
    for (final idea in raw.take(4)) {
      if (idea is! Map) continue;
      final name = '${idea['name'] ?? ''}'.trim();
      try {
        final slot = readAgentInt(color);
        final icon = DrawnIcon.parse('${idea['draw'] ?? ''}', slot: slot == null ? 0 : slot - 1);
        out.add((name: name.isEmpty ? '点子 ${out.length + 1}' : name, icon: icon));
      } on FormatException catch (e) {
        wrong = '「$name」：${e.message}';
      }
    }
    // 坏一个不要紧，还有别的可以挑。
    if (out.isEmpty) throw FormatException(wrong ?? 'ideas 每一项要写成 {"name","draw"}');
    return out;
  }
}

extension AssistantIcons on AgentActionExecutor {
  Future<Map<String, dynamic>> icons() async => {
    'built_in': [for (final i in builtinIcons) i.name],
    'how': assistantIconHow,
  };

  Future<AgentPreparedAction> prepareIcons(AgentAction action) async {
    final args = Map<String, dynamic>.from(action.arguments);
    final icons = <Map<String, dynamic>>[], filled = <Map<String, dynamic>>[];
    try {
      final raw = [for (final i in args['icons'] as List? ?? [args]) if (i is Map) Map<String, dynamic>.from(i)];
      for (final (i, choice) in IconChoice.of(args).indexed) {
        final found = await findCategoryByName(choice.title, kind: raw[i]['kind']);
        if (found == null) throw AgentActionException('找不到分类「${choice.title}」');
        // 没说换颜色就沿用分类现在的，画出来看到什么样换上就什么样。
        final color = readAgentInt(raw[i]['color'])?.clamp(1, 4) ?? found.category.colorSlot + 1;
        filled.add({'category': found.path, 'ideas': raw[i]['ideas'], 'color': color, 'kind': found.category.kind.name});
        if (choice.picked case final pick? when pick < choice.ideas.length) {
          final idea = choice.ideas[pick];
          icons.add({
            'id': found.category.id,
            'path': found.path,
            'name': idea.name,
            'slot': color - 1,
            'draw': idea.icon.shapes,
          });
        }
      }
    } on FormatException catch (e) {
      throw AgentActionException(e.message);
    }
    return AgentPreparedAction(
      action: AgentAction(
        id: action.id,
        name: action.name,
        risk: action.risk,
        summary: action.summary,
        arguments: {'do': assistantIconTask, 'icons': filled, 'picked': ?args['picked']},
      ),
      summary: filled.length == 1 ? '给「${filled.first['category']}」换图标' : '给 ${filled.length} 个分类换图标',
      preview: '挑一个换上，家里人也会看到。都不满意就说说想要什么样，我再画。',
      diff: const [],
      normalized: {'do': assistantIconTask, 'icons': icons},
    );
  }

  Future<AgentExecution> executeIcons(AssistantApp app, Map<String, dynamic> v) async {
    final icons = (v['icons'] as List).cast<Map<String, dynamic>>();
    if (icons.isEmpty) throw const AgentActionException('一个都没挑，图标没有变');
    // 先把图都存好，再一起换。
    final refs = [
      for (final i in icons)
        await app.ref
            .read(mediaStoreProvider)
            .saveIconPng(await DrawnIcon.parse(i['draw'] as String, slot: i['slot'] as int).toPng()),
    ];
    final undo = <Map<String, dynamic>>[];
    await db.transaction(() async {
      for (final (n, i) in icons.indexed) {
        final old = await (db.select(db.categories)..where((c) => c.id.equals(i['id'] as int))).getSingle();
        undo.add({'do': 'category.icon', 'id': old.id, 'type': old.iconType, 'ref': old.iconRef, 'slot': old.colorSlot});
        await CategoryRepository(db).updateCategory(
          id: old.id,
          iconType: 'custom',
          iconRef: refs[n],
          colorSlot: i['slot'] as int,
        );
      }
    });
    final text = '已换上：${[for (final i in icons) '${i['path']} → ${i['name']}'].join('、')}';
    return AgentExecution(
      cardSummary: text,
      observationSummary: text,
      undo: {'action': 'config.update', 'entries': undo},
    );
  }
}
