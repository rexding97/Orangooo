import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

enum WebDavProblem { network, auth, notFound, full, busy, server }

class WebDavException implements Exception {
  const WebDavException(this.problem, [this.status = 0]);

  final WebDavProblem problem;
  final int status;

  /// 给用户看的说明。
  String get message => switch (problem) {
    WebDavProblem.network => '连不上网盘，检查一下地址和网络',
    WebDavProblem.auth => '网盘的账号或密码不对',
    WebDavProblem.notFound => '网盘上没有这个位置，检查一下地址',
    WebDavProblem.full => '网盘空间不够了',
    WebDavProblem.busy => '网盘暂时限速了，过一会儿会接着传',
    WebDavProblem.server => '网盘出错了（$status）',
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
    throw WebDavException(switch (status) {
      401 || 403 => WebDavProblem.auth,
      404 || 409 => WebDavProblem.notFound,
      507 => WebDavProblem.full,
      429 || 503 => WebDavProblem.busy,
      _ => WebDavProblem.server,
    }, status);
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
  Future<List<String>?> list(String path) async {
    final (status, body) = await _send(
      'PROPFIND',
      path.isEmpty ? '' : '$path/',
      headers: const {'Depth': '1', 'Content-Type': 'application/xml'},
      body: utf8.encode(
        '<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop></d:propfind>',
      ),
      also: const {404},
    );
    if (status == 404) return null;
    final self = _uri(path).pathSegments.where((s) => s.isNotEmpty).length;
    final names = <String>{};
    for (final m in RegExp(r'<(?:\w+:)?href>([^<]+)</', caseSensitive: false).allMatches(
      utf8.decode(body, allowMalformed: true),
    )) {
      final href = m[1]!.trim().replaceAll('&amp;', '&');
      final segments = (Uri.tryParse(href)?.pathSegments ?? const <String>[])
          .where((s) => s.isNotEmpty)
          .toList();
      // 第一项是目录自己。
      if (segments.length == self + 1) names.add(segments.last);
    }
    return names.toList()..sort();
  }

  Future<Uint8List?> get(String path) async {
    final (status, body) = await _send('GET', path, also: const {404});
    return status == 404 ? null : body;
  }

  Future<void> put(String path, List<int> bytes) =>
      _send('PUT', path, body: bytes, headers: const {'Content-Type': 'application/octet-stream'});

  /// 先传到临时名字再改名：传到一半断了，不会留下一个看着正常的坏文件。
  Future<void> putSafely(String path, List<int> bytes) async {
    await put('$path.part', bytes);
    await _send(
      'MOVE',
      '$path.part',
      headers: {'Destination': _uri(path).toString(), 'Overwrite': 'T'},
    );
  }

  Future<void> delete(String path) => _send('DELETE', path, also: const {404});
}
