import 'dart:typed_data';

import 'import_file.dart' show ImportTable;

/// 旧版 Excel（.xls，Excel 97–2003 的 BIFF8 格式）。只取单元格的值。

class XlsException implements Exception {
  const XlsException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 数字格式是不是日期 / 时间。
bool isExcelDateFormat(int id, String? code) {
  if (code != null && code.isNotEmpty) {
    final bare = code
        .replaceAll(RegExp(r'"[^"]*"|\\.|_.|\*.'), '')
        .replaceAll(RegExp(r'\[(?!h+\]|m+\]|s+\])[^\]]*\]', caseSensitive: false), '');
    return !bare.toLowerCase().contains('general') && RegExp('[ymdhs]', caseSensitive: false).hasMatch(bare);
  }
  return id >= 14 && id <= 22 || id >= 27 && id <= 36 || id >= 45 && id <= 47 || id >= 50 && id <= 58;
}

/// 单元格里的数字写成文字：日期写成 `2026-12-03 12:30:00`，整数不带小数点。
String excelNumberText(double? n, {bool isDate = false, bool from1904 = false}) {
  if (n == null || !n.isFinite) return '';
  if (!isDate || n < 0 || n > 2958466) {
    return n == n.truncateToDouble() && n.abs() < 1e15 ? n.toStringAsFixed(0) : '$n';
  }
  String two(int v) => v.toString().padLeft(2, '0');
  final seconds = (n * 86400).round();
  final base = from1904 ? DateTime.utc(1904) : DateTime.utc(1899, 12, 30);
  final d = base.add(Duration(seconds: seconds));
  final time = '${two(d.hour)}:${two(d.minute)}:${two(d.second)}';
  if (n < 1) return time;
  final date = '${d.year}-${two(d.month)}-${two(d.day)}';
  return seconds % 86400 == 0 ? date : '$date $time';
}

List<ImportTable> readXls(Uint8List file) => _Biff(_workbookStream(file)).read();

/// OLE 复合文档里名叫 Workbook 的流。
Uint8List _workbookStream(Uint8List file) {
  final d = ByteData.sublistView(file);
  int u16(int at) => d.getUint16(at, Endian.little);
  int u32(int at) => d.getUint32(at, Endian.little);
  final size = 1 << u16(30);
  final miniSize = 1 << u16(32);
  const end = 0xfffffffa; // 及以上都不是普通扇区
  int offset(int sector) => (sector + 1) * size;

  // 扇区分配表的位置：文件头里有 109 个，多的在 DIFAT 链上。
  final fatSectors = [for (var i = 0; i < 109; i++) u32(76 + i * 4)];
  var difat = u32(68);
  for (var guard = 0; difat < end && guard < 10000; guard++) {
    for (var i = 0; i < size ~/ 4 - 1; i++) {
      fatSectors.add(u32(offset(difat) + i * 4));
    }
    difat = u32(offset(difat) + size - 4);
  }
  final fat = <int>[
    for (final s in fatSectors)
      if (s < end)
        for (var i = 0; i < size ~/ 4; i++) u32(offset(s) + i * 4),
  ];
  Uint8List chain(int start, Uint8List source, int unit, List<int> next, int Function(int) at) {
    final out = BytesBuilder(copy: false);
    var s = start;
    for (var guard = 0; s < end && guard <= next.length; guard++) {
      final from = at(s);
      if (from >= source.length) break;
      out.add(Uint8List.sublistView(source, from, (from + unit).clamp(0, source.length)));
      s = next[s];
    }
    return out.toBytes();
  }

  Uint8List sectors(int start) => chain(start, file, size, fat, offset);
  final dir = sectors(u32(48));
  final dd = ByteData.sublistView(dir);
  ({int start, int size})? entry(bool Function(String name, int type) test) {
    for (var at = 0; at + 128 <= dir.length; at += 128) {
      final n = dd.getUint16(at + 64, Endian.little);
      if (n < 2 || n > 64) continue;
      final name = String.fromCharCodes([
        for (var i = 0; i < n - 2; i += 2) dd.getUint16(at + i, Endian.little),
      ]);
      if (test(name, dir[at + 66])) {
        return (start: dd.getUint32(at + 116, Endian.little), size: dd.getUint32(at + 120, Endian.little));
      }
    }
    return null;
  }

  final book = entry((name, _) => name == 'Workbook');
  if (book == null) {
    throw XlsException(
      entry((name, _) => name == 'EncryptedPackage') != null
          ? '这个 Excel 文件有密码，请先去掉密码再试'
          : '这个 Excel 文件的版本太旧，请另存为 xlsx 再试',
    );
  }
  final Uint8List data;
  if (book.size >= u32(56)) {
    data = sectors(book.start);
  } else {
    final root = entry((_, type) => type == 5)!;
    final mini = sectors(root.start);
    final miniFatBytes = ByteData.sublistView(sectors(u32(60)));
    final miniFat = [
      for (var i = 0; i + 4 <= miniFatBytes.lengthInBytes; i += 4) miniFatBytes.getUint32(i, Endian.little),
    ];
    data = chain(book.start, mini, miniSize, miniFat, (s) => s * miniSize);
  }
  return Uint8List.sublistView(data, 0, book.size.clamp(0, data.length));
}

class _Biff {
  _Biff(this.bytes) : data = ByteData.sublistView(bytes);
  final Uint8List bytes;
  final ByteData data;
  final List<String> strings = [];
  final Map<int, String> formats = {};
  final List<int> styles = [];
  bool from1904 = false;

  int u16(int at) => data.getUint16(at, Endian.little);
  int u32(int at) => data.getUint32(at, Endian.little);

