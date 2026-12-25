/// 小型 JavaScript 解释器的运行部分。
///
/// 只有语言本身和处理数据的内置方法：没有文件、网络、定时器，碰不到 App 的任何东西。
/// 步数、时间、数据量都有上限；超了直接停，程序自己 catch 不住。
library;

import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;

import 'js_syntax.dart';

class JsUndefined {
  const JsUndefined._();
  @override
  String toString() => 'undefined';
}

const undefined = JsUndefined._();

/// 解释器内部的标记，程序看不到：可选链短路、break、continue。
enum _Signal { short, jumpOut, next }

const _short = _Signal.short;
const _breakSignal = _Signal.jumpOut;
const _continueSignal = _Signal.next;

typedef JsNative = Object? Function(List<Object?> args);

class JsFunction {
  JsFunction(this.name, this.call, [this.members = const {}]);
  final String name;
  final Object? Function(Object? self, List<Object?> args) call;

  /// 挂在函数上的东西，如 `Object.keys`。
  final Map<String, Object?> members;
}

class JsRegExp {
  JsRegExp(this.source, this.flags)
    : re = RegExp(
        source,
        caseSensitive: !flags.contains('i'),
        multiLine: flags.contains('m'),
        dotAll: flags.contains('s'),
        unicode: flags.contains('u') || flags.contains('v'),
      );
  final String source;
  final String flags;
  final RegExp re;
  int lastIndex = 0;
  bool get global => flags.contains('g') || flags.contains('y');
}

class JsMap {
  final map = LinkedHashMap<Object?, Object?>(equals: _sameKey, hashCode: _keyHash);
}

class JsSet {
  final set = LinkedHashSet<Object?>(equals: _sameKey, hashCode: _keyHash);
}

class JsDate {
  JsDate(this.time);

  /// null 是无效日期。
  DateTime? time;
}

class JsError {
  JsError(this.name, this.message);
  final String name;
  final String message;
}

bool _isValueType(Object? v) => v is String || v is num || v is bool || v == null || v is JsUndefined;
bool _sameKey(Object? a, Object? b) => _isValueType(a) && _isValueType(b)
    ? a == b || (a is double && b is double && a.isNaN && b.isNaN)
    : identical(a, b);
int _keyHash(Object? v) => _isValueType(v) ? v.hashCode : identityHashCode(v);

/// 程序抛出的错误，可以被 catch。
class JsThrow implements Exception {
  JsThrow(this.value, this.line);
  final Object? value;
  final int line;
}

/// 超出上限，catch 不住。
class JsLimit implements Exception {
  JsLimit(this.message);
  final String message;
}

class _Ref {
  _Ref(this.value, {this.isConst = false});
  Object? value;
  bool isConst;
}

class _Scope {
  _Scope(this.parent, {this.isFunction = false, this.self = undefined});
  final _Scope? parent;
  final bool isFunction;
  final Object? self;
  final Map<String, _Ref> vars = {};

  _Ref? find(String name) {
    for (_Scope? s = this; s != null; s = s.parent) {
      final r = s.vars[name];
      if (r != null) return r;
    }
    return null;
  }

  _Scope get function {
    var s = this;
    while (!s.isFunction && s.parent != null) {
      s = s.parent!;
    }
    return s;
  }
}

class _ReturnSignal {
  const _ReturnSignal(this.value);
  final Object? value;
}


class JsRuntime {
  JsRuntime({
    this.timeout = const Duration(seconds: 10),
    this.maxSteps = 60000000,
    this.maxPrint = 20000,
  }) {
    _installGlobals();
  }

  final Duration timeout;
  final int maxSteps;
  final int maxPrint;

  final _Scope _global = _Scope(null, isFunction: true);
  final StringBuffer _printed = StringBuffer();
  final Stopwatch _clock = Stopwatch();
  final Expando<Map<String, Object?>> _matchInfo = Expando();
  int _steps = 0;
  int _depth = 0;
  int _line = 0;
  Object? _last = undefined;

  String get printed => _printed.toString();

  /// 正在运行的行号。
  int get line => _line;

  void setGlobal(String name, Object? value) => _global.vars[name] = _Ref(value);
  void setNative(String name, JsNative f) =>
      setGlobal(name, JsFunction(name, (_, args) => f(args)));
  Object? getGlobal(String name) => _global.vars[name]?.value ?? undefined;

  /// 运行一段程序。语法错误抛 [JsSyntaxError]，运行错误抛 [JsThrow]，超限抛 [JsLimit]。
  /// 返回最后一个表达式语句的值。
  Object? run(String source) {
    final program = parseJs(source);
    _clock.start();
    try {
      _hoist(program, _global);
      _execBody(program, _global);
      return _last;
    } on StackOverflowError {
      throw JsLimit('函数调用太深了');
    } on OutOfMemoryError {
      throw JsLimit('用的内存太多，已停止');
    } finally {
      _clock.stop();
    }
  }

  // -------------------------------------------------------------------------
  // 上限
  // -------------------------------------------------------------------------

  void _charge([int n = 1]) {
    final before = _steps;
    _steps += n;
    if (_steps > maxSteps) throw JsLimit('程序做的事太多，已停止；检查有没有死循环');
    if (before >> 12 != _steps >> 12 && _clock.elapsed > timeout) {
      throw JsLimit('程序跑了 ${timeout.inSeconds} 秒还没结束，已停止；检查有没有死循环');
    }
  }

  String _bounded(String s) {
    if (s.length > 5000000) throw JsLimit('字符串太长，已停止');
    if (s.length > 64) _charge(s.length >> 6);
    return s;
  }

  List<Object?> _list(Iterable<Object?> items) {
    final out = <Object?>[];
    for (final v in items) {
      _charge();
      out.add(v);
    }
    return out;
  }

  Never _fail(String message, [String kind = 'TypeError']) =>
      throw JsThrow(JsError(kind, message), _line);

  // -------------------------------------------------------------------------
  // 语句
  // -------------------------------------------------------------------------

  final Expando<List<String>> _varNames = Expando();

  /// `var` 在整个函数里都看得到，哪怕写在没走到的分支里。
  void _hoist(List<Node> body, _Scope scope) {
    final names = _varNames[body] ??= () {
      final out = <String>[];
      for (final n in body) {
        _collectVars(n, out);
      }
      return out;
    }();
    for (final name in names) {
      scope.vars.putIfAbsent(name, () => _Ref(undefined));
    }
  }

  static void _collectVars(Node? n, List<String> out) {
    void target(Node? t) {
      switch (t) {
        case Name(:final name):
          out.add(name);
        case Default(target: final inner) || Spread(value: final inner):
          target(inner);
        case ArrayLit(:final items):
          items.forEach(target);
        case ObjectLit(:final props):
          for (final p in props) {
            target(p.value);
          }
        default:
          break;
      }
    }

    switch (n) {
      case VarDecl(kind: 'var', :final targets):
        targets.forEach(target);
      case If(:final yes, :final no):
        _collectVars(yes, out);
        _collectVars(no, out);
      case For(:final init, :final body):
        _collectVars(init, out);
        _collectVars(body, out);
      case ForEach(:final kind, target: final t, :final body):
        if (kind == 'var') target(t);
        _collectVars(body, out);
      case While(:final body):
        _collectVars(body, out);
      case Block(:final body):
        for (final b in body) {
          _collectVars(b, out);
        }
      case Switch(:final cases):
        for (final (_, body) in cases) {
          for (final b in body) {
            _collectVars(b, out);
          }
        }
      case Try(:final body, :final handler, :final finalizer):
        _collectVars(body, out);
        _collectVars(handler, out);
        _collectVars(finalizer, out);
      default:
        break;
    }
  }

  Object? _execBody(List<Node> body, _Scope scope) {
    for (final n in body) {
      if (n is FuncDecl) {
        scope.vars[n.func.name!] = _Ref(_makeFunction(n.func, scope));
      }
    }
    for (final n in body) {
      final signal = _exec(n, scope);
      if (signal != null) return signal;
    }
    return null;
  }

  /// 正常结束返回 null，否则返回跳转信号。
  Object? _exec(Node n, _Scope scope) {
    _charge();
    _line = n.line;
    switch (n) {
      case ExprStmt():
        _last = _eval(n.value, scope);
      case VarDecl():
        final target = n.kind == 'var' ? scope.function : scope;
        for (var i = 0; i < n.targets.length; i++) {
          final value = n.values[i];
          final to = n.targets[i];
          if (value == null && n.kind == 'var' && to is Name && target.vars.containsKey(to.name)) {
            continue;
          }
          _bind(
            to,
            value == null ? undefined : _named(_eval(value, scope), to),
            target,
            scope,
            isConst: n.kind == 'const',
          );
        }
      case FuncDecl():
        break;
      case Return(:final value):
        return _ReturnSignal(value == null ? undefined : _eval(value, scope));
      case If():
        if (truthy(_eval(n.test, scope))) return _exec(n.yes, scope);
        if (n.no != null) return _exec(n.no!, scope);
      case Block(:final body):
        return _execBody(body, _Scope(scope));
      case For():
        return _for(n, scope);
      case ForEach():
        return _forEach(n, scope);
      case While():
        if (n.bodyFirst || truthy(_eval(n.test, scope))) {
          do {
            final signal = _exec(n.body, scope);
            if (identical(signal, _breakSignal)) break;
            if (signal is _ReturnSignal) return signal;
          } while (truthy(_eval(n.test, scope)));
        }
      case Jump(:final isBreak):
        return isBreak ? _breakSignal : _continueSignal;
      case Switch():
        return _switch(n, scope);
      case Throw(:final value):
        final v = _eval(value, scope);
        throw JsThrow(v, n.line);
      case Try():
        return _try(n, scope);
      default:
        _eval(n, scope);
    }
    return null;
  }

