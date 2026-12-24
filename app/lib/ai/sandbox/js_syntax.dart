/// 小型 JavaScript 解释器的语法部分：源码 → 语法树。
///
/// 只收处理数据用得上的语法；类、异步、模块、生成器会直接报「不支持」。
library;

class JsSyntaxError implements Exception {
  const JsSyntaxError(this.message, this.line);
  final String message;
  final int line;
  @override
  String toString() => '第 $line 行语法错误：$message';
}

enum T { ident, keyword, number, string, template, regex, punct, eof }

class Token {
  Token(this.type, this.text, this.line, this.newlineBefore, {this.value});
  final T type;
  final String text;
  final int line;
  final bool newlineBefore;

  /// number: double；string: 转义后的内容；template: [文字, 源码, 文字, …]；regex: (source, flags)。
  final Object? value;
}

const _keywords = {
  'var', 'let', 'const', 'function', 'return', 'if', 'else', 'for', 'while', 'do', 'break', 'continue',
  'switch', 'case', 'default', 'throw', 'try', 'catch', 'finally', 'new', 'typeof', 'delete', 'void',
  'in', 'instanceof', 'this', 'null', 'true', 'false', 'class', 'async', 'await', 'import', 'export',
  'yield', 'with', 'debugger', 'super', 'extends',
};

const _puncts = [
  '>>>=', '...', '===', '!==', '**=', '<<=', '>>=', '>>>', '&&=', '||=', '??=', '=>', '==', '!=', '<=', '>=',
  '&&', '||', '??', '?.', '++', '--', '+=', '-=', '*=', '/=', '%=', '&=', '|=', '^=', '<<', '>>', '**',
  '{', '}', '(', ')', '[', ']', ';', ',', '<', '>', '+', '-', '*', '/', '%', '&', '|', '^', '!', '~', '?', ':', '=', '.',
];

bool _isDigit(int c) => c >= 48 && c <= 57;
bool _isSpace(int c) =>
    c == 32 || (c >= 9 && c <= 13) || c == 0xa0 || c == 0xfeff || c == 0x3000 || c == 0x2028 || c == 0x2029;
