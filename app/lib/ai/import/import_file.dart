import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import 'xls_reader.dart';

/// 读不了的原因，直接给用户看。
class ImportFileException implements Exception {
  const ImportFileException(this.message, {this.needPassword = false});
  final String message;

  /// 压缩包加了密：没给密码或密码不对。
  final bool needPassword;
  @override
  String toString() => message;
}

/// 文件里的一张表：全是文字，原样保留，怎么理解由 AI 写的程序决定。
class ImportTable {
  const ImportTable(this.name, this.rows);
  final String name;
  final List<List<String>> rows;
}

/// 用户发来的一份账单文件。
class ImportFile {
  ImportFile({required this.name, required this.tables, this.images = const {}, this.close = _nothing});

  final String name;
  final List<ImportTable> tables;

  /// 压缩包里的图片：文件名 → 读取内容。用到时才解压，几百兆的包也不占内存。
  final Map<String, Uint8List Function()> images;
  final void Function() close;

  static void _nothing() {}
}

/// 把 GBK 之类的旧编码转成文字（手机系统自带）；返回 null 表示转不了。
typedef LegacyTextDecoder = Future<String?> Function(Uint8List bytes);

const _tableTypes = {'.csv', '.txt', '.tsv', '.xls', '.xlsx', '.json', '.html', '.htm'};
const _imageTypes = {'.jpg', '.jpeg', '.png', '.webp', '.heic', '.gif'};

/// 单个表格最大 60MB；压缩包本身不限，图片按需读取。
const _maxTableBytes = 60 * 1024 * 1024;

/// 打开账单文件：CSV、Excel（新旧两种）、JSON、网页表格，或装着它们的压缩包（可带密码）。
Future<ImportFile> openImportFile(
  String path, {
  required String name,
  String? password,
  LegacyTextDecoder? decodeLegacy,
}) async {
  final input = InputFileStream(path);
  try {
    if (input.length == 0) throw const ImportFileException('这个文件是空的');
    final magic = input.peekBytes(8).toUint8List();
    if (magic.length > 3 && magic[0] == 0x50 && magic[1] == 0x4b) {
      final file = await _openZip(input, name, password, decodeLegacy);
      if (file.images.isEmpty) await input.close();
      return file;
    }
    if (input.length > _maxTableBytes) throw const ImportFileException('这个文件太大了，读不了');
    final tables = await _readTables(name, input.toUint8List(), decodeLegacy);
    await input.close();
    return ImportFile(name: name, tables: _nonEmpty(tables));
  } catch (_) {
    await input.close();
    rethrow;
  }
}

List<ImportTable> _nonEmpty(List<ImportTable> tables) {
  final out = [for (final t in tables) if (t.rows.isNotEmpty) t];
  if (out.isEmpty) throw const ImportFileException('文件里没有找到表格内容');
  return out;
}