  Object? _for(For n, _Scope outer) {
    var scope = _Scope(outer);
    if (n.init != null) _exec(n.init!, scope);
    while (n.test == null || truthy(_eval(n.test!, scope))) {
      final signal = _exec(n.body, scope);
      if (identical(signal, _breakSignal)) break;
      if (signal is _ReturnSignal) return signal;
      // 每一轮的 let 是新的变量，闭包里记住的是当轮的值。
      final next = _Scope(outer);
      scope.vars.forEach((k, v) => next.vars[k] = _Ref(v.value, isConst: v.isConst));
      scope = next;
      if (n.update != null) _eval(n.update!, scope);
    }
    return null;
  }

  Object? _forEach(ForEach n, _Scope outer) {
    final source = _eval(n.source, outer);
    final items = n.keys ? _keysOf(source) : _iterate(source);
    for (final item in items) {
      _charge();
      final scope = _Scope(outer);
      if (n.kind == null) {
        _assignTo(n.target, item, outer);
      } else {
        _bind(n.target, item, n.kind == 'var' ? outer.function : scope, outer, isConst: n.kind == 'const');
      }
      final signal = _exec(n.body, scope);
      if (identical(signal, _breakSignal)) break;
      if (signal is _ReturnSignal) return signal;
    }
    return null;
  }

  Object? _switch(Switch n, _Scope outer) {
    final value = _eval(n.value, outer);
    final scope = _Scope(outer);
    var start = n.cases.indexWhere((c) => c.$1 != null && strictEquals(value, _eval(c.$1!, scope)));
    if (start < 0) start = n.cases.indexWhere((c) => c.$1 == null);
    if (start < 0) return null;
    for (final (_, body) in n.cases.skip(start)) {
      final signal = _execBody(body, scope);
      if (identical(signal, _breakSignal)) return null;
      if (signal != null) return signal;
    }
    return null;
  }

  Object? _try(Try n, _Scope scope) {
    Object? signal;
    final depth = _depth;
    try {
      signal = _exec(n.body, scope);
    } on JsThrow catch (e) {
      _depth = depth;
      if (n.handler == null) {
        final last = _exec(n.finalizer!, scope);
        if (last != null) return last;
        rethrow;
      }
      final inner = _Scope(scope);
      if (n.param != null) _bind(n.param!, e.value, inner, inner);
      try {
        signal = _exec(n.handler!, inner);
      } on JsThrow {
        if (n.finalizer != null) {
          final last = _exec(n.finalizer!, scope);
          if (last != null) return last;
        }
        rethrow;
      }
    }
    if (n.finalizer != null) {
      final last = _exec(n.finalizer!, scope);
      if (last != null) return last;
    }
    return signal;
  }

  // -------------------------------------------------------------------------
  // 赋值和解构
  // -------------------------------------------------------------------------

  /// `const f = () => …` 里的函数以变量名命名，报错时看得懂。
  Object? _named(Object? value, Node target) =>
      value is JsFunction && value.name.isEmpty && target is Name
      ? JsFunction(target.name, value.call, value.members)
      : value;

  /// 声明新变量。
  void _bind(Node target, Object? value, _Scope into, _Scope evalIn, {bool isConst = false}) {
    _destructure(target, value, evalIn, (n, v) {
      if (n is Name) {
        into.vars[n.name] = _Ref(v, isConst: isConst);
      } else {
        _assignTo(n, v, evalIn);
      }
    });
  }

  void _assignTo(Node target, Object? value, _Scope scope) {
    _destructure(target, value, scope, (n, v) {
      switch (n) {
        case Name(:final name):
          final ref = scope.find(name) ?? _fail('变量 $name 没有声明', 'ReferenceError');
          if (ref.isConst) _fail('$name 是 const，不能再赋值');
          ref.value = v;
        case Member():
          _setMember(_eval(n.object, scope), _key(n, scope), v);
        default:
          _fail('不能给这个赋值', 'SyntaxError');
      }
    });
  }

  void _destructure(Node target, Object? value, _Scope scope, void Function(Node, Object?) set) {
    switch (target) {
      case Default():
        _destructure(
          target.target,
          value is JsUndefined ? _eval(target.value, scope) : value,
          scope,
          set,
        );
      case ArrayLit(:final items):
        final list = _iterate(value).toList();
        for (var i = 0; i < items.length; i++) {
          final item = items[i];
          if (item == null) continue;
          if (item is Spread) {
            _destructure(item.value, _list(list.skip(i)), scope, set);
          } else {
            _destructure(item, i < list.length ? list[i] : undefined, scope, set);
          }
        }
      case ObjectLit(:final props):
        if (value == null || value is JsUndefined) _fail('不能从 ${text(value)} 里取值');
        final used = <String>{};
        for (final p in props) {
          if (p.key == null && p.computed == null) {
            final rest = <String, Object?>{};
            for (final k in _keysOf(value)) {
              if (!used.contains(k)) rest[k as String] = _getMember(value, k);
            }
            _destructure(p.value, rest, scope, set);
          } else {
            final key = p.key ?? _toKey(_eval(p.computed!, scope));
            used.add(key);
            _destructure(p.value, _getMember(value, key), scope, set);
          }
        }
      default:
        set(target, value);
    }
  }

  // -------------------------------------------------------------------------
  // 表达式
  // -------------------------------------------------------------------------

  Object? _eval(Node n, _Scope scope) {
    _charge();
    switch (n) {
      case Lit(:final value):
        return value;
      case Name(:final name):
        final ref = scope.find(name);
        if (ref != null) return ref.value;
        if (name == 'undefined') return undefined;
        _line = n.line;
        _fail('变量 $name 没有定义', 'ReferenceError');
      case Member():
        final object = _eval(n.object, scope);
        if (identical(object, _short)) return _short;
        if (n.optional && (object == null || object is JsUndefined)) return _short;
        _line = n.line;
        return _getMember(object, _key(n, scope));
      case Call():
        return _call(n, scope);
      case Chain(:final value):
        final v = _eval(value, scope);
        return identical(v, _short) ? undefined : v;
      case Binary():
        final a = _eval(n.left, scope);
        final b = _eval(n.right, scope);
        _line = n.line;
        return _binary(n.op, a, b);
      case Logical():
        final a = _eval(n.left, scope);
        final keep = switch (n.op) {
          '&&' => !truthy(a),
          '||' => truthy(a),
          _ => a != null && a is! JsUndefined,
        };
        return keep ? a : _eval(n.right, scope);
      case Assign():
        return _assign(n, scope);
      case Cond():
        return _eval(truthy(_eval(n.test, scope)) ? n.yes : n.no, scope);
      case Func():
        return _makeFunction(n, scope);
      case TemplateLit():
        final b = StringBuffer(n.texts.first);
        for (var i = 0; i < n.exprs.length; i++) {
          b
            ..write(text(_eval(n.exprs[i], scope)))
            ..write(n.texts[i + 1]);
        }
        return _bounded(b.toString());
      case ArrayLit(:final items):
        final out = <Object?>[];
        for (final i in items) {
          if (i is Spread) {
            out.addAll(_list(_iterate(_eval(i.value, scope))));
          } else {
            out.add(i == null ? undefined : _eval(i, scope));
          }
        }
        return out;
      case ObjectLit(:final props):
        final out = <String, Object?>{};
        for (final p in props) {
          if (p.key == null && p.computed == null) {
            final from = _eval(p.value, scope);
            for (final k in _keysOf(from)) {
              out[k as String] = _getMember(from, k);
            }
          } else {
            final key = p.key ?? _toKey(_eval(p.computed!, scope));
            out[key] = _eval(p.value, scope);
          }
        }
        return out;
      case RegexLit():
        return _regex(n.source, n.flags);
      case Unary():
        return _unary(n, scope);
      case Update():
        final old = toNumber(_eval(n.target, scope));
        _assignTo(n.target, old + n.delta, scope);
        return n.prefix ? old + n.delta : old;
      case Sequence(:final items):
        Object? last = undefined;
        for (final i in items) {
          last = _eval(i, scope);
        }
        return last;
      case New():
        final callee = _eval(n.callee, scope);
        final args = _args(n.args, scope);
        _line = n.line;
        return _construct(callee, args);
      case This():
        return scope.function.self;
      default:
        _line = n.line;
        _fail('不支持这种写法', 'SyntaxError');
    }
  }

