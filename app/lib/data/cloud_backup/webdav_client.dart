import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

enum WebDavProblem { network, auth, notFound, readOnly, full, busy, server }

class WebDavException implements Exception {
  const WebDavException(this.problem, [this.status = 0, this.method = '']);

  final WebDavProblem problem;
  final int status;

  /// 出错时在做的动作（WebDAV 的方法名），没有就是空的。
  final String method;

  String get _doing => switch (method) {
    'PROPFIND' => '看目录时',
    'GET' => '下载时',
    'PUT' => '上传时',
    'MKCOL' => '建文件夹时',
    'MOVE' => '改名时',
    'DELETE' => '删旧文件时',
    _ => '',
  };

  /// 给用户看的说明。
  String get message => switch (problem) {
    WebDavProblem.network => '连不上网盘，检查一下地址和网络',
    WebDavProblem.auth => '网盘的账号或密码不对',
    WebDavProblem.notFound => '网盘上没有这个位置，检查一下地址',
    WebDavProblem.full => '网盘空间不够了',
    WebDavProblem.busy => '网盘暂时限速了，过一会儿会接着传',
    WebDavProblem.readOnly => '这个位置不能存文件（$status）。地址要填到网盘里一个能写入的文件夹，比如在后面加上 /文件夹名/，并确认这个账号能写入',
    WebDavProblem.server => '网盘出错了（${_doing.isEmpty ? '' : '$_doing，'}$status）',
  };

  @override
  String toString() => message;
}

/// 只用到备份需要的几个动作的 WebDAV 连接。路径都相对用户填的地址，用 / 分隔，不带开头的 /。
class WebDavClient {
  WebDavClient({required String baseUrl, required String username, required String password})
    : _base = Uri.parse(baseUrl.trim().endsWith('/') ? baseUrl.trim() : '${baseUrl.trim()}/'),
      _auth = 'Basic ${base64Encode(utf8.encode('$username:$password'))}';

  final Uri _base;

  /// 用户填的地址，末尾带 /。
  String get base => '$_base';
  final String _auth;
  final HttpClient _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..idleTimeout = const Duration(seconds: 30);

  /// 地址看起来能不能用（http 或 https，带主机名）。
  static bool looksValid(String url) {
    final u = Uri.tryParse(url.trim());
    return u != null && (u.scheme == 'http' || u.scheme == 'https') && u.host.isNotEmpty;
  }

  void close() => _http.close(force: true);

  Uri _uri(String path) => _base.replace(
    pathSegments: [
      ..._base.pathSegments.where((s) => s.isNotEmpty),
      ...path.split('/').where((s) => s.isNotEmpty),
    ],
  );

  Future<(int, Uint8List)> _send(
    String method,
    String path, {
    List<int>? body,
    Map<String, String> headers = const {},
    Set<int> ok = const {200, 201, 204, 207},
    Set<int> also = const {},
  }) async {
    final HttpClientResponse response;
    final BytesBuilder bytes = BytesBuilder(copy: false);
    try {
      final request = await _http.openUrl(method, _uri(path));
      request.followRedirects = false;
      request.headers.set(HttpHeaders.authorizationHeader, _auth);
      headers.forEach(request.headers.set);
      if (body != null) {
        request.contentLength = body.length;
        request.add(body);
      }
      response = await request.close().timeout(const Duration(minutes: 5));
      await for (final chunk in response.timeout(const Duration(minutes: 5))) {
        bytes.add(chunk);
      }
    } on WebDavException {
      rethrow;
    } catch (_) {
      throw const WebDavException(WebDavProblem.network);
    }
    final status = response.statusCode;
    if (ok.contains(status) || also.contains(status)) return (status, bytes.takeBytes());
    // 能看不能写：很多 NAS 的 WebDAV 根目录只是共享文件夹的列表，或者账号只有只读权限。
    final writing = method == 'PUT' || method == 'MKCOL';
    throw WebDavException(switch (status) {
      401 => WebDavProblem.auth,
      403 || 405 when writing => WebDavProblem.readOnly,
      403 => WebDavProblem.auth,
      404 || 409 => WebDavProblem.notFound,
      507 => WebDavProblem.full,
      429 || 503 => WebDavProblem.busy,
      _ => WebDavProblem.server,
    }, status, method);
  }

