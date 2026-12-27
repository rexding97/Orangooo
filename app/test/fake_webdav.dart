import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// 测试用的 WebDAV 服务：文件放在内存里，只实现备份用到的几个动作。
class FakeWebDav {
  FakeWebDav._(this._server);

  final HttpServer _server;
  final Map<String, Uint8List> files = {};
  final Set<String> dirs = {''};
  final List<String> log = [];
  bool reportSizes = true;
  String user = 'u';
  String password = 'p';

  /// 返回非空就直接回这个状态码（模拟限速、空间满）。
  int? Function(String method, String path)? fail;

  /// 返回非空就等它完成再处理（模拟传得慢）。
  Future<void>? Function(String method, String path)? wait;

  String get url => 'http://127.0.0.1:${_server.port}/dav/';
  int count(String method, [String contains = '']) =>
      log.where((l) => l.startsWith('$method ') && l.contains(contains)).length;

  static Future<FakeWebDav> start() async {
    final dav = FakeWebDav._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    dav._server.listen(dav._handle);
    return dav;
  }

  Future<void> close() => _server.close(force: true);

  String _path(Uri uri) {
    final s = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    return s.skip(1).join('/');
  }

  Future<void> _handle(HttpRequest q) async {
    final body = await q.fold<BytesBuilder>(BytesBuilder(), (b, c) => b..add(c));
    final path = _path(q.uri);
    log.add('${q.method} $path');
    void done(int status, [List<int>? out]) {
      q.response.statusCode = status;
      if (out != null) q.response.add(out);
      q.response.close();
    }

    final expected = 'Basic ${base64Encode(utf8.encode('$user:$password'))}';
    if (q.headers.value('authorization') != expected) return done(401);
    if (wait?.call(q.method, path) case final gate?) await gate;
    if (fail?.call(q.method, path) case final status?) return done(status);
    final parent = path.contains('/') ? path.substring(0, path.lastIndexOf('/')) : '';
    switch (q.method) {
      case 'MKCOL':
        if (dirs.contains(path)) return done(405);
        if (!dirs.contains(parent)) return done(409);
        dirs.add(path);
        return done(201);
      case 'PUT':
        if (!dirs.contains(parent)) return done(409);
        files[path] = body.takeBytes();
        return done(201);
      case 'GET':
        final f = files[path];
        return f == null ? done(404) : done(200, f);
      case 'DELETE':
        return files.remove(path) == null ? done(404) : done(204);
      case 'MOVE':
        final f = files.remove(path);
        if (f == null) return done(404);
        files[_path(Uri.parse(q.headers.value('destination')!))] = f;
        return done(201);
      case 'PROPFIND':
        if (!dirs.contains(path)) return done(404);
        final prefix = path.isEmpty ? '' : '$path/';
        final children = {
          for (final n in [...files.keys, ...dirs])
            if (n.startsWith(prefix) && n != path && !n.substring(prefix.length).contains('/')) n,
        };
        final xml = StringBuffer('<?xml version="1.0"?><D:multistatus xmlns:D="DAV:">')
          ..write('<D:response><D:href>/dav/$prefix</D:href></D:response>')
          ..writeAll([
            for (final c in children)
              '<D:response><D:href>/dav/${Uri.encodeFull(c)}${dirs.contains(c) ? '/' : ''}</D:href>'
                  '${!reportSizes || files[c] == null ? '' : '<D:propstat><D:prop><D:getcontentlength>${files[c]!.length}</D:getcontentlength></D:prop></D:propstat>'}'
                  '</D:response>',
          ])
          ..write('</D:multistatus>');
        return done(207, utf8.encode('$xml'));
    }
    done(405);
  }
}