  Object? _assign(Assign n, _Scope scope) {
    if (n.op == '=') {
      final v = _named(_eval(n.value, scope), n.target);
      _line = n.line;
      _assignTo(n.target, v, scope);
      return v;
    }
    final old = _eval(n.target, scope);
    final op = n.op.substring(0, n.op.length - 1);
    final Object? v;
    if (op == '&&' || op == '||' || op == '??') {
      final keep = switch (op) {
        '&&' => !truthy(old),
        '||' => truthy(old),
        _ => old != null && old is! JsUndefined,
      };
      if (keep) return old;
      v = _eval(n.value, scope);
    } else {
      v = _binary(op, old, _eval(n.value, scope));
    }
    _line = n.line;
    _assignTo(n.target, v, scope);
    return v;
  }

  Object? _unary(Unary n, _Scope scope) {
    final target = n.value;
    if (n.op == 'typeof') {
      if (target is Name && target.name != 'undefined' && scope.find(target.name) == null) {
        return 'undefined';
      }
      return typeOf(_eval(target, scope));
    }
    if (n.op == 'delete') {
      if (target is Member) {
        final o = _eval(target.object, scope);
        final key = _key(target, scope);
        if (o is Map<String, Object?>) o.remove(key);
        if (o is List<Object?>) _fail('数组不能 delete，用 splice 或 filter');
      }
      return true;
    }
    final v = _eval(target, scope);
    return switch (n.op) {
      '!' => !truthy(v),
      '-' => -toNumber(v),
      '+' => toNumber(v),
      '~' => (~_int32(v)).toDouble(),
      _ => undefined,
    };
  }

  int _int32(Object? v) {
    final n = toNumber(v);
    return n.isFinite ? n.truncate().toSigned(32) : 0;
  }

  Object? _binary(String op, Object? a, Object? b) {
    if (a is double && b is double) {
      switch (op) {
        case '+':
          return a + b;
        case '-':
          return a - b;
        case '*':
          return a * b;
        case '/':
          return a / b;
        case '<':
          return a < b;
        case '>':
          return a > b;
      }
    }
    switch (op) {
      case '+':
        bool plain(Object? v) => v is double || v is bool || v == null || v is JsUndefined;
        return plain(a) && plain(b) ? toNumber(a) + toNumber(b) : _bounded(text(a) + text(b));
      case '-':
        return toNumber(a) - toNumber(b);
      case '*':
        return toNumber(a) * toNumber(b);
      case '/':
        return toNumber(a) / toNumber(b);
      case '%':
        final x = toNumber(a);
        final y = toNumber(b);
        return x.isInfinite || y == 0 ? double.nan : x.remainder(y);
      case '**':
        return math.pow(toNumber(a), toNumber(b)).toDouble();
      case '===':
        return strictEquals(a, b);
      case '!==':
        return !strictEquals(a, b);
      case '==':
        return _looseEquals(a, b);
      case '!=':
        return !_looseEquals(a, b);
      case '<' || '>' || '<=' || '>=':
        if (a is String && b is String) {
          final c = a.compareTo(b);
          return switch (op) { '<' => c < 0, '>' => c > 0, '<=' => c <= 0, _ => c >= 0 };
        }
        final x = toNumber(a);
        final y = toNumber(b);
        return switch (op) { '<' => x < y, '>' => x > y, '<=' => x <= y, _ => x >= y };
      case 'in':
        final key = _toKey(a);
        if (b is Map<String, Object?>) return b.containsKey(key);
        if (b is List<Object?>) return (int.tryParse(key) ?? b.length) < b.length;
        _fail('in 右边应该是对象');
      case 'instanceof':
        return b is JsFunction && _instanceOf(a, b.name);
      case '&':
        return (_int32(a) & _int32(b)).toDouble();
      case '|':
        return (_int32(a) | _int32(b)).toDouble();
      case '^':
        return (_int32(a) ^ _int32(b)).toDouble();
      case '<<':
        return (_int32(a) << (_int32(b) & 31)).toSigned(32).toDouble();
      case '>>':
        return (_int32(a) >> (_int32(b) & 31)).toDouble();
      case '>>>':
        return (_int32(a).toUnsigned(32) >> (_int32(b) & 31)).toDouble();
    }
    _fail('不支持运算符 $op', 'SyntaxError');
  }

  bool _instanceOf(Object? v, String type) => switch (type) {
    'Array' => v is List,
    'Map' => v is JsMap,
    'Set' => v is JsSet,
    'Date' => v is JsDate,
    'RegExp' => v is JsRegExp,
    'Error' => v is JsError,
    'Function' => v is JsFunction,
    'Object' => !_isValueType(v),
    _ => v is JsError && v.name == type,
  };

  // -------------------------------------------------------------------------
  // 函数
  // -------------------------------------------------------------------------

  JsFunction _makeFunction(Func f, _Scope scope) {
    final simple = f.params.every((p) => p is Name);
    return JsFunction(f.name ?? '', (self, args) {
      if (++_depth > 400) {
        _depth = 0;
        throw JsLimit('函数调用太深了，检查递归有没有出口');
      }
      _charge(2);
      final s = _Scope(scope, isFunction: true, self: f.arrow ? scope.function.self : self);
      if (simple) {
        for (var i = 0; i < f.params.length; i++) {
          s.vars[(f.params[i] as Name).name] = _Ref(i < args.length ? args[i] : undefined);
        }
      } else {
        for (var i = 0; i < f.params.length; i++) {
          final p = f.params[i];
          if (p is Spread) {
            _bind(p.value, _list(args.skip(i)), s, s);
          } else {
            _bind(p, i < args.length ? args[i] : undefined, s, s);
          }
        }
      }
      if (!f.arrow) s.vars['arguments'] = _Ref(args);
      final Object? out;
      if (f.expression != null) {
        out = _eval(f.expression!, s);
      } else {
        _hoist(f.body, s);
        final signal = _execBody(f.body, s);
        out = signal is _ReturnSignal ? signal.value : undefined;
      }
      _depth--;
      return out;
    });
  }

  List<Object?> _args(List<Node> nodes, _Scope scope) {
    final out = <Object?>[];
    for (final a in nodes) {
      if (a is Spread) {
        out.addAll(_list(_iterate(_eval(a.value, scope))));
      } else {
        out.add(_eval(a, scope));
      }
    }
    return out;
  }

  Object? _call(Call n, _Scope scope) {
    final callee = n.callee;
    if (callee is Member) {
      final self = _eval(callee.object, scope);
      if (identical(self, _short)) return _short;
      final missing = self == null || self is JsUndefined;
      if (missing && callee.optional) return _short;
      final key = _key(callee, scope);
      _line = n.line;
      if (missing) _fail('${text(self)} 上没有方法 $key（${_describe(callee.object)} 是 ${text(self)}）');
      // 自己的属性优先，其次内置方法。
      final own = self is Map<String, Object?> ? self[key] : null;
      if (own == null) {
        final method = _methodOf(self, '$key');
        if (method != null) {
          final args = _args(n.args, scope);
          _line = n.line;
          return method(this, self, args);
        }
      }
      final f = own ?? _getMember(self, key);
      if (n.optional && (f == null || f is JsUndefined)) return _short;
      if (f is! JsFunction) _fail('${_describe(callee)} 不是函数');
      final args = _args(n.args, scope);
      _line = n.line;
      return f.call(self, args);
    }
    final f = _eval(callee, scope);
    if (identical(f, _short)) return _short;
    if (n.optional && (f == null || f is JsUndefined)) return _short;
    _line = n.line;
    if (f is! JsFunction) _fail('${_describe(callee)} 不是函数');
    final args = _args(n.args, scope);
    _line = n.line;
    return f.call(undefined, args);
  }

  String _describe(Node n) => switch (n) {
    Name(:final name) => name,
    Member(:final object, :final name) => '${_describe(object)}${name == null ? '[…]' : '.$name'}',
    Call(:final callee) => '${_describe(callee)}(…)',
    Chain(:final value) => _describe(value),
    _ => '这个值',
  };

  Object? _invoke(Object? f, List<Object?> args) {
    if (f is! JsFunction) _fail('这里需要一个函数');
    return f.call(undefined, args);
  }

  Object? _construct(Object? callee, List<Object?> args) {
    if (callee is! JsFunction) _fail('new 后面不是构造函数');
    Object? arg(int i) => i < args.length ? args[i] : undefined;
    switch (callee.name) {
      case 'Map':
        final m = JsMap();
        if (args.isNotEmpty && arg(0) != null && arg(0) is! JsUndefined) {
          for (final e in _iterate(arg(0))) {
            final pair = _iterate(e).toList();
            m.map[pair.isEmpty ? undefined : pair[0]] = pair.length > 1 ? pair[1] : undefined;
          }
        }
        return m;
      case 'Set':
        final s = JsSet();
        if (args.isNotEmpty && arg(0) != null && arg(0) is! JsUndefined) {
          for (final v in _iterate(arg(0))) {
            _charge();
            s.set.add(v);
          }
        }
        return s;
      case 'Date':
        return JsDate(_parseDateArgs(args));
      case 'Array' || 'Object' || 'RegExp' || 'String' || 'Number':
        return callee.call(undefined, args);
      case final name when name.endsWith('Error'):
        return JsError(name, arg(0) is JsUndefined ? '' : text(arg(0)));
      default:
        // 普通函数当构造函数用。
        final self = <String, Object?>{};
        final out = callee.call(self, args);
        return _isValueType(out) ? self : out;
    }
  }