  /// 从 [at] 起逐条读记录 (类型, 内容位置, 长度)，到 EOF 为止。
  Iterable<(int, int, int)> records(int at) sync* {
    while (at + 4 <= bytes.length) {
      final id = u16(at);
      final n = u16(at + 2);
      if (at + 4 + n > bytes.length) return;
      yield (id, at + 4, n);
      if (id == 0x000a) return;
      at += 4 + n;
    }
  }

  List<ImportTable> read() {
    final sheets = <(String, int)>[];
    List<Uint8List>? sst;
    for (final (id, at, n) in records(0)) {
      if (id != 0x003c && sst != null) {
        _readStrings(sst);
        sst = null;
      }
      switch (id) {
        case 0x0809:
          if (u16(at) != 0x0600) throw const XlsException('这个 Excel 文件的版本太旧，请另存为 xlsx 再试');
        case 0x002f:
          throw const XlsException('这个 Excel 文件有密码，请先去掉密码再试');
        case 0x0022:
          from1904 = u16(at) == 1;
        case 0x0085:
          // 类型 0 是工作表，其余是图表、宏。
          if (bytes[at + 5] == 0) sheets.add((_string(bytes[at + 6], at + 7), u32(at)));
        case 0x041e:
          formats[u16(at)] = _string(u16(at + 2), at + 4);
        case 0x00e0:
          styles.add(u16(at + 2));
        case 0x00fc:
          sst = [Uint8List.sublistView(bytes, at, at + n)];
        case 0x003c:
          sst?.add(Uint8List.sublistView(bytes, at, at + n));
      }
    }
    if (sst != null) _readStrings(sst);
    return [for (final (name, at) in sheets) ImportTable(name, _sheet(at))];
  }

  /// 标志字节在 [flagsAt]，之后是 [count] 个字符。
  String _string(int count, int flagsAt) {
    final wide = bytes[flagsAt] & 1 == 1;
    final from = flagsAt + 1;
    return String.fromCharCodes([
      for (var i = 0; i < count; i++) wide ? u16(from + i * 2) : bytes[from + i],
    ]);
  }

  /// 共享字符串表：可能断在任意位置，接续的记录开头会重新给出标志字节。
  void _readStrings(List<Uint8List> parts) {
    var part = 0;
    var at = 8;
    int byte() {
      while (at >= parts[part].length) {
        part++;
        at = 0;
      }
      return parts[part][at++];
    }

    int word() => byte() | byte() << 8;
    void skip(int n) {
      for (var i = 0; i < n; i++) {
        byte();
      }
    }

    final unique = ByteData.sublistView(parts.first).getUint32(4, Endian.little);
    for (var s = 0; s < unique; s++) {
      if (part == parts.length - 1 && at >= parts[part].length) return;
      final count = word();
      final flags = byte();
      var wide = flags & 1 == 1;
      final runs = flags & 8 != 0 ? word() : 0;
      final extra = flags & 4 != 0 ? word() | word() << 16 : 0;
      final units = <int>[];
      while (units.length < count) {
        if (at >= parts[part].length) {
          part++;
          wide = parts[part][0] & 1 == 1;
          at = 1;
        }
        units.add(wide ? word() : byte());
      }
      skip(runs * 4 + extra);
      strings.add(String.fromCharCodes(units));
    }
  }

  List<List<String>> _sheet(int start) {
    final cells = <int, Map<int, String>>{};
    void put(int row, int col, String v) {
      if (v.trim().isNotEmpty && col <= 500) (cells[row] ??= {})[col] = v.trim();
    }

    String number(double n, int xf) {
      final format = xf < styles.length ? styles[xf] : 0;
      return excelNumberText(n, isDate: isExcelDateFormat(format, formats[format]), from1904: from1904);
    }

    double rk(int v) {
      final double n;
      if (v & 2 != 0) {
        n = (v.toSigned(32) >> 2).toDouble();
      } else {
        n = (ByteData(8)..setUint32(4, v & 0xfffffffc, Endian.little)).getFloat64(0, Endian.little);
      }
      return v & 1 != 0 ? n / 100 : n;
    }

    (int, int)? pendingText;
    for (final (id, at, n) in records(start)) {
      switch (id) {
        case 0x0203:
          put(u16(at), u16(at + 2), number(data.getFloat64(at + 6, Endian.little), u16(at + 4)));
        case 0x027e:
          put(u16(at), u16(at + 2), number(rk(u32(at + 6)), u16(at + 4)));
        case 0x00bd:
          for (var i = 0; i < (n - 6) ~/ 6; i++) {
            put(u16(at), u16(at + 2) + i, number(rk(u32(at + 6 + i * 6)), u16(at + 4 + i * 6)));
          }
        case 0x00fd:
          final s = u32(at + 6);
          if (s < strings.length) put(u16(at), u16(at + 2), strings[s]);
        case 0x0204:
          put(u16(at), u16(at + 2), _string(u16(at + 6), at + 8));
        case 0x0006:
          if (u16(at + 12) == 0xffff) {
            // 公式结果是文字时，内容在下一条 STRING 记录里。
            if (bytes[at + 6] == 0) pendingText = (u16(at), u16(at + 2));
          } else {
            put(u16(at), u16(at + 2), number(data.getFloat64(at + 6, Endian.little), u16(at + 4)));
          }
        case 0x0207:
          if (pendingText != null) put(pendingText.$1, pendingText.$2, _string(u16(at), at + 2));
          pendingText = null;
      }
    }
    final rows = cells.keys.toList()..sort();
    return [
      for (final r in rows)
        [
          for (var c = 0; c <= cells[r]!.keys.reduce((a, b) => a > b ? a : b); c++) cells[r]![c] ?? '',
        ],
    ];
  }
}