  /// 建目录，上级没有的一起建；已经有了不算错。
  Future<void> ensureDir(String path) async {
    var at = '';
    for (final part in path.split('/').where((s) => s.isNotEmpty)) {
      at = at.isEmpty ? part : '$at/$part';
      // 405：已经有了。有的服务对已有目录回 301 或 409，再确认一次。
      final (status, _) = await _send('MKCOL', '$at/', also: const {405, 301, 409});
      if (status == 409 && await list(at) == null) {
        throw const WebDavException(WebDavProblem.notFound, 409);
      }
    }
  }

  /// 目录里的名字；目录不存在返回 null。
  Future<List<String>?> list(String path) async => (await sizes(path))?.keys.toList();

  /// 目录里的名字和大小（字节）；服务没给大小的是 null。目录不存在返回 null。
  Future<Map<String, int?>?> sizes(String path) async {
    final (status, body) = await _send(
      'PROPFIND',
      path.isEmpty ? '' : '$path/',
      headers: const {'Depth': '1', 'Content-Type': 'application/xml'},
      body: utf8.encode(
        '<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/><d:getcontentlength/></d:prop></d:propfind>',
      ),
      also: const {404},
    );
    if (status == 404) return null;
    final self = _uri(path).pathSegments.where((s) => s.isNotEmpty).length;
    final found = <String, int?>{};
    // 每一项一个 <response>，里面是地址和大小。
    for (final item in utf8
        .decode(body, allowMalformed: true)
        .split(RegExp(r'<(?:\w+:)?response[\s>]', caseSensitive: false))
        .skip(1)) {
      final m = _href.firstMatch(item);
      if (m == null) continue;
      final href = m[1]!.trim().replaceAll('&amp;', '&');
      final segments = (Uri.tryParse(href)?.pathSegments ?? const <String>[])
          .where((s) => s.isNotEmpty)
          .toList();
      // 第一项是目录自己。
      if (segments.length == self + 1) {
        found[segments.last] = int.tryParse(_length.firstMatch(item)?[1] ?? '');
      }
    }
    return {for (final name in found.keys.toList()..sort()) name: found[name]};
  }

  static final _href = RegExp(r'<(?:\w+:)?href[^>]*>([^<]+)</', caseSensitive: false);
  static final _length = RegExp(r'<(?:\w+:)?getcontentlength[^>]*>\s*(\d+)', caseSensitive: false);

  Future<Uint8List?> get(String path) async {
    final (status, body) = await _send('GET', path, also: const {404});
    return status == 404 ? null : body;
  }

  Future<void> put(String path, List<int> bytes) =>
      _send('PUT', path, body: bytes, headers: const {'Content-Type': 'application/octet-stream'});

  /// 这个位置能不能存文件：传一个小文件再删掉。不能就抛出原因。
  Future<void> checkWritable() async {
    const probe = '.orangooo-write-test';
    await put(probe, utf8.encode('orangooo'));
    try {
      await delete(probe);
    } on WebDavException {
      // 删不掉不影响备份，留着也只是一个 8 字节的小文件。
    }
  }

  bool _noMove = false;

  /// 先传到临时名字再改名：传到一半断了，不会留下一个看着正常的坏文件。
  /// 有的网盘不支持改名，那就直接传到正式名字（内容有校验，坏文件恢复时认得出来）。
  Future<void> putSafely(String path, List<int> bytes) async {
    if (!_noMove) {
      await put('$path.part', bytes);
      try {
        await _send(
          'MOVE',
          '$path.part',
          headers: {'Destination': _uri(path).toString(), 'Overwrite': 'T'},
        );
        return;
      } on WebDavException catch (e) {
        if (e.problem != WebDavProblem.server && e.problem != WebDavProblem.auth) rethrow;
        _noMove = true;
        try {
          await delete('$path.part');
        } on WebDavException {
          // 临时文件删不掉就留着，不算备份失败。
        }
      }
    }
    await put(path, bytes);
  }

  Future<void> delete(String path) => _send('DELETE', path, also: const {404});
}