  // -------------------------------------------------------------------------
  // 属性
  // -------------------------------------------------------------------------

  Object _key(Member m, _Scope scope) {
    if (m.name != null) return m.name!;
    final k = _eval(m.computed!, scope);
    if (k is double && k >= 0 && k == k.truncateToDouble() && k < 1e9) return k.toInt();
    return _toKey(k);
  }

  String _toKey(Object? v) => v is String ? v : text(v);

  Object? _getMember(Object? o, Object key) {
    if (o is Map<String, Object?>) {
      final v = o['$key'];
      if (v != null || o.containsKey('$key')) return v;
    } else if (o is List<Object?>) {
      final i = key is int ? key : int.tryParse(key as String);
      if (i != null) return i >= 0 && i < o.length ? o[i] : undefined;
      if (key == 'length') return o.length.toDouble();
      final info = _matchInfo[o];
      if (info != null && info.containsKey(key)) return info[key];
    } else if (o is String) {
      final i = key is int ? key : int.tryParse(key as String);
      if (i != null) return i >= 0 && i < o.length ? o[i] : undefined;
      if (key == 'length') return o.length.toDouble();
    } else if (o == null || o is JsUndefined) {
      _fail('读不到 ${text(o)} 的属性 $key');
    } else if (o is JsMap && key == 'size') {
      return o.map.length.toDouble();
    } else if (o is JsSet && key == 'size') {
      return o.set.length.toDouble();
    } else if (o is JsRegExp) {
      switch (key) {
        case 'source':
          return o.source;
        case 'flags':
          return o.flags;
        case 'lastIndex':
          return o.lastIndex.toDouble();
      }
    } else if (o is JsError) {
      switch (key) {
        case 'name':
          return o.name;
        case 'message':
          return o.message;
        case 'stack':
          return '${o.name}: ${o.message}';
      }
    } else if (o is JsFunction) {
      if (o.members.containsKey(key)) return o.members[key];
      if (key == 'name') return o.name;
    }
    final method = _methodOf(o, '$key');
    if (method != null) return JsFunction('$key', (_, args) => method(this, o as Object, args));
    return undefined;
  }

  void _setMember(Object? o, Object key, Object? value) {
    if (o is Map<String, Object?>) {
      o['$key'] = value;
    } else if (o is List<Object?>) {
      if (key == 'length') {
        final n = toNumber(value).toInt();
        if (n < o.length) o.removeRange(n, o.length);
        return;
      }
      final i = key is int ? key : int.tryParse('$key');
      if (i == null || i < 0) _fail('数组下标不对：$key');
      if (i > o.length + 1000000) _fail('数组下标太大：$key');
      while (o.length <= i) {
        _charge();
        o.add(undefined);
      }
      o[i] = value;
    } else if (o is JsRegExp && key == 'lastIndex') {
      o.lastIndex = toNumber(value).toInt();
    } else {
      _fail('不能给 ${o == null || o is JsUndefined ? text(o) : typeOf(o)} 设置属性 $key');
    }
  }

  List<Object?> _keysOf(Object? o) => switch (o) {
    Map<String, Object?>() => _list(o.keys),
    List<Object?>() => [for (var i = 0; i < o.length; i++) '$i'],
    String() => [for (var i = 0; i < o.length; i++) '$i'],
    _ => const [],
  };

  Iterable<Object?> _iterate(Object? v) => switch (v) {
    // 边遍历边改数组时按 JavaScript 的规矩来，不能用 Dart 的迭代器。
    List<Object?>() => _walk(v),
    String() => v.runes.map(String.fromCharCode),
    JsSet() => v.set.toList(),
    JsMap() => [for (final e in v.map.entries) <Object?>[e.key, e.value]],
    _ => _fail('${typeOf(v) == 'object' ? '这个对象' : text(v)}不能遍历；对象要用 Object.entries(…)'),
  };

  Iterable<Object?> _walk(List<Object?> list) sync* {
    for (var i = 0; i < list.length; i++) {
      yield list[i];
    }
  }

  // -------------------------------------------------------------------------
  // 类型转换
  // -------------------------------------------------------------------------

  static bool truthy(Object? v) => switch (v) {
    null || JsUndefined() => false,
    bool() => v,
    double() => v != 0 && !v.isNaN,
    String() => v.isNotEmpty,
    _ => true,
  };

  static String typeOf(Object? v) => switch (v) {
    JsUndefined() => 'undefined',
    bool() => 'boolean',
    double() => 'number',
    String() => 'string',
    JsFunction() => 'function',
    _ => 'object',
  };

  static final _numeric = RegExp(r'^[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?$');

  static double toNumber(Object? v) {
    switch (v) {
      case double():
        return v;
      case String():
        final s = v.trim();
        if (s.isEmpty) return 0;
        if (_numeric.hasMatch(s)) {
          return double.tryParse(s) ?? double.tryParse(s.replaceFirst(RegExp(r'\.(?=$|[eE])'), '')) ?? double.nan;
        }
        if (s.startsWith(RegExp('0[xX]'))) return int.tryParse(s.substring(2), radix: 16)?.toDouble() ?? double.nan;
        return s == 'Infinity' ? double.infinity : (s == '-Infinity' ? -double.infinity : double.nan);
      case bool():
        return v ? 1 : 0;
      case null:
        return 0;
      case JsDate():
        return v.time?.millisecondsSinceEpoch.toDouble() ?? double.nan;
      case List<Object?>():
        return v.isEmpty ? 0 : (v.length == 1 ? toNumber(v.first) : double.nan);
      default:
        return double.nan;
    }
  }

  static bool strictEquals(Object? a, Object? b) =>
      _isValueType(a) && _isValueType(b) ? a == b : identical(a, b);

  static bool _looseEquals(Object? a, Object? b) {
    bool nil(Object? v) => v == null || v is JsUndefined;
    if (nil(a) || nil(b)) return nil(a) && nil(b);
    if (a.runtimeType == b.runtimeType || !_isValueType(a) && !_isValueType(b)) return strictEquals(a, b);
    return toNumber(a) == toNumber(b);
  }

  String text(Object? v) => switch (v) {
    String() => v,
    double() => numberText(v),
    null => 'null',
    List<Object?>() => _bounded(
      v.map((e) => e == null || e is JsUndefined ? '' : text(e)).join(','),
    ),
    JsDate() => v.time == null ? 'Invalid Date' : _dateText(v.time!),
    JsRegExp() => '/${v.source}/${v.flags}',
    JsError() => '${v.name}: ${v.message}',
    JsFunction() => 'function ${v.name}',
    JsMap() => '[object Map]',
    JsSet() => '[object Set]',
    Map() => '[object Object]',
    _ => v.toString(),
  };

