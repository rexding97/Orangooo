import 'dart:convert';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'theme_controller.dart';

/// 首页的几块。名字也是助手和用户说的叫法。
enum HomeBlock {
  summary('汇总卡'),
  members('成员筛选'),
  tags('标签筛选'),
  bills('账单列表');

  const HomeBlock(this.label);
  final String label;
}

/// 汇总卡下面一排能放的数字。
enum HomeStat {
  income('收入'),
  refunded('退款返还'),
  balance('净结余'),
  today('今天支出'),
  daily('日均支出'),
  budget('预算还剩'),
  reimburse('待报销'),
  count('笔数');

  const HomeStat(this.label);
  final String label;
}

/// 账单卡片上的图片。
enum HomeImages {
  large('大图'),
  small('小图'),
  none('不显示');

  const HomeImages(this.label);
  final String label;
}

/// 首页显示什么、怎么排。只影响这台手机。
class HomeLayout {
  const HomeLayout({
    this.blocks = HomeBlock.values,
    this.stats = const [HomeStat.income, HomeStat.refunded, HomeStat.balance],
    this.images = HomeImages.large,
    this.jar = true,
    this.cardTags = true,
    this.title = defaultTitle,
    this.greeting = defaultGreeting,
  });

  static const defaultTitle = '橙团记账';
  static const defaultGreeting = '一起记下小日子';
  static const maxStats = 3;

  /// 从上到下；没写的就是不显示。账单列表一定在里面。
  final List<HomeBlock> blocks;
  final List<HomeStat> stats;
  final HomeImages images;

  /// 汇总卡上的存钱罐。
  final bool jar;

  /// 账单卡片上的标签。
  final bool cardTags;
  final String title;
  final String greeting;

  bool shows(HomeBlock b) => blocks.contains(b);

  Map<String, dynamic> toJson() => {
    'blocks': [for (final b in blocks) b.name],
    'stats': [for (final s in stats) s.name],
    'images': images.name,
    'jar': jar,
    'card_tags': cardTags,
    'title': title,
    'greeting': greeting,
  };

  /// 认不出的都用默认的，新旧版本来回装也不会打不开首页。
  factory HomeLayout.fromJson(Object? raw) {
    if (raw is! Map) return const HomeLayout();
    const d = HomeLayout();
    List<T> list<T extends Enum>(Object? v, List<T> all, List<T> fallback) => v is List
        ? {for (final n in v) ?all.where((e) => e.name == n).firstOrNull}.toList()
        : fallback;
    final blocks = list(raw['blocks'], HomeBlock.values, d.blocks);
    return HomeLayout(
      blocks: [...blocks, if (!blocks.contains(HomeBlock.bills)) HomeBlock.bills],
      stats: list(raw['stats'], HomeStat.values, d.stats).take(maxStats).toList(),
      images: HomeImages.values.where((e) => e.name == raw['images']).firstOrNull ?? d.images,
      jar: raw['jar'] != false,
      cardTags: raw['card_tags'] != false,
      title: raw['title'] is String && '${raw['title']}'.isNotEmpty ? raw['title'] as String : d.title,
      greeting: raw['greeting'] is String ? raw['greeting'] as String : d.greeting,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is HomeLayout &&
      listEquals(other.blocks, blocks) &&
      listEquals(other.stats, stats) &&
      other.images == images &&
      other.jar == jar &&
      other.cardTags == cardTags &&
      other.title == title &&
      other.greeting == greeting;

  @override
  int get hashCode =>
      Object.hash(Object.hashAll(blocks), Object.hashAll(stats), images, jar, cardTags, title, greeting);
}

class HomeLayoutController extends Notifier<HomeLayout> {
  static const _key = 'appearance.home';

  @override
  HomeLayout build() {
    try {
      return HomeLayout.fromJson(jsonDecode(ref.watch(sharedPreferencesProvider).getString(_key) ?? 'null'));
    } on FormatException {
      return const HomeLayout();
    }
  }

  Future<void> setLayout(HomeLayout layout) async {
    state = layout;
    final prefs = ref.read(sharedPreferencesProvider);
    if (layout == const HomeLayout()) {
      await prefs.remove(_key);
    } else {
      await prefs.setString(_key, jsonEncode(layout.toJson()));
    }
  }
}

final homeLayoutProvider = NotifierProvider<HomeLayoutController, HomeLayout>(HomeLayoutController.new);