Future<ImportFile> _openZip(
  InputFileStream input,
  String name,
  String? password,
  LegacyTextDecoder? decodeLegacy,
) async {
  final Archive archive;
  try {
    archive = ZipDecoder().decodeStream(input, password: password);
  } catch (_) {
    throw const ImportFileException('压缩包打不开，可能没有下载完整');
  }
  Uint8List read(ArchiveFile f) {
    try {
      final bytes = f.readBytes();
      if (bytes != null) return bytes;
    } on ArchivePasswordException {
      // 落到下面统一处理。
    } on ArchiveException {
      if (password == null) rethrow;
    }
    throw ImportFileException(
      password == null ? '这个压缩包有密码' : '密码不对',
      needPassword: true,
    );
  }

  final files = [for (final f in archive.files) if (f.isFile && !p.basename(f.name).startsWith('.')) f];
  if (files.any((f) => f.name == 'xl/workbook.xml')) {
    final byName = {for (final f in files) f.name: f};
    return ImportFile(
      name: name,
      tables: _nonEmpty(
        _readXlsx((path) => byName[path] == null ? null : utf8.decode(read(byName[path]!), allowMalformed: true)),
      ),
    );
  }
  final tables = <ImportTable>[];
  final images = <String, Uint8List Function()>{};
  Object? failure;
  for (final f in files) {
    final ext = p.extension(f.name).toLowerCase();
    if (_imageTypes.contains(ext)) {
      images.putIfAbsent(p.basename(f.name), () => () => read(f));
    } else if (_tableTypes.contains(ext) && !f.name.startsWith('__MACOSX')) {
      if (f.size > _maxTableBytes) continue;
      try {
        final inner = await _readTables(p.basename(f.name), read(f), decodeLegacy);
        final many = files.where((o) => _tableTypes.contains(p.extension(o.name).toLowerCase())).length > 1;
        tables.addAll([
          for (final t in inner)
            ImportTable(many ? '${p.basename(f.name)}${t.name.isEmpty ? '' : ' / ${t.name}'}' : t.name, t.rows),
        ]);
      } on ImportFileException catch (e) {
        if (e.needPassword) rethrow;
        failure ??= e;
      }
    }
  }
  if (tables.isEmpty) {
    if (failure != null) throw failure;
    throw ImportFileException(
      files.any((f) => p.extension(f.name).toLowerCase() == '.pdf')
          ? '压缩包里是 PDF，暂时读不了；导出时请选表格（Excel 或 CSV）'
          : images.isNotEmpty
          ? '压缩包里只有图片。想换分类图标，到「分类与图标」最下面点「导入图标包」'
          : '压缩包里没有找到表格文件',
    );
  }
  return ImportFile(
    name: name,
    tables: _nonEmpty(tables),
    images: images,
    close: () => input.closeSync(),
  );
}

Future<List<ImportTable>> _readTables(
  String name,
  Uint8List bytes,
  LegacyTextDecoder? decodeLegacy,
) async {
  bool startsWith(List<int> magic) =>
      bytes.length >= magic.length && [for (var i = 0; i < magic.length; i++) bytes[i] == magic[i]].every((v) => v);
  if (startsWith([0xd0, 0xcf, 0x11, 0xe0])) {
    try {
      return readXls(bytes);
    } on XlsException catch (e) {
      throw ImportFileException(e.message);
    } on RangeError {
      throw const ImportFileException('这个 Excel 文件不完整，读不了');
    }
  }
  if (startsWith([0x50, 0x4b])) {
    final archive = ZipDecoder().decodeBytes(bytes);
    final byName = {for (final f in archive.files) f.name: f};
    return _readXlsx((path) {
      final content = byName[path]?.readBytes();
      return content == null ? null : utf8.decode(content, allowMalformed: true);
    });
  }
  if (startsWith([0x25, 0x50, 0x44, 0x46])) {
    throw const ImportFileException('暂时读不了 PDF；导出时请选表格（Excel 或 CSV）');
  }
  if (_isImage(bytes)) {
    // 不拦下来会被当成 GBK 文字读，整篇乱码发给 AI。
    throw const ImportFileException('助手还看不了图片。认账单请用「图记」；想拿它当分类图标，到「分类与图标」里点分类的图标上传');
  }
  final text = await _decodeText(bytes, decodeLegacy);
  final head = text.trimLeft();
  if (head.startsWith('{') || head.startsWith('[')) {
    try {
      return _readJson(jsonDecode(text));
    } on FormatException {
      // 不是真的 JSON，当普通文字读。
    }
  }
  if (RegExp('<table', caseSensitive: false).hasMatch(head.substring(0, head.length.clamp(0, 5000)))) {
    return _readHtml(text);
  }
  return [ImportTable('', parseDelimited(text))];
}