  static String _two(int n) => n.toString().padLeft(2, '0');
  static String _dateText(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${_two(d.month)}-${_two(d.day)} ${_two(d.hour)}:${_two(d.minute)}:${_two(d.second)}';

  static DateTime? _dateFrom(String raw) {
    final s = raw.trim();
    final m = RegExp(
      r'^(\d{4})[-/.年](\d{1,2})[-/.月](\d{1,2})日?(?:[T\s]*(\d{1,2}):(\d{1,2})(?::(\d{1,2})(?:\.\d+)?)?)?(Z|[+-]\d{2}:?\d{2})?$',
    ).firstMatch(s);
    if (m == null) return DateTime.tryParse(s)?.toLocal();
    if (m.group(7) != null) return DateTime.tryParse(s)?.toLocal();
    int g(int i) => int.parse(m.group(i) ?? '0');
    if (g(2) < 1 || g(2) > 12 || g(3) < 1 || g(3) > 31 || g(4) > 24 || g(5) > 59) return null;
    return DateTime(g(1), g(2), g(3), g(4), g(5), g(6));
  }

  DateTime? _parseDateArgs(List<Object?> args) {
    if (args.isEmpty) return DateTime.now();
    final first = args.first;
    if (args.length == 1) {
      if (first is JsDate) return first.time;
      if (first is String) return _dateFrom(first);
      final ms = toNumber(first);
      return ms.isFinite && ms.abs() < 8.64e15 ? DateTime.fromMillisecondsSinceEpoch(ms.toInt()) : null;
    }
    final n = [for (final a in args) toNumber(a)];
    if (n.any((v) => !v.isFinite)) return null;
    int g(int i, int fallback) => i < n.length ? n[i].toInt() : fallback;
    return DateTime(g(0, 0), g(1, 0) + 1, g(2, 1), g(3, 0), g(4, 0), g(5, 0), g(6, 0));
  }

  JsRegExp _regex(String source, String flags) {
    try {
      return JsRegExp(source, flags);
    } on FormatException catch (e) {
      _fail('正则写错了：${e.message}', 'SyntaxError');
    }
  }

  // -------------------------------------------------------------------------
  // JSON
  // -------------------------------------------------------------------------

  /// 普通数据 → JavaScript 的值。
  static Object? fromData(Object? v) => switch (v) {
    num() => v.toDouble(),
    List() => <Object?>[for (final e in v) fromData(e)],
    Map() => <String, Object?>{for (final e in v.entries) '${e.key}': fromData(e.value)},
    _ => v,
  };

  /// JavaScript 的值 → 普通数据；函数和 undefined 去掉，整数变回 int。
  Object? toData(Object? v, [int depth = 0]) {
    if (depth > 60) _fail('数据嵌套太深，可能是循环引用');
    _charge();
    return switch (v) {
      double() => !v.isFinite ? null : (v == v.truncateToDouble() && v.abs() < 9e15 ? v.toInt() : v),
      List<Object?>() => [for (final e in v) toData(e, depth + 1)],
      Map<String, Object?>() => {
        for (final e in v.entries)
          if (e.value is! JsUndefined && e.value is! JsFunction) e.key: toData(e.value, depth + 1),
      },
      JsDate() => v.time == null ? null : _dateText(v.time!),
      JsSet() || JsMap() => {},
      JsUndefined() || JsFunction() => null,
      JsError() || JsRegExp() => text(v),
      _ => v,
    };
  }

  String _json(Object? v, [String? indent]) => _bounded(
    (indent == null ? const JsonEncoder() : JsonEncoder.withIndent(indent)).convert(toData(v)),
  );

  /// 打印用：Map / Set 也看得到内容。
  String _show(Object? v) => switch (v) {
    String() => v,
    JsMap() =>
      'Map(${v.map.length}) ${_json([
        for (final e in v.map.entries) <Object?>[e.key, e.value],
      ])}',
    JsSet() => 'Set(${v.set.length}) ${_json(v.set.toList())}',
    List<Object?>() || Map<String, Object?>() => _json(v),
    _ => text(v),
  };

  void _print(List<Object?> args) {
    if (_printed.length >= maxPrint) return;
    final line = args.map(_show).join(' ');
    if (_printed.length + line.length > maxPrint) {
      _printed
        ..write(line.substring(0, maxPrint - _printed.length))
        ..write('\n…（打印太多，后面的省略了）');
    } else {
      _printed.writeln(line);
    }
  }

  // -------------------------------------------------------------------------
  // 全局对象
  // -------------------------------------------------------------------------

  void _installGlobals() {
    Object? at(List<Object?> a, int i) => i < a.length ? a[i] : undefined;
    JsFunction fn(String name, JsNative f) => JsFunction(name, (_, a) => f(a));
    Map<String, Object?> fns(Map<String, JsNative> all) => {
      for (final e in all.entries) e.key: fn(e.key, e.value),
    };
    void type(String name, JsNative f, [Map<String, JsNative> statics = const {}]) =>
        setGlobal(name, JsFunction(name, (_, a) => f(a), fns(statics)));

    double parseFloat(List<Object?> a) {
      final m = RegExp(r'^\s*([+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)').firstMatch(text(at(a, 0)));
      return m == null ? double.nan : toNumber(m.group(1));
    }

    double parseInt(List<Object?> a) {
      final radix = at(a, 1) is JsUndefined ? 10 : toNumber(at(a, 1)).toInt();
      if (radix < 2 || radix > 36) return double.nan;
      var s = text(at(a, 0)).trim();
      final negative = s.startsWith('-');
      if (negative || s.startsWith('+')) s = s.substring(1);
      var end = 0;
      while (end < s.length && int.tryParse(s[end], radix: radix) != null) {
        end++;
      }
      if (end == 0) return double.nan;
      final v = radix == 10
          ? double.parse(s.substring(0, end))
          : (int.tryParse(s.substring(0, end), radix: radix)?.toDouble() ?? double.nan);
      return negative ? -v : v;
    }

    setGlobal('NaN', double.nan);
    setGlobal('Infinity', double.infinity);
    setNative('print', (a) {
      _print(a);
      return undefined;
    });
    setGlobal('console', fns({
      for (final k in ['log', 'info', 'warn', 'error', 'table'])
        k: (a) {
          _print(a);
          return undefined;
        },
    }));
    setNative('parseFloat', parseFloat);
    setNative('parseInt', parseInt);
    setNative('isNaN', (a) => toNumber(at(a, 0)).isNaN);
    setNative('isFinite', (a) => toNumber(at(a, 0)).isFinite);
    type('Boolean', (a) => truthy(at(a, 0)));
    type('String', (a) => a.isEmpty ? '' : text(a.first), {
      'fromCharCode': (a) => String.fromCharCodes([for (final c in a) toNumber(c).toInt() & 0xffff]),
      'fromCodePoint': (a) => String.fromCharCodes([for (final c in a) toNumber(c).toInt()]),
    });
    type('Number', (a) => a.isEmpty ? 0.0 : toNumber(a.first), {
      'isFinite': (a) => at(a, 0) is double && (a.first! as double).isFinite,
      'isNaN': (a) => at(a, 0) is double && (a.first! as double).isNaN,
      'isInteger': (a) {
        final v = at(a, 0);
        return v is double && v.isFinite && v == v.truncateToDouble();
      },
      'parseFloat': parseFloat,
      'parseInt': parseInt,
    });
    type(
      'Array',
      (a) {
        if (a.length == 1 && a.first is double) {
          final n = (a.first! as double).toInt();
          if (n < 0 || n > 1000000) _fail('数组长度不对');
          _charge(n);
          return List<Object?>.filled(n, undefined, growable: true);
        }
        return [...a];
      },
      {
        'isArray': (a) => at(a, 0) is List,
        'of': (a) => [...a],
        'from': (a) {
          final source = at(a, 0);
          final List<Object?> items;
          if (source is Map<String, Object?>) {
            final n = toNumber(source['length']);
            if (!n.isFinite || n > 1000000) _fail('Array.from 的参数不能遍历');
            items = _list(Iterable.generate(n.toInt(), (i) => source['$i'] ?? undefined));
          } else {
            items = _list(_iterate(source));
          }
          final map = at(a, 1);
          if (map is JsUndefined) return items;
          return [for (var i = 0; i < items.length; i++) _invoke(map, [items[i], i.toDouble()])];
        },
      },
    );
    type('Object', (a) => a.isEmpty ? <String, Object?>{} : a.first, {
      'keys': (a) => _keysOf(at(a, 0)),
      'values': (a) => [for (final k in _keysOf(at(a, 0))) _getMember(a.first, k! as String)],
      'entries': (a) => <Object?>[
        for (final k in _keysOf(at(a, 0))) <Object?>[k, _getMember(a.first, k! as String)],
      ],
      'assign': (a) {
        final to = at(a, 0);
        for (final from in a.skip(1)) {
          for (final k in _keysOf(from)) {
            _setMember(to, k! as String, _getMember(from, k as String));
          }
        }
        return to;
      },
      'fromEntries': (a) {
        final out = <String, Object?>{};
        for (final e in _iterate(at(a, 0))) {
          final pair = _iterate(e).toList();
          out[_toKey(pair.first)] = pair.length > 1 ? pair[1] : undefined;
        }
        return out;
      },
      'groupBy': (a) {
        final out = <String, Object?>{};
        var i = 0.0;
        for (final v in _iterate(at(a, 0))) {
          final key = _toKey(_invoke(at(a, 1), [v, i++]));
          (out.putIfAbsent(key, () => <Object?>[])! as List<Object?>).add(v);
        }
        return out;
      },
      'freeze': (a) => at(a, 0),
      'hasOwn': (a) => _binary('in', at(a, 1), at(a, 0)),
    });
    setGlobal('JSON', fns({
      'stringify': (a) {
        final v = at(a, 0);
        if (v is JsUndefined || v is JsFunction) return undefined;
        final indent = at(a, 2);
        return _json(v, switch (indent) {
          double() when indent > 0 => ' ' * math.min(indent.toInt(), 8),
          String() when indent.isNotEmpty => indent,
          _ => null,
        });
      },
      'parse': (a) {
        try {
          return fromData(jsonDecode(text(at(a, 0))));
        } on FormatException catch (e) {
          _fail('JSON 格式不对：${e.message}', 'SyntaxError');
        }
      },
    }));
    double Function(List<Object?>) one(num Function(double) f) => (a) {
      final v = toNumber(at(a, 0));
      return v.isFinite ? f(v).toDouble() : v;
    };
    double fold(List<Object?> a, double start, double Function(double, double) f) {
      var out = start;
      for (final v in a) {
        final n = toNumber(v);
        if (n.isNaN) return n;
        out = f(out, n);
      }
      return out;
    }

    setGlobal('Math', {
      'PI': math.pi,
      'E': math.e,
      ...fns({
        'abs': one((v) => v.abs()),
        'floor': one((v) => v.floorToDouble()),
        'ceil': one((v) => v.ceilToDouble()),
        // JavaScript 的 .5 往正无穷方向进位，和 Dart 不同。
        'round': one((v) => (v + 0.5).floorToDouble()),
        'trunc': one((v) => v.truncateToDouble()),
        'sign': one((v) => v.sign),
        'sqrt': one((v) => math.sqrt(v)),
        'log': one((v) => math.log(v)),
        'log10': one((v) => math.log(v) / math.ln10),
        'exp': one((v) => math.exp(v)),
        'pow': (a) => math.pow(toNumber(at(a, 0)), toNumber(at(a, 1))).toDouble(),
        'max': (a) => fold(a, double.negativeInfinity, math.max),
        'min': (a) => fold(a, double.infinity, math.min),
        'random': (_) => math.Random().nextDouble(),
      }),
    });
    type('Map', (_) => _fail('要写 new Map()'));
    type('Set', (_) => _fail('要写 new Set()'));
    type('RegExp', (a) {
      final s = at(a, 0);
      final flags = at(a, 1) is JsUndefined ? (s is JsRegExp ? s.flags : '') : text(at(a, 1));
      return _regex(s is JsRegExp ? s.source : text(s), flags);
    });
    type('Date', (_) => _dateText(DateTime.now()), {
      'now': (_) => DateTime.now().millisecondsSinceEpoch.toDouble(),
      'parse': (a) => toNumber(JsDate(_dateFrom(text(at(a, 0))))),
    });
    for (final name in ['Error', 'TypeError', 'RangeError', 'SyntaxError', 'ReferenceError']) {
      type(name, (a) => JsError(name, at(a, 0) is JsUndefined ? '' : text(at(a, 0))));
    }
  }
}