bool _isIdentStart(int c) =>
    (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36 || (c > 127 && !_isSpace(c));
bool _isIdentPart(int c) => _isIdentStart(c) || _isDigit(c);

final _numberRe = RegExp(r'0[xX][0-9a-fA-F_]+|0[bB][01_]+|(?:\d[\d_]*)?\.?\d*(?:[eE][+-]?\d+)?');

List<Token> tokenize(String src, [int line = 1]) {
  final out = <Token>[];
  var i = 0;
  var newline = false;
  int at(int k) => k < src.length ? src.codeUnitAt(k) : -1;

  /// 前面是一个值时 `/` 是除号，否则是正则的开头。
  bool afterValue() {
    if (out.isEmpty) return false;
    final t = out.last;
    return switch (t.type) {
      T.ident || T.number || T.string || T.template || T.regex => true,
      T.keyword => const {'this', 'null', 'true', 'false'}.contains(t.text),
      T.punct => const {')', ']', '}', '++', '--'}.contains(t.text),
      T.eof => false,
    };
  }

  void add(T type, String text, [Object? value]) {
    out.add(Token(type, text, line, newline, value: value));
    newline = false;
  }

  /// 读一个转义，返回 (内容, 下一个位置)。
  (String, int) escape(int k) {
    if (k >= src.length) throw JsSyntaxError('字符串没有结束', line);
    String hex(String s) =>
        String.fromCharCode(int.tryParse(s, radix: 16) ?? (throw JsSyntaxError('转义写错了', line)));
    switch (src[k]) {
      case 'n':
        return ('\n', k + 1);
      case 't':
        return ('\t', k + 1);
      case 'r':
        return ('\r', k + 1);
      case 'b':
        return ('\b', k + 1);
      case 'f':
        return ('\f', k + 1);
      case 'v':
        return ('\v', k + 1);
      case '0':
        return ('\u0000', k + 1);
      case '\n':
        line++;
        return ('', k + 1);
      case 'x' when k + 3 <= src.length:
        return (hex(src.substring(k + 1, k + 3)), k + 3);
      case 'u':
        if (at(k + 1) == 123) {
          final end = src.indexOf('}', k);
          if (end < 0) throw JsSyntaxError('转义写错了', line);
          return (hex(src.substring(k + 2, end)), end + 1);
        }
        if (k + 5 > src.length) throw JsSyntaxError('转义写错了', line);
        return (hex(src.substring(k + 1, k + 5)), k + 5);
      default:
        return (src[k], k + 1);
    }
  }

  while (i < src.length) {
    final c = src.codeUnitAt(i);
    if (c == 10) {
      line++;
      newline = true;
      i++;
      continue;
    }
    if (_isSpace(c)) {
      i++;
      continue;
    }
    if (c == 47 && at(i + 1) == 47) {
      while (i < src.length && src.codeUnitAt(i) != 10) {
        i++;
      }
      continue;
    }
    if (c == 47 && at(i + 1) == 42) {
      final end = src.indexOf('*/', i + 2);
      if (end < 0) throw JsSyntaxError('注释没有结束', line);
      final breaks = '\n'.allMatches(src.substring(i, end)).length;
      line += breaks;
      if (breaks > 0) newline = true;
      i = end + 2;
      continue;
    }
    if (_isIdentStart(c)) {
      var k = i + 1;
      while (k < src.length && _isIdentPart(src.codeUnitAt(k))) {
        k++;
      }
      final word = src.substring(i, k);
      // `a.default` 这类属性名不是关键字。
      final property =
          out.isNotEmpty && out.last.type == T.punct && (out.last.text == '.' || out.last.text == '?.');
      add(_keywords.contains(word) && !property ? T.keyword : T.ident, word);
      i = k;
      continue;
    }
    if (_isDigit(c) || (c == 46 && _isDigit(at(i + 1)))) {
      final m = _numberRe.matchAsPrefix(src, i)!;
      final text = m.group(0)!.replaceAll('_', '').toLowerCase();
      final value = switch (text) {
        _ when text.startsWith('0x') => int.parse(text.substring(2), radix: 16).toDouble(),
        _ when text.startsWith('0b') => int.parse(text.substring(2), radix: 2).toDouble(),
        _ => double.tryParse(text) ?? double.tryParse('0${text}0'),
      };
      if (value == null || _isIdentStart(at(m.end))) throw JsSyntaxError('数字写错了', line);
      add(T.number, text, value);
      i = m.end;
      continue;
    }
    if (c == 34 || c == 39) {
      final b = StringBuffer();
      final startLine = line;
      var k = i + 1;
      while (true) {
        if (k >= src.length || src.codeUnitAt(k) == 10) {
          throw JsSyntaxError('字符串没有结束', startLine);
        }
        final d = src.codeUnitAt(k);
        if (d == c) break;
        if (d == 92) {
          final (text, next) = escape(k + 1);
          b.write(text);
          k = next;
        } else {
          b.writeCharCode(d);
          k++;
        }
      }
      add(T.string, '字符串', b.toString());
      i = k + 1;
      continue;
    }
    if (c == 96) {
      final parts = <Object>[];
      final b = StringBuffer();
      final startLine = line;
      var k = i + 1;
      while (true) {
        if (k >= src.length) throw JsSyntaxError('模板字符串没有结束', startLine);
        final d = src.codeUnitAt(k);
        if (d == 96) break;
        if (d == 92) {
          final (text, next) = escape(k + 1);
          b.write(text);
          k = next;
        } else if (d == 36 && at(k + 1) == 123) {
          final end = _templateExprEnd(src, k + 2, line);
          final inner = src.substring(k + 2, end);
          parts
            ..add(b.toString())
            ..add((inner, line));
          b.clear();
          line += '\n'.allMatches(inner).length;
          k = end + 1;
        } else {
          if (d == 10) line++;
          b.writeCharCode(d);
          k++;
        }
      }
      parts.add(b.toString());
      add(T.template, '模板字符串', parts);
      i = k + 1;
      continue;
    }
    if (c == 47 && !afterValue()) {
      var k = i + 1;
      var inClass = false;
      while (true) {
        final d = at(k);
        if (d == -1 || d == 10) throw JsSyntaxError('正则没有结束', line);
        if (d == 92) {
          k += 2;
          continue;
        }
        if (d == 91) inClass = true;
        if (d == 93) inClass = false;
        if (d == 47 && !inClass) break;
        k++;
      }
      var f = k + 1;
      while (f < src.length && _isIdentPart(src.codeUnitAt(f))) {
        f++;
      }
      add(T.regex, '正则', (src.substring(i + 1, k), src.substring(k + 1, f)));
      i = f;
      continue;
    }
    // `a?.5:b` 里的 ?. 其实是三元运算。
    if (src.startsWith('?.', i) && _isDigit(at(i + 2))) {
      add(T.punct, '?');
      i++;
      continue;
    }
    final p = _puncts.firstWhere(
      (p) => src.startsWith(p, i),
      orElse: () => throw JsSyntaxError('不认识的字符「${src[i]}」', line),
    );
    add(T.punct, p);
    i += p.length;
  }
  add(T.eof, '结尾');
  return out;
}

/// 找到 `${` 对应的 `}`，跳过里面的字符串和嵌套模板。
int _templateExprEnd(String src, int start, int line) {
  var k = start;
  var depth = 0;
  while (k < src.length) {
    final ch = src[k];
    if (ch == '"' || ch == "'") {
      k++;
      while (k < src.length && src[k] != ch) {
        k += src[k] == r'\' ? 2 : 1;
      }
    } else if (ch == '`') {
      k++;
      while (k < src.length && src[k] != '`') {
        if (src[k] == r'\') {
          k += 2;
        } else if (src.startsWith(r'${', k)) {
          k = _templateExprEnd(src, k + 2, line) + 1;
        } else {
          k++;
        }
      }
    } else if (ch == '{') {
      depth++;
    } else if (ch == '}') {
      if (depth == 0) return k;
      depth--;
    }
    k++;
  }
  throw JsSyntaxError('模板字符串没有结束', line);
}

/// 按 JavaScript 的习惯把数字写成文字：整数不带 .0。
String numberText(double n) {
  if (n.isNaN) return 'NaN';
  if (n.isInfinite) return n > 0 ? 'Infinity' : '-Infinity';
  if (n == n.truncateToDouble() && n.abs() < 1e21) return n == 0 ? '0' : n.toStringAsFixed(0);
  return n.toString().replaceFirst('.0e', 'e');
}

// ---------------------------------------------------------------------------
// 语法树
// ---------------------------------------------------------------------------

sealed class Node {
  Node(this.line);
  final int line;
}

class Lit extends Node {
  Lit(super.line, this.value);
  final Object? value;
}

class RegexLit extends Node {
  RegexLit(super.line, this.source, this.flags);
  final String source;
  final String flags;
}

class TemplateLit extends Node {
  TemplateLit(super.line, this.texts, this.exprs);
  final List<String> texts;
  final List<Node> exprs;
}

class Name extends Node {
  Name(super.line, this.name);
  final String name;
}

class This extends Node {
  This(super.line);
}

class Spread extends Node {
  Spread(super.line, this.value);
  final Node value;
}

/// 空位（`[a,,b]`）用 null。
class ArrayLit extends Node {
  ArrayLit(super.line, this.items);
  final List<Node?> items;
}

class Prop {
  Prop(this.key, this.computed, this.value);

  /// key 和 computed 都为 null 表示展开（`...x`）。
  final String? key;
  final Node? computed;
  final Node value;
}

class ObjectLit extends Node {
  ObjectLit(super.line, this.props);
  final List<Prop> props;
}

class Func extends Node {
  Func(super.line, this.name, this.params, this.body, {required this.arrow, this.expression});
  final String? name;
  final List<Node> params;
  final List<Node> body;
  final Node? expression;
  final bool arrow;
}

class Unary extends Node {
  Unary(super.line, this.op, this.value);
  final String op;
  final Node value;
}

class Update extends Node {
  Update(super.line, this.target, this.delta, {required this.prefix});
  final Node target;
  final int delta;
  final bool prefix;
}

class Binary extends Node {
  Binary(super.line, this.op, this.left, this.right);
  final String op;
  final Node left;
  final Node right;
}

/// && || ??
class Logical extends Node {
  Logical(super.line, this.op, this.left, this.right);
  final String op;
  final Node left;
  final Node right;
}

class Assign extends Node {
  Assign(super.line, this.op, this.target, this.value);
  final String op;
  final Node target;
  final Node value;
}

class Cond extends Node {
  Cond(super.line, this.test, this.yes, this.no);
  final Node test;
  final Node yes;
  final Node no;
}

class Member extends Node {
  Member(super.line, this.object, this.name, this.computed, {required this.optional});
  final Node object;
  final String? name;
  final Node? computed;
  final bool optional;
}

class Call extends Node {
  Call(super.line, this.callee, this.args, {required this.optional});
  final Node callee;
  final List<Node> args;
  final bool optional;
}

/// 可选链的边界：里面短路时整条链得 undefined。
class Chain extends Node {
  Chain(super.line, this.value);
  final Node value;
}

class New extends Node {
  New(super.line, this.callee, this.args);
  final Node callee;
  final List<Node> args;
}

class Sequence extends Node {
  Sequence(super.line, this.items);
  final List<Node> items;
}

/// 带默认值的参数 / 解构项。
class Default extends Node {
  Default(super.line, this.target, this.value);
  final Node target;
  final Node value;
}

class VarDecl extends Node {
  VarDecl(super.line, this.kind, this.targets, this.values);
  final String kind;
  final List<Node> targets;
  final List<Node?> values;
}

class FuncDecl extends Node {
  FuncDecl(super.line, this.func);
  final Func func;
}

class Return extends Node {
  Return(super.line, this.value);
  final Node? value;
}

class If extends Node {
  If(super.line, this.test, this.yes, this.no);
  final Node test;
  final Node yes;
  final Node? no;
}

class For extends Node {
  For(super.line, this.init, this.test, this.update, this.body);
  final Node? init;
  final Node? test;
  final Node? update;
  final Node body;
}

/// for…of / for…in
class ForEach extends Node {
  ForEach(super.line, this.kind, this.target, this.source, this.body, {required this.keys});

  /// null 表示赋值给已有变量。
  final String? kind;
  final Node target;
  final Node source;
  final Node body;
  final bool keys;
}

class While extends Node {
  While(super.line, this.test, this.body, {required this.bodyFirst});
  final Node test;
  final Node body;
  final bool bodyFirst;
}

class Jump extends Node {
  Jump(super.line, {required this.isBreak});
  final bool isBreak;
}

class Switch extends Node {
  Switch(super.line, this.value, this.cases);
  final Node value;

  /// test 为 null 是 default。
  final List<(Node?, List<Node>)> cases;
}

class Throw extends Node {
  Throw(super.line, this.value);
  final Node value;
}

class Try extends Node {
  Try(super.line, this.body, this.param, this.handler, this.finalizer);
  final Block body;
  final Node? param;
  final Block? handler;
  final Block? finalizer;
}

class Block extends Node {
  Block(super.line, this.body);
  final List<Node> body;
}

class ExprStmt extends Node {
  ExprStmt(super.line, this.value);
  final Node value;
}

// ---------------------------------------------------------------------------
// 解析
// ---------------------------------------------------------------------------

List<Node> parseJs(String src) => _Parser(tokenize(src)).program();

const _binaryPower = {
  '??': 1, '||': 2, '&&': 3, '|': 4, '^': 5, '&': 6,
  '==': 7, '!=': 7, '===': 7, '!==': 7,
  '<': 8, '>': 8, '<=': 8, '>=': 8, 'in': 8, 'instanceof': 8,
  '<<': 9, '>>': 9, '>>>': 9, '+': 10, '-': 10, '*': 11, '/': 11, '%': 11, '**': 12,
};
const _assignOps = {
  '=', '+=', '-=', '*=', '/=', '%=', '**=', '&&=', '||=', '??=', '&=', '|=', '^=', '<<=', '>>=', '>>>=',
};

class _Parser {
  _Parser(this.tokens);
  final List<Token> tokens;
  int pos = 0;
  int depth = 0;

  /// `for (x in …)` 的头部里 in 不是运算符。
  bool noIn = false;

  Token get cur => tokens[pos];
  Token peek([int n = 1]) => tokens[pos + n < tokens.length ? pos + n : tokens.length - 1];
  bool isP(String p) => cur.type == T.punct && cur.text == p;
  bool isK(String k) => cur.type == T.keyword && cur.text == k;

  Never fail(String message, [Token? at]) => throw JsSyntaxError(message, (at ?? cur).line);

  bool eat(String p) {
    if (!isP(p)) return false;
    pos++;
    return true;
  }

  bool eatK(String k) {
    if (!isK(k)) return false;
    pos++;
    return true;
  }

  void expect(String p) {
    if (!eat(p)) fail('这里应该是「$p」，却是「${cur.text}」');
  }

  void endStatement() {
    if (eat(';') || isP('}') || cur.type == T.eof || cur.newlineBefore) return;
    fail('这里应该换行或写分号，却是「${cur.text}」');
  }

  R nested<R>(R Function() f) {
    if (++depth > 300) fail('嵌套太深了');
    try {
      return f();
    } finally {
      depth--;
    }
  }

  /// 括号里面 in 又是普通运算符了。
  R fresh<R>(R Function() f) {
    final outer = noIn;
    noIn = false;
    try {
      return f();
    } finally {
      noIn = outer;
    }
  }

  List<Node> program() {
    final out = <Node>[];
    while (cur.type != T.eof) {
      out.add(statement());
    }
    return out;
  }

  Block block() {
    final line = cur.line;
    expect('{');
    final out = <Node>[];
    while (!isP('}')) {
      if (cur.type == T.eof) fail('少了「}」');
      out.add(statement());
    }
    pos++;
    return Block(line, out);
  }

  Node statement() => nested(_statement);

  Node _statement() {
    final t = cur;
    final line = t.line;
    if (isP('{')) return block();
    if (eat(';')) return Block(line, const []);
    if (t.type == T.keyword) {
      switch (t.text) {
        case 'var' || 'let' || 'const':
          final d = declaration();
          endStatement();
          return d;
        case 'function':
          return FuncDecl(line, function());
        case 'return':
          pos++;
          final bare = isP(';') || isP('}') || cur.type == T.eof || cur.newlineBefore;
          final value = bare ? null : expression();
          endStatement();
          return Return(line, value);
        case 'if':
          pos++;
          final test = parens();
          final yes = statement();
          return If(line, test, yes, eatK('else') ? statement() : null);
        case 'for':
          return forStatement();
        case 'while':
          pos++;
          final test = parens();
          return While(line, test, statement(), bodyFirst: false);
        case 'do':
          pos++;
          final body = statement();
          if (!eatK('while')) fail('do 后面少了 while');
          final test = parens();
          eat(';');
          return While(line, test, body, bodyFirst: true);
        case 'break' || 'continue':
          pos++;
          if (cur.type == T.ident && !cur.newlineBefore) fail('不支持带标签的跳转');
          endStatement();
          return Jump(line, isBreak: t.text == 'break');
        case 'switch':
          return switchStatement();
        case 'throw':
          pos++;
          final value = expression();
          endStatement();
          return Throw(line, value);
        case 'try':
          return tryStatement();
        case 'class' || 'import' || 'export' || 'async' || 'with':
          fail('不支持 ${t.text}');
      }
    }
    if (t.type == T.ident && peek().type == T.punct && peek().text == ':') fail('不支持标签');
    final value = expression();
    endStatement();
    return ExprStmt(line, value);
  }

  Node tryStatement() {
    final line = cur.line;
    pos++;
    final body = block();
    Node? param;
    Block? handler;
    if (eatK('catch')) {
      if (eat('(')) {
        param = pattern();
        expect(')');
      }
      handler = block();
    }
    final finalizer = eatK('finally') ? block() : null;
    if (handler == null && finalizer == null) fail('try 后面少了 catch');
    return Try(line, body, param, handler, finalizer);
  }

  Node parens() {
    expect('(');
    final e = fresh(expression);
    expect(')');
    return e;
  }

  VarDecl declaration() {
    final t = cur;
    pos++;
    final targets = <Node>[];
    final values = <Node?>[];
    do {
      targets.add(pattern());
      values.add(eat('=') ? assignment() : null);
    } while (eat(','));
    return VarDecl(t.line, t.text, targets, values);
  }

  /// 变量名或解构。
  Node pattern() {
    final line = cur.line;
    if (eat('[')) {
      final items = <Node?>[];
      while (!eat(']')) {
        if (eat(',')) {
          items.add(null);
          continue;
        }
        items.add(eat('...') ? Spread(line, pattern()) : withDefault(pattern()));
        if (!isP(']')) expect(',');
      }
      return ArrayLit(line, items);
    }
    if (eat('{')) {
      final props = <Prop>[];
      while (!eat('}')) {
        if (eat('...')) {
          props.add(Prop(null, null, pattern()));
        } else {
          final (key, computed) = propertyKey();
          final target = eat(':') ? pattern() : Name(line, key ?? fail('解构写错了'));
          props.add(Prop(key, computed, withDefault(target)));
        }
        if (!isP('}')) expect(',');
      }
      return ObjectLit(line, props);
    }
    if (cur.type != T.ident) fail('这里应该是变量名，却是「${cur.text}」');
    return Name(line, tokens[pos++].text);
  }

  Node withDefault(Node target) =>
      eat('=') ? Default(target.line, target, fresh(assignment)) : target;

  (String?, Node?) propertyKey() {
    final t = cur;
    pos++;
    if (t.type == T.punct && t.text == '[') {
      final e = fresh(assignment);
      expect(']');
      return (null, e);
    }
    return switch (t.type) {
      T.ident || T.keyword => (t.text, null),
      T.string => (t.value! as String, null),
      T.number => (numberText(t.value! as double), null),
      _ => fail('属性名写错了：「${t.text}」', t),
    };
  }

  bool eatOf() {
    if (cur.type != T.ident || cur.text != 'of') return false;
    pos++;
    return true;
  }

  Node forStatement() {
    final line = cur.line;
    pos++;
    if (isK('await')) fail('不支持 await');
    expect('(');
    Node? init;
    if (isK('var') || isK('let') || isK('const')) {
      final kind = cur.text;
      final start = pos++;
      final target = pattern();
      if (eatOf()) return forEach(line, kind, target, keys: false);
      if (eatK('in')) return forEach(line, kind, target, keys: true);
      pos = start;
      noIn = true;
      init = declaration();
      noIn = false;
    } else if (!isP(';')) {
      noIn = true;
      init = expression();
      noIn = false;
      if (eatOf()) return forEach(line, null, toTarget(init), keys: false);
      if (eatK('in')) return forEach(line, null, toTarget(init), keys: true);
    }
    expect(';');
    final test = isP(';') ? null : expression();
    expect(';');
    final update = isP(')') ? null : expression();
    expect(')');
    return For(line, init, test, update, statement());
  }

  Node forEach(int line, String? kind, Node target, {required bool keys}) {
    final source = expression();
    expect(')');
    return ForEach(line, kind, target, source, statement(), keys: keys);
  }

  Node switchStatement() {
    final line = cur.line;
    pos++;
    final value = parens();
    expect('{');
    final cases = <(Node?, List<Node>)>[];
    while (!eat('}')) {
      Node? test;
      if (eatK('case')) {
        test = expression();
      } else if (!eatK('default')) {
        fail('switch 里应该是 case 或 default');
      }
      expect(':');
      final body = <Node>[];
      while (!isK('case') && !isK('default') && !isP('}')) {
        if (cur.type == T.eof) fail('少了「}」');
        body.add(statement());
      }
      cases.add((test, body));
    }
    return Switch(line, value, cases);
  }

  Func function() {
    final line = cur.line;
    pos++;
    if (isP('*')) fail('不支持生成器');
    final name = cur.type == T.ident ? tokens[pos++].text : null;
    return Func(line, name, parameters(), fresh(block).body, arrow: false);
  }

  List<Node> parameters() {
    expect('(');
    final out = <Node>[];
    while (!eat(')')) {
      final line = cur.line;
      out.add(eat('...') ? Spread(line, pattern()) : withDefault(pattern()));
      if (!isP(')')) expect(',');
    }
    return out;
  }

  Node expression() {
    final first = assignment();
    if (!isP(',')) return first;
    final items = [first];
    while (eat(',')) {
      items.add(assignment());
    }
    return Sequence(first.line, items);
  }

  bool get atArrow {
    if (cur.type == T.ident) return peek().type == T.punct && peek().text == '=>';
    if (!isP('(')) return false;
    var level = 0;
    for (var k = pos; k < tokens.length; k++) {
      final t = tokens[k];
      if (t.type != T.punct) continue;
      if (const {'(', '[', '{'}.contains(t.text)) level++;
      if (const {')', ']', '}'}.contains(t.text) && --level == 0) {
        return tokens[k + 1].type == T.punct && tokens[k + 1].text == '=>';
      }
    }
    return false;
  }

  Node assignment() => nested(_assignment);

  Node _assignment() {
    final line = cur.line;
    if (isK('async') || isK('await') || isK('yield')) fail('不支持 ${cur.text}，直接写同步的就行');
    if (atArrow) {
      final params = isP('(') ? parameters() : [Name(line, tokens[pos++].text)];
      expect('=>');
      if (isP('{')) return Func(line, null, params, fresh(block).body, arrow: true);
      return Func(line, null, params, const [], arrow: true, expression: assignment());
    }
    final left = conditional();
    if (cur.type == T.punct && _assignOps.contains(cur.text)) {
      final op = tokens[pos++].text;
      final target = op == '=' ? toTarget(left) : left;
      if (op != '=' && target is! Name && target is! Member) fail('不能给这个赋值');
      return Assign(line, op, target, assignment());
    }
    return left;
  }

  /// 把已经读成表达式的 `[a, b]` / `{a}` 当成解构目标检查一遍。
  Node toTarget(Node n) => switch (n) {
    Name() || Member() || Default() => n,
    ArrayLit(:final items, :final line) => ArrayLit(line, [
      for (final i in items) i == null ? null : toTarget(i),
    ]),
    ObjectLit(:final props, :final line) => ObjectLit(line, [
      for (final p in props) Prop(p.key, p.computed, toTarget(p.value)),
    ]),
    Spread(:final value, :final line) => Spread(line, toTarget(value)),
    Assign(op: '=', :final target, :final value, :final line) => Default(line, target, value),
    _ => fail('不能给这个赋值'),
  };

  Node conditional() {
    final test = binary(0);
    if (!eat('?')) return test;
    final yes = fresh(assignment);
    expect(':');
    return Cond(test.line, test, yes, assignment());
  }

  Node binary(int min) {
    var left = unary();
    while (true) {
      final t = cur;
      if (t.type != T.punct && t.type != T.keyword) return left;
      if (t.text == 'in' && noIn) return left;
      final power = _binaryPower[t.text];
      if (power == null || power <= min) return left;
      pos++;
      // ** 从右往左结合。
      final right = binary(t.text == '**' ? power - 1 : power);
      left = const {'&&', '||', '??'}.contains(t.text)
          ? Logical(t.line, t.text, left, right)
          : Binary(t.line, t.text, left, right);
    }
  }

  Node unary() => nested(() {
    final t = cur;
    if (t.type == T.punct && const {'!', '-', '+', '~'}.contains(t.text) ||
        t.type == T.keyword && const {'typeof', 'delete', 'void'}.contains(t.text)) {
      pos++;
      return Unary(t.line, t.text, unary());
    }
    if (isP('++') || isP('--')) {
      pos++;
      return Update(t.line, target(unary()), t.text == '++' ? 1 : -1, prefix: true);
    }
    final value = postfix();
    if ((isP('++') || isP('--')) && !cur.newlineBefore) {
      return Update(t.line, target(value), tokens[pos++].text == '++' ? 1 : -1, prefix: false);
    }
    return value;
  });

  Node target(Node n) => n is Name || n is Member ? n : fail('不能给这个赋值');

  Node postfix() {
    var e = primary();
    var chained = false;
    while (true) {
      final line = cur.line;
      if (eat('.')) {
        e = Member(line, e, propertyName(), null, optional: false);
      } else if (eat('?.')) {
        chained = true;
        if (isP('(')) {
          e = Call(line, e, arguments(), optional: true);
        } else if (eat('[')) {
          e = Member(line, e, null, inBrackets(), optional: true);
        } else {
          e = Member(line, e, propertyName(), null, optional: true);
        }
      } else if (eat('[')) {
        e = Member(line, e, null, inBrackets(), optional: false);
      } else if (isP('(')) {
        e = Call(line, e, arguments(), optional: false);
      } else if (cur.type == T.template) {
        fail('不支持带标签的模板字符串');
      } else {
        return chained ? Chain(e.line, e) : e;
      }
    }
  }

  Node inBrackets() {
    final e = fresh(expression);
    expect(']');
    return e;
  }

  String propertyName() {
    if (cur.type != T.ident && cur.type != T.keyword) fail('「.」后面应该是属性名');
    return tokens[pos++].text;
  }

  List<Node> arguments() => fresh(() {
    expect('(');
    final out = <Node>[];
    while (!eat(')')) {
      final line = cur.line;
      out.add(eat('...') ? Spread(line, assignment()) : assignment());
      if (!isP(')')) expect(',');
    }
    return out;
  });

  Node primary() {
    final t = cur;
    final line = t.line;
    switch (t.type) {
      case T.number || T.string:
        pos++;
        return Lit(line, t.value);
      case T.ident:
        pos++;
        return Name(line, t.text);
      case T.regex:
        pos++;
        final (source, flags) = t.value! as (String, String);
        return RegexLit(line, source, flags);
      case T.template:
        pos++;
        final parts = t.value! as List<Object>;
        return TemplateLit(
          line,
          [for (var i = 0; i < parts.length; i += 2) parts[i] as String],
          [for (var i = 1; i < parts.length; i += 2) templateExpr(parts[i] as (String, int))],
        );
      case T.keyword:
        switch (t.text) {
          case 'true' || 'false':
            pos++;
            return Lit(line, t.text == 'true');
          case 'null':
            pos++;
            return Lit(line, null);
          case 'this':
            pos++;
            return This(line);
          case 'function':
            return function();
          case 'new':
            pos++;
            var callee = primary();
            while (eat('.')) {
              callee = Member(line, callee, propertyName(), null, optional: false);
            }
            return New(line, callee, isP('(') ? arguments() : const []);
        }
      case T.punct:
        if (t.text == '(') return parens();
        if (t.text == '[') return fresh(arrayLiteral);
        if (t.text == '{') return fresh(objectLiteral);
      case T.eof:
        fail('代码不完整');
    }
    fail('这里不该出现「${t.text}」');
  }

  Node templateExpr((String, int) part) {
    final p = _Parser(tokenize(part.$1, part.$2));
    final e = p.expression();
    if (p.cur.type != T.eof) p.fail('这里不该出现「${p.cur.text}」');
    return e;
  }

  Node arrayLiteral() {
    final line = cur.line;
    pos++;
    final items = <Node?>[];
    while (!eat(']')) {
      final l = cur.line;
      if (eat(',')) {
        items.add(null);
        continue;
      }
      items.add(eat('...') ? Spread(l, assignment()) : assignment());
      if (!isP(']')) expect(',');
    }
    return ArrayLit(line, items);
  }

  Node objectLiteral() {
    final line = cur.line;
    pos++;
    final props = <Prop>[];
    while (!eat('}')) {
      if (eat('...')) {
        props.add(Prop(null, null, assignment()));
      } else {
        final at = cur;
        final (key, computed) = propertyKey();
        if (isP('(')) {
          props.add(
            Prop(key, computed, Func(at.line, key, parameters(), block().body, arrow: false)),
          );
        } else if (eat(':')) {
          props.add(Prop(key, computed, assignment()));
        } else {
          if (at.type != T.ident) fail('少了「:」');
          final name = Name(at.line, at.text);
          // `{a = 1} = x` 的默认值只在解构时有意义。
          props.add(Prop(key, null, eat('=') ? Default(at.line, name, assignment()) : name));
        }
      }
      if (!isP('}')) expect(',');
    }
    return ObjectLit(line, props);
  }
}