bool _isImage(Uint8List b) {
  bool at(int offset, List<int> magic) =>
      b.length >= offset + magic.length && [for (var i = 0; i < magic.length; i++) b[offset + i] == magic[i]].every((v) => v);
  return at(0, [0xff, 0xd8, 0xff]) || // JPG
      at(0, [0x89, 0x50, 0x4e, 0x47]) || // PNG
      at(0, ascii.encode('GIF8')) ||
      at(0, ascii.encode('RIFF')) && at(8, ascii.encode('WEBP')) ||
      at(4, ascii.encode('ftyp')); // HEIC、AVIF
}

Future<String> _decodeText(Uint8List bytes, LegacyTextDecoder? decodeLegacy) async {
  if (bytes.length > 1 && (bytes[0] == 0xff && bytes[1] == 0xfe || bytes[0] == 0xfe && bytes[1] == 0xff)) {
    final little = bytes[0] == 0xff;
    final data = ByteData.sublistView(bytes);
    return String.fromCharCodes([
      for (var i = 2; i + 1 < bytes.length; i += 2) data.getUint16(i, little ? Endian.little : Endian.big),
    ]);
  }
  try {
    final s = utf8.decode(bytes);
    return s.startsWith('﻿') ? s.substring(1) : s;
  } on FormatException {
    final s = await decodeLegacy?.call(bytes);
    if (s != null) return s;
    throw const ImportFileException('认不出这个文件的文字编码；可以用表格软件另存为 xlsx 再试');
  }
}

/// CSV / TSV：自动判断分隔符，引号里可以有换行。
List<List<String>> parseDelimited(String text) {
  // 出现在最多行里的那个就是分隔符；一样多时看总次数。
  final sample = text.split('\n').take(60).where((l) => l.trim().isNotEmpty).toList();
  int score(String c) => sample.fold(0, (n, l) => n + (l.contains(c) ? 10000 : 0) + c.allMatches(l).length);
  final by = ['\t', ';', '|'].fold(',', (best, c) => score(c) > score(best) ? c : best);
  final rows = <List<String>>[];
  var row = <String>[];
  final cell = StringBuffer();
  var quoted = false;
  void endCell() {
    row.add(cell.toString().trim());
    cell.clear();
  }

  void endRow() {
    endCell();
    if (row.any((c) => c.isNotEmpty)) rows.add(row);
    row = <String>[];
  }

  for (var i = 0; i < text.length; i++) {
    final c = text[i];
    if (quoted) {
      if (c != '"') {
        cell.write(c);
      } else if (i + 1 < text.length && text[i + 1] == '"') {
        cell.write('"');
        i++;
      } else {
        quoted = false;
      }
    } else if (c == '"' && cell.toString().trim().isEmpty) {
      cell.clear();
      quoted = true;
    } else if (c == by) {
      endCell();
    } else if (c == '\n') {
      endRow();
    } else if (c != '\r') {
      cell.write(c);
    }
  }
  if (cell.isNotEmpty || row.isNotEmpty) endRow();
  return rows;
}

String _plain(Object? v) => v == null ? '' : (v is Map || v is List ? jsonEncode(v) : '$v');

/// JSON 里每个「对象的数组」当成一张表，第一行是属性名。
List<ImportTable> _readJson(Object? root) {
  final out = <ImportTable>[];
  void walk(String name, Object? v, int depth) {
    if (depth > 4) return;
    if (v is List && v.isNotEmpty) {
      final maps = v.whereType<Map>().toList();
      if (maps.isNotEmpty) {
        final keys = {for (final m in maps) ...m.keys.map((k) => '$k')}.toList();
        out.add(ImportTable(name, [keys, for (final m in maps) [for (final k in keys) _plain(m[k])]]));
      } else if (v.first is List) {
        out.add(ImportTable(name, [for (final r in v.whereType<List>()) r.map(_plain).toList()]));
      }
    } else if (v is Map) {
      v.forEach((k, e) => walk('$k', e, depth + 1));
    }
  }

  walk('', root, 0);
  return out;
}