// ---------------------------------------------------------------------------
// 内置方法
// ---------------------------------------------------------------------------

typedef _Method = Object? Function(JsRuntime r, Object self, List<Object?> a);

_Method? _methodOf(Object? self, String name) => switch (self) {
  String() => _stringMethods[name],
  List<Object?>() => _arrayMethods[name],
  double() => _numberMethods[name],
  JsMap() => _mapMethods[name],
  JsSet() => _setMethods[name],
  JsDate() => _dateMethods[name],
  JsRegExp() => _regexMethods[name],
  JsFunction() => _functionMethods[name],
  bool() || JsError() => name == 'toString' ? ((r, s, _) => r.text(s)) : null,
  Map<String, Object?>() => _objectMethods[name],
  _ => null,
};

Object? _arg(List<Object?> a, int i) => i < a.length ? a[i] : undefined;

/// slice 一类方法的下标：可以是负数，省略时用 [fallback]。
int _index(List<Object?> a, int i, int length, int fallback) {
  final v = _arg(a, i);
  if (v is JsUndefined) return fallback;
  final n = JsRuntime.toNumber(v);
  if (n.isNaN) return 0;
  final k = n.isInfinite ? (n > 0 ? length : 0) : n.truncate();
  return (k < 0 ? k + length : k).clamp(0, length);
}

final Map<String, _Method> _objectMethods = {
  'hasOwnProperty': (r, s, a) => (s as Map).containsKey(r.text(_arg(a, 0))),
  'toString': (r, s, a) => r.text(s),
};

final Map<String, _Method> _functionMethods = {
  'call': (r, s, a) => (s as JsFunction).call(_arg(a, 0), a.skip(1).toList()),
  'apply': (r, s, a) =>
      (s as JsFunction).call(_arg(a, 0), _arg(a, 1) is List<Object?> ? a[1]! as List<Object?> : const []),
  'bind': (r, s, a) {
    final bound = a.skip(1).toList();
    return JsFunction((s as JsFunction).name, (_, more) => s.call(_arg(a, 0), [...bound, ...more]));
  },
};

final Map<String, _Method> _numberMethods = {
  'toFixed': (r, s, a) {
    final digits = _arg(a, 0) is JsUndefined ? 0 : JsRuntime.toNumber(a[0]).toInt();
    if (digits < 0 || digits > 20) r._fail('toFixed 的位数不对', 'RangeError');
    final v = s as double;
    return v.isFinite ? v.toStringAsFixed(digits) : r.text(v);
  },
  'toString': (r, s, a) {
    final radix = _arg(a, 0) is JsUndefined ? 10 : JsRuntime.toNumber(a[0]).toInt();
    if (radix < 2 || radix > 36) r._fail('进制不对', 'RangeError');
    return radix == 10 ? r.text(s) : (s as double).toInt().toRadixString(radix);
  },
  'toLocaleString': (r, s, a) {
    final parts = r.text(((s as double) * 1000).roundToDouble() / 1000).split('.');
    parts[0] = parts[0].replaceAllMapped(RegExp(r'(\d)(?=(\d{3})+$)'), (m) => '${m[1]},');
    return parts.join('.');
  },
  'valueOf': (r, s, a) => s,
};

final Map<String, _Method> _regexMethods = {
  'test': (r, s, a) => r._regexExec(s as JsRegExp, r.text(_arg(a, 0))) != null,
  'exec': (r, s, a) => r._regexExec(s as JsRegExp, r.text(_arg(a, 0))),
  'toString': (r, s, a) => r.text(s),
};

extension _RegexSupport on JsRuntime {
  RegExpMatch? _firstMatch(JsRegExp re, String s, int from) {
    _charge(1 + (s.length >> 4));
    return re.re.allMatches(s, from).firstOrNull;
  }

  List<Object?> _matchResult(RegExpMatch m, String input) {
    final out = <Object?>[for (var i = 0; i <= m.groupCount; i++) m.group(i) ?? undefined];
    _matchInfo[out] = {
      'index': m.start.toDouble(),
      'input': input,
      'groups': m.groupNames.isEmpty
          ? undefined
          : <String, Object?>{for (final n in m.groupNames) n: m.namedGroup(n) ?? undefined},
    };
    return out;
  }

  List<Object?>? _regexExec(JsRegExp re, String s) {
    final from = re.global ? re.lastIndex : 0;
    final m = from > s.length ? null : _firstMatch(re, s, from);
    if (re.global) re.lastIndex = m == null ? 0 : (m.end == m.start ? m.end + 1 : m.end);
    return m == null ? null : _matchResult(m, s);
  }

  String _replace(String s, List<Object?> a, {required bool all}) {
    final pattern = _arg(a, 0);
    final by = _arg(a, 1);
    final Pattern p = pattern is JsRegExp ? pattern.re : text(pattern);
    final every = pattern is JsRegExp ? pattern.global : all;
    _charge(1 + (s.length >> 4));
    String one(Match m) {
      _charge();
      final groups = [for (var i = 0; i <= m.groupCount; i++) m.group(i)];
      if (by is JsFunction) {
        return text(
          by.call(undefined, [
            for (final g in groups) g ?? undefined,
            m.start.toDouble(),
            s,
          ]),
        );
      }
      return text(by).replaceAllMapped(RegExp(r'\$(\$|&|\d{1,2}|<[^>]+>)'), (t) {
        final k = t.group(1)!;
        if (k == r'$') return r'$';
        if (k == '&') return m.group(0)!;
        if (k.startsWith('<')) {
          return m is RegExpMatch && m.groupNames.contains(k.substring(1, k.length - 1))
              ? m.namedGroup(k.substring(1, k.length - 1)) ?? ''
              : '';
        }
        final i = int.parse(k);
        return i > 0 && i < groups.length ? groups[i] ?? '' : t.group(0)!;
      });
    }

    return _bounded(every ? s.replaceAllMapped(p, one) : s.replaceFirstMapped(p, one));
  }
}

final Map<String, _Method> _stringMethods = {
  'toString': (r, s, a) => s,
  'valueOf': (r, s, a) => s,
  'trim': (r, s, a) => (s as String).trim(),
  'trimStart': (r, s, a) => (s as String).trimLeft(),
  'trimEnd': (r, s, a) => (s as String).trimRight(),
  'toUpperCase': (r, s, a) => (s as String).toUpperCase(),
  'toLowerCase': (r, s, a) => (s as String).toLowerCase(),
  'normalize': (r, s, a) => s,
  'charAt': (r, s, a) {
    final i = JsRuntime.toNumber(_arg(a, 0));
    final k = i.isNaN ? 0 : i.toInt();
    return k >= 0 && k < (s as String).length ? s[k] : '';
  },
  'charCodeAt': (r, s, a) {
    final i = JsRuntime.toNumber(_arg(a, 0));
    final k = i.isNaN ? 0 : i.toInt();
    return k >= 0 && k < (s as String).length ? s.codeUnitAt(k).toDouble() : double.nan;
  },
  'codePointAt': (r, s, a) {
    final i = JsRuntime.toNumber(_arg(a, 0));
    final k = i.isNaN ? 0 : i.toInt();
    return k >= 0 && k < (s as String).length ? s.substring(k).runes.first.toDouble() : undefined;
  },
  'at': (r, s, a) {
    final n = JsRuntime.toNumber(_arg(a, 0));
    var k = n.isNaN ? 0 : n.toInt();
    if (k < 0) k += (s as String).length;
    return k >= 0 && k < (s as String).length ? s[k] : undefined;
  },
  'includes': (r, s, a) => (s as String).contains(r.text(_arg(a, 0)), _index(a, 1, s.length, 0)),
  'startsWith': (r, s, a) => (s as String).startsWith(r.text(_arg(a, 0)), _index(a, 1, s.length, 0)),
  'endsWith': (r, s, a) => (s as String).endsWith(r.text(_arg(a, 0))),
  'indexOf': (r, s, a) =>
      (s as String).indexOf(r.text(_arg(a, 0)), _index(a, 1, s.length, 0)).toDouble(),
  'lastIndexOf': (r, s, a) => (s as String).lastIndexOf(r.text(_arg(a, 0))).toDouble(),
  'slice': (r, s, a) {
    final n = (s as String).length;
    final from = _index(a, 0, n, 0);
    final to = _index(a, 1, n, n);
    return from < to ? s.substring(from, to) : '';
  },
  'substring': (r, s, a) {
    final n = (s as String).length;
    int k(int i, int fallback) {
      final v = _arg(a, i);
      if (v is JsUndefined) return fallback;
      final d = JsRuntime.toNumber(v);
      return d.isNaN ? 0 : (d.isInfinite ? (d > 0 ? n : 0) : d.toInt().clamp(0, n));
    }

    final x = k(0, 0);
    final y = k(1, n);
    return s.substring(math.min(x, y), math.max(x, y));
  },
  'substr': (r, s, a) {
    final n = (s as String).length;
    final from = _index(a, 0, n, 0);
    final count = _arg(a, 1) is JsUndefined ? n : JsRuntime.toNumber(a[1]).toInt();
    return s.substring(from, (from + math.max<int>(count, 0)).clamp(from, n));
  },
  'split': (r, s, a) {
    final by = _arg(a, 0);
    final str = s as String;
    if (by is JsUndefined) return <Object?>[str];
    final Pattern p = by is JsRegExp ? by.re : r.text(by);
    final parts = str.isEmpty && p != '' ? [''] : str.split(p);
    final limit = _arg(a, 1);
    return r._list(limit is JsUndefined ? parts : parts.take(JsRuntime.toNumber(limit).toInt()));
  },
  'repeat': (r, s, a) {
    final n = JsRuntime.toNumber(_arg(a, 0));
    if (n.isNaN || n < 0 || n * (s as String).length > 5000000) r._fail('repeat 的次数不对', 'RangeError');
    return r._bounded(s * n.toInt());
  },
  'padStart': (r, s, a) => _pad(r, s as String, a, start: true),
  'padEnd': (r, s, a) => _pad(r, s as String, a, start: false),
  'concat': (r, s, a) => r._bounded([s as String, ...a.map(r.text)].join()),
  'localeCompare': (r, s, a) => (s as String).compareTo(r.text(_arg(a, 0))).sign.toDouble(),
  'replace': (r, s, a) => r._replace(s as String, a, all: false),
  'replaceAll': (r, s, a) => r._replace(s as String, a, all: true),
  'match': (r, s, a) {
    final p = _arg(a, 0);
    final re = p is JsRegExp ? p : r._regex(r.text(p), '');
    if (!re.global) return r._regexExec(re, s as String);
    final all = r._list(re.re.allMatches(s as String).map((m) => m.group(0)));
    return all.isEmpty ? null : all;
  },
  'matchAll': (r, s, a) {
    final p = _arg(a, 0);
    final re = p is JsRegExp ? p : r._regex(RegExp.escape(r.text(p)), 'g');
    return r._list(re.re.allMatches(s as String).map((m) => r._matchResult(m, s)));
  },
  'search': (r, s, a) {
    final p = _arg(a, 0);
    final re = p is JsRegExp ? p : r._regex(r.text(p), '');
    return (r._firstMatch(re, s as String, 0)?.start ?? -1).toDouble();
  },
};

String _pad(JsRuntime r, String s, List<Object?> a, {required bool start}) {
  final width = JsRuntime.toNumber(_arg(a, 0));
  final fill = _arg(a, 1) is JsUndefined ? ' ' : r.text(a[1]);
  final need = (width.isNaN ? 0 : width.toInt()) - s.length;
  if (need <= 0 || fill.isEmpty) return s;
  if (need > 100000) r._fail('补齐的长度太大', 'RangeError');
  final pad = (fill * (need ~/ fill.length + 1)).substring(0, need);
  return start ? pad + s : s + pad;
}

/// 逐个调用回调 (item, index, array)。
Iterable<(int, Object?, Object?)> _each(JsRuntime r, List<Object?> list, Object? f, {bool fromEnd = false}) sync* {
  if (f is! JsFunction) r._fail('这里需要一个函数');
  final n = list.length;
  for (var k = 0; k < n; k++) {
    final i = fromEnd ? n - 1 - k : k;
    if (i >= list.length) return;
    r._charge();
    final item = list[i];
    yield (i, item, f.call(undefined, [item, i.toDouble(), list]));
  }
}

void _flatten(JsRuntime r, List<Object?> from, List<Object?> into, int depth) {
  for (final v in from) {
    r._charge();
    if (v is List<Object?> && depth > 0) {
      _flatten(r, v, into, depth - 1);
    } else {
      into.add(v);
    }
  }
}

List<Object?> _sorted(JsRuntime r, List<Object?> list, Object? by) {
  final int Function(Object?, Object?) compare;
  if (by is JsUndefined) {
    compare = (a, b) => r.text(a).compareTo(r.text(b));
  } else {
    compare = (a, b) {
      final v = JsRuntime.toNumber(r._invoke(by, [a, b]));
      return v.isNaN ? 0 : v.sign.toInt();
    };
  }
  // 归并排序：稳定，而且比较函数写得不一致也不会出错。
  List<Object?> sort(List<Object?> l) {
    if (l.length < 2) return l;
    final mid = l.length ~/ 2;
    final x = sort(l.sublist(0, mid));
    final y = sort(l.sublist(mid));
    final out = <Object?>[];
    var i = 0;
    var j = 0;
    while (i < x.length && j < y.length) {
      r._charge();
      out.add(compare(x[i], y[j]) <= 0 ? x[i++] : y[j++]);
    }
    return out
      ..addAll(x.skip(i))
      ..addAll(y.skip(j));
  }

  return sort([...list]);
}

bool _sameValueZero(Object? a, Object? b) =>
    JsRuntime.strictEquals(a, b) || (a is double && b is double && a.isNaN && b.isNaN);