/// 有些软件导出的「.xls」其实是网页表格。
List<ImportTable> _readHtml(String text) {
  String clean(String s) => s
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
      .replaceAll(RegExp('<[^>]*>'), '')
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&amp;', '&')
      .trim();
  Iterable<String> inner(String tag, String s) => RegExp(
    '<(?:$tag)\\b[^>]*>(.*?)(?=<(?:$tag)\\b|</(?:$tag)>)',
    caseSensitive: false,
    dotAll: true,
  ).allMatches(s).map((m) => m.group(1)!);
  return [
    for (final table in inner('table', text))
      ImportTable('', [
        for (final tr in inner('tr', table)) [for (final cell in inner('td|th', tr)) clean(cell)],
      ]),
  ];
}

/// xlsx：[read] 按路径取包里的 XML。
List<ImportTable> _readXlsx(String? Function(String path) read) {
  XmlDocument? xml(String path) {
    final s = read(path);
    return s == null ? null : XmlDocument.parse(s);
  }

  Iterable<XmlElement> all(XmlNode? n, String name) =>
      n?.descendantElements.where((e) => e.name.local == name) ?? const [];
  String? attr(XmlElement e, String name) =>
      e.attributes.where((a) => a.name.local == name).firstOrNull?.value;
  // 注音（rPh）不是内容。
  String textOf(XmlElement e) => all(e, 't')
      .where((t) => !t.ancestorElements.any((a) => a.name.local == 'rPh'))
      .map((t) => t.innerText)
      .join();

  final workbook = xml('xl/workbook.xml');
  final targets = {
    for (final r in all(xml('xl/_rels/workbook.xml.rels'), 'Relationship')) attr(r, 'Id'): attr(r, 'Target') ?? '',
  };
  final strings = [for (final si in all(xml('xl/sharedStrings.xml'), 'si')) textOf(si)];
  final styles = xml('xl/styles.xml');
  final formats = {
    for (final f in all(styles, 'numFmt')) int.tryParse(attr(f, 'numFmtId') ?? ''): attr(f, 'formatCode') ?? '',
  };
  final xfs = all(styles, 'cellXfs').firstOrNull;
  final dateStyles = [
    for (final xf in all(xfs, 'xf'))
      () {
        final id = int.tryParse(attr(xf, 'numFmtId') ?? '') ?? 0;
        return isExcelDateFormat(id, formats[id]);
      }(),
  ];
  final from1904 = all(workbook, 'workbookPr').any((e) => const {'1', 'true'}.contains(attr(e, 'date1904')));

  final out = <ImportTable>[];
  for (final sheet in all(workbook, 'sheet')) {
    final target = targets[attr(sheet, 'id')] ?? '';
    final doc = xml(target.startsWith('/') ? target.substring(1) : 'xl/$target');
    final rows = <List<String>>[];
    for (final row in all(doc, 'row')) {
      final cells = <String>[];
      for (final c in all(row, 'c')) {
        final ref = attr(c, 'r');
        var col = cells.length;
        if (ref != null) {
          col = 0;
          for (final u in ref.codeUnits) {
            if (u < 65 || u > 90) break;
            col = col * 26 + u - 64;
          }
          col--;
        }
        if (col > 500) continue;
        while (cells.length <= col) {
          cells.add('');
        }
        final v = all(c, 'v').firstOrNull?.innerText ?? '';
        final style = int.tryParse(attr(c, 's') ?? '') ?? -1;
        cells[col] = switch (attr(c, 't')) {
          's' => strings.elementAtOrNull(int.tryParse(v) ?? -1) ?? '',
          'inlineStr' => textOf(c),
          'str' || 'e' => v,
          'b' => v == '1' ? 'TRUE' : 'FALSE',
          'd' => v.replaceFirst('T', ' '),
          _ => excelNumberText(
            double.tryParse(v),
            isDate: style >= 0 && style < dateStyles.length && dateStyles[style],
            from1904: from1904,
          ),
        }.trim();
      }
      if (cells.any((c) => c.isNotEmpty)) rows.add(cells);
    }
    out.add(ImportTable(attr(sheet, 'name') ?? '', rows));
  }
  return out;
}