final Map<String, _Method> _arrayMethods = {
  'toString': (r, s, a) => r.text(s),
  'push': (r, s, a) {
    r._charge(a.length);
    return ((s as List<Object?>)..addAll(a)).length.toDouble();
  },
  'pop': (r, s, a) => (s as List<Object?>).isEmpty ? undefined : s.removeLast(),
  'shift': (r, s, a) {
    r._charge(1 + ((s as List).length >> 4));
    return s.isEmpty ? undefined : (s as List<Object?>).removeAt(0);
  },
  'unshift': (r, s, a) {
    r._charge(1 + ((s as List).length >> 4));
    return ((s as List<Object?>)..insertAll(0, a)).length.toDouble();
  },
  'slice': (r, s, a) {
    final n = (s as List<Object?>).length;
    final from = _index(a, 0, n, 0);
    final to = _index(a, 1, n, n);
    return from < to ? r._list(s.sublist(from, to)) : <Object?>[];
  },
  'splice': (r, s, a) {
    final list = s as List<Object?>;
    final from = _index(a, 0, list.length, 0);
    final count = a.length < 2
        ? list.length - from
        : JsRuntime.toNumber(a[1]).toInt().clamp(0, list.length - from);
    final removed = r._list(list.sublist(from, from + count));
    list.replaceRange(from, from + count, a.skip(2));
    return removed;
  },
  'concat': (r, s, a) => r._list([
    ...s as List<Object?>,
    for (final v in a)
      if (v is List<Object?>) ...v else v,
  ]),
  'join': (r, s, a) {
    final by = _arg(a, 0) is JsUndefined ? ',' : r.text(a[0]);
    return r._bounded(
      (s as List<Object?>).map((v) => v == null || v is JsUndefined ? '' : r.text(v)).join(by),
    );
  },
  'reverse': (r, s, a) {
    final list = s as List<Object?>;
    list.setAll(0, r._list(list.reversed.toList()));
    return list;
  },
  'toReversed': (r, s, a) => r._list((s as List<Object?>).reversed),
  'sort': (r, s, a) {
    final list = s as List<Object?>;
    final sorted = _sorted(r, list, _arg(a, 0));
    list
      ..clear()
      ..addAll(sorted);
    return list;
  },
  'toSorted': (r, s, a) => _sorted(r, s as List<Object?>, _arg(a, 0)),
  'indexOf': (r, s, a) {
    r._charge(1 + ((s as List).length >> 3));
    return (s as List<Object?>).indexWhere((v) => JsRuntime.strictEquals(v, _arg(a, 0))).toDouble();
  },
  'lastIndexOf': (r, s, a) =>
      (s as List<Object?>).lastIndexWhere((v) => JsRuntime.strictEquals(v, _arg(a, 0))).toDouble(),
  'includes': (r, s, a) {
    r._charge(1 + ((s as List).length >> 3));
    return (s as List<Object?>).any((v) => _sameValueZero(v, _arg(a, 0)));
  },
  'at': (r, s, a) {
    final n = JsRuntime.toNumber(_arg(a, 0));
    var k = n.isNaN ? 0 : n.toInt();
    if (k < 0) k += (s as List).length;
    return k >= 0 && k < (s as List<Object?>).length ? s[k] : undefined;
  },
  'map': (r, s, a) => <Object?>[for (final (_, _, v) in _each(r, s as List<Object?>, _arg(a, 0))) v],
  'filter': (r, s, a) => <Object?>[
    for (final (_, item, v) in _each(r, s as List<Object?>, _arg(a, 0)))
      if (JsRuntime.truthy(v)) item,
  ],
  'forEach': (r, s, a) {
    for (final _ in _each(r, s as List<Object?>, _arg(a, 0))) {}
    return undefined;
  },
  'some': (r, s, a) => _each(r, s as List<Object?>, _arg(a, 0)).any((e) => JsRuntime.truthy(e.$3)),
  'every': (r, s, a) => _each(r, s as List<Object?>, _arg(a, 0)).every((e) => JsRuntime.truthy(e.$3)),
  'find': (r, s, a) {
    for (final (_, item, v) in _each(r, s as List<Object?>, _arg(a, 0))) {
      if (JsRuntime.truthy(v)) return item;
    }
    return undefined;
  },
  'findIndex': (r, s, a) {
    for (final (i, _, v) in _each(r, s as List<Object?>, _arg(a, 0))) {
      if (JsRuntime.truthy(v)) return i.toDouble();
    }
    return -1.0;
  },
  'findLast': (r, s, a) {
    for (final (_, item, v) in _each(r, s as List<Object?>, _arg(a, 0), fromEnd: true)) {
      if (JsRuntime.truthy(v)) return item;
    }
    return undefined;
  },
  'findLastIndex': (r, s, a) {
    for (final (i, _, v) in _each(r, s as List<Object?>, _arg(a, 0), fromEnd: true)) {
      if (JsRuntime.truthy(v)) return i.toDouble();
    }
    return -1.0;
  },
  'reduce': (r, s, a) => _reduce(r, s as List<Object?>, a),
  'reduceRight': (r, s, a) => _reduce(r, (s as List<Object?>).reversed.toList(), a),
  'flat': (r, s, a) {
    final out = <Object?>[];
    final depth = _arg(a, 0) is JsUndefined ? 1.0 : JsRuntime.toNumber(a[0]);
    _flatten(r, s as List<Object?>, out, depth.isFinite ? depth.toInt() : 50);
    return out;
  },
  'flatMap': (r, s, a) {
    final out = <Object?>[];
    _flatten(r, [for (final (_, _, v) in _each(r, s as List<Object?>, _arg(a, 0))) v], out, 1);
    return out;
  },
  'fill': (r, s, a) {
    final list = s as List<Object?>;
    r._charge(list.length);
    final to = _index(a, 2, list.length, list.length);
    for (var i = _index(a, 1, list.length, 0); i < to; i++) {
      list[i] = _arg(a, 0);
    }
    return list;
  },
  'keys': (r, s, a) => <Object?>[for (var i = 0; i < (s as List).length; i++) i.toDouble()],
  'values': (r, s, a) => r._list(s as List<Object?>),
  'entries': (r, s, a) => <Object?>[
    for (var i = 0; i < (s as List).length; i++) <Object?>[i.toDouble(), s[i]],
  ],
};

Object? _reduce(JsRuntime r, List<Object?> list, List<Object?> a) {
  final f = _arg(a, 0);
  var i = 0;
  Object? acc;
  if (a.length > 1) {
    acc = a[1];
  } else {
    if (list.isEmpty) r._fail('空数组的 reduce 要给初始值');
    acc = list[i++];
  }
  for (; i < list.length; i++) {
    r._charge();
    acc = r._invoke(f, [acc, list[i], i.toDouble(), list]);
  }
  return acc;
}

final Map<String, _Method> _mapMethods = {
  'get': (r, s, a) {
    final m = (s as JsMap).map;
    final v = m[_arg(a, 0)];
    return v != null || m.containsKey(_arg(a, 0)) ? v : undefined;
  },
  'set': (r, s, a) {
    (s as JsMap).map[_arg(a, 0)] = _arg(a, 1);
    return s;
  },
  'has': (r, s, a) => (s as JsMap).map.containsKey(_arg(a, 0)),
  'delete': (r, s, a) {
    final had = (s as JsMap).map.containsKey(_arg(a, 0));
    s.map.remove(_arg(a, 0));
    return had;
  },
  'clear': (r, s, a) {
    (s as JsMap).map.clear();
    return undefined;
  },
  'keys': (r, s, a) => r._list((s as JsMap).map.keys),
  'values': (r, s, a) => r._list((s as JsMap).map.values),
  'entries': (r, s, a) => r._list(r._iterate(s)),
  'forEach': (r, s, a) {
    for (final e in (s as JsMap).map.entries.toList()) {
      r._invoke(_arg(a, 0), [e.value, e.key, s]);
    }
    return undefined;
  },
};

final Map<String, _Method> _setMethods = {
  'add': (r, s, a) {
    (s as JsSet).set.add(_arg(a, 0));
    return s;
  },
  'has': (r, s, a) => (s as JsSet).set.contains(_arg(a, 0)),
  'delete': (r, s, a) => (s as JsSet).set.remove(_arg(a, 0)),
  'clear': (r, s, a) {
    (s as JsSet).set.clear();
    return undefined;
  },
  'values': (r, s, a) => r._list((s as JsSet).set),
  'keys': (r, s, a) => r._list((s as JsSet).set),
  'forEach': (r, s, a) {
    for (final v in (s as JsSet).set.toList()) {
      r._invoke(_arg(a, 0), [v, v, s]);
    }
    return undefined;
  },
};

_Method _dateGet(num Function(DateTime d) f) =>
    (r, s, a) => (s as JsDate).time == null ? double.nan : f(s.time!).toDouble();

_Method _dateSet(DateTime Function(DateTime d, List<int> n) f) => (r, s, a) {
  final d = (s as JsDate).time;
  final n = [for (final v in a) JsRuntime.toNumber(v)];
  s.time = d == null || n.isEmpty || n.any((v) => !v.isFinite) ? null : f(d, [for (final v in n) v.toInt()]);
  return JsRuntime.toNumber(s);
};

final Map<String, _Method> _dateMethods = {
  'getFullYear': _dateGet((d) => d.year),
  'getMonth': _dateGet((d) => d.month - 1),
  'getDate': _dateGet((d) => d.day),
  'getDay': _dateGet((d) => d.weekday % 7),
  'getHours': _dateGet((d) => d.hour),
  'getMinutes': _dateGet((d) => d.minute),
  'getSeconds': _dateGet((d) => d.second),
  'getMilliseconds': _dateGet((d) => d.millisecond),
  'getTime': _dateGet((d) => d.millisecondsSinceEpoch),
  'valueOf': _dateGet((d) => d.millisecondsSinceEpoch),
  'getTimezoneOffset': _dateGet((d) => -d.timeZoneOffset.inMinutes),
  'setFullYear': _dateSet(
    (d, n) => DateTime(n[0], n.length > 1 ? n[1] + 1 : d.month, n.length > 2 ? n[2] : d.day, d.hour, d.minute, d.second),
  ),
  'setMonth': _dateSet(
    (d, n) => DateTime(d.year, n[0] + 1, n.length > 1 ? n[1] : d.day, d.hour, d.minute, d.second),
  ),
  'setDate': _dateSet((d, n) => DateTime(d.year, d.month, n[0], d.hour, d.minute, d.second)),
  'setHours': _dateSet(
    (d, n) => DateTime(
      d.year, d.month, d.day, n[0], n.length > 1 ? n[1] : d.minute, n.length > 2 ? n[2] : d.second,
    ),
  ),
  'setMinutes': _dateSet(
    (d, n) => DateTime(d.year, d.month, d.day, d.hour, n[0], n.length > 1 ? n[1] : d.second),
  ),
  'setSeconds': _dateSet((d, n) => DateTime(d.year, d.month, d.day, d.hour, d.minute, n[0])),
  'toISOString': (r, s, a) =>
      (s as JsDate).time?.toUtc().toIso8601String() ?? r._fail('日期无效', 'RangeError'),
  'toString': (r, s, a) => r.text(s),
  'toLocaleString': (r, s, a) => r.text(s),
  'toLocaleDateString': (r, s, a) => r.text(s).split(' ').first,
  'toLocaleTimeString': (r, s, a) => r.text(s).split(' ').last,
};
