import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'sync_models.dart';

/// App 端同步 API 契约；真实实现走 HTTP，测试可注入内存假服务端。
abstract class SyncApiClient {
  Future<LoginResult> login({
    required String username,
    required String password,
    required String deviceId,
    required String deviceName,
  });

  Future<LoginResult> register({
    required String username,
    required String display,
    required String password,
    required String ledgerName,
    required String deviceId,
    required String deviceName,
    String inviteCode = '',
  }) async {
    throw UnsupportedError('register not supported');
  }

  /// 让这次用的登录信息在服务器上失效。
  Future<void> logout() async {
    throw UnsupportedError('logout not supported');
  }

  /// 改密码；服务器会让其他设备都重新登录。
  Future<void> changePassword({required String oldPassword, required String newPassword}) async {
    throw UnsupportedError('changePassword not supported');
  }

  /// 登录着这个账号的设备，最近用过的在前。
  Future<List<AccountDevice>> accountDevices() async {
    throw UnsupportedError('accountDevices not supported');
  }

  Future<void> revokeDevice(int id) async {
    throw UnsupportedError('revokeDevice not supported');
  }

  /// 注销账号，不能恢复。
  Future<void> deleteAccount({required String password}) async {
    throw UnsupportedError('deleteAccount not supported');
  }

  Future<List<LedgerSummary>> listLedgers() async {
    throw UnsupportedError('listLedgers not supported');
  }

  Future<LedgerSession> createLedger(String name) async {
    throw UnsupportedError('createLedger not supported');
  }

  Future<LedgerSession> switchLedger(String ledgerUuid) async {
    throw UnsupportedError('switchLedger not supported');
  }

  Future<ShareLedgerResult> shareLedger() async {
    throw UnsupportedError('shareLedger not supported');
  }

  Future<LedgerSession> joinLedger(String code) async {
    throw UnsupportedError('joinLedger not supported');
  }

  /// 删除只有自己的账本；[leave] 为 true 时是退出还有别人的账本。
  Future<void> removeLedger(String ledgerUuid, {required bool leave}) async {
    throw UnsupportedError('removeLedger not supported');
  }

  Future<PushResult> push({
    required String deviceId,
    required List<SyncRecord> records,
  });

  Future<PullResult> pull({required int since, int limit = 500});

  /// 服务器的说明和额度。带着登录信息时还有自己的等级和用量；老服务端没有，返回 [ServerPlan.none]。
  Future<ServerPlan> serverPlan() async => ServerPlan.none;

  Future<bool> blobExists(String sha256, {bool thumb = false});

  Future<Uint8List> getBlob(String sha256, {bool thumb = false});

  Future<void> putBlob(String sha256, Uint8List bytes, {bool thumb = false});

  void close();
}

/// 能说明「这次请求是给哪本账的」的客户端。
///
/// 服务器的「当前账本」跟着账号走：同一账号的另一台手机切换后，不说明账本的
/// 推送会进错账本。带上编号后由服务端核对；支持的服务端会在响应里回显。
abstract interface class LedgerScopedApi {
  String? get ledgerUuid;
  set ledgerUuid(String? value);

  /// 服务端是否回显过 [ledgerUuid]；false 说明是旧服务端，编号没起作用。
  bool get ledgerConfirmed;
}

typedef HandoffScope = ({String userUuid, String memberUuid, String ledgerUuid, String epoch, int maxSeq});

abstract interface class HandoffApi {
  Future<({HandoffScope scope, PullResult page})> handoffPull(int since);
  Future<PushResult> handoffPush(HandoffScope scope, String deviceId, List<SyncRecord> records);
}

abstract class SyncApiFactory {
  SyncApiClient create({required String baseUrl, String? token});
}

class HttpSyncApiFactory implements SyncApiFactory {
  const HttpSyncApiFactory();

  @override
  SyncApiClient create({required String baseUrl, String? token}) =>
      HttpSyncApiClient(baseUrl: baseUrl, token: token);
}

class HttpSyncApiClient implements SyncApiClient, LedgerScopedApi, HandoffApi {
  HttpSyncApiClient({required String baseUrl, this.token})
      : baseUrl = baseUrl.replaceAll(RegExp(r'/+$'), '');

  final String baseUrl;
  final String? token;

  static const ledgerHeader = 'X-Ledger-Uuid';

  @override
  String? ledgerUuid;

  @override
  bool ledgerConfirmed = false;

  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 8)
    ..idleTimeout = const Duration(seconds: 30);

  Uri _uri(String path, [Map<String, String>? query]) {
    final uri = Uri.parse('$baseUrl$path');
    return query == null ? uri : uri.replace(queryParameters: query);
  }

  Future<HttpClientResponse> _open(
    String method,
    Uri uri, {
    List<int>? body,
    String? contentType,
  }) async {
    try {
      final request = await _client
          .openUrl(method, uri)
          .timeout(const Duration(seconds: 10));
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (token != null && token!.isNotEmpty) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      }
      final ledger = ledgerUuid;
      if (ledger != null && ledger.isNotEmpty) {
        request.headers.set(ledgerHeader, ledger);
      }
      if (body != null) {
        request.headers.set(HttpHeaders.contentTypeHeader,
            contentType ?? 'application/octet-stream');
        request.headers.contentLength = body.length;
        request.add(body);
      }
      final response = await request.close().timeout(const Duration(seconds: 30));
      if (ledger != null &&
          ledger.isNotEmpty &&
          response.headers.value(ledgerHeader) == ledger) {
        ledgerConfirmed = true;
      }
      return response;
    } on TimeoutException {
      throw const SyncOfflineException();
    } on SocketException catch (e) {
      throw SyncOfflineException('无法连接服务器：${e.message}');
    } on HandshakeException catch (e) {
      throw SyncOfflineException('安全连接失败：${e.message}');
    } on HttpException catch (e) {
      throw SyncOfflineException('网络异常：${e.message}');
    }
  }

  Future<Uint8List> _readBytes(HttpClientResponse response) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(const Duration(seconds: 60))) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  Future<void> _ensureOk(HttpClientResponse response) async {
    if (response.statusCode >= 200 && response.statusCode < 300) return;
    String message = '服务器返回 ${response.statusCode}';
    try {
      final text = await utf8.decodeStream(response)
          .timeout(const Duration(seconds: 5));
      if (text.isNotEmpty) {
        try {
          final decoded = jsonDecode(text);
          if (decoded is Map && decoded['error'] != null) {
            message = decoded['error'].toString();
          }
        } catch (_) {
          message = text;
        }
      }
    } catch (_) {}
    throw SyncException(message, statusCode: response.statusCode);
  }

  Future<Map<String, dynamic>> _jsonBody(HttpClientResponse response) async {
    final text = await utf8
        .decodeStream(response)
        .timeout(const Duration(seconds: 30));
    final decoded = jsonDecode(text);
    if (decoded is! Map) throw const SyncException('服务器响应格式不正确');
    return Map<String, dynamic>.from(decoded);
  }

  @override
  Future<LoginResult> login({
    required String username,
    required String password,
    required String deviceId,
    required String deviceName,
  }) async {
    final response = await _open(
      'POST',
      _uri('/v1/auth/login'),
      body: utf8.encode(jsonEncode({
        'username': username,
        'password': password,
        'device_id': deviceId,
        'device_name': deviceName,
      })),
      contentType: 'application/json; charset=utf-8',
    );
    await _ensureOk(response);
    return LoginResult.fromJson(await _jsonBody(response));
  }

  @override
  Future<LoginResult> register({
    required String username,
    required String display,
    required String password,
    required String ledgerName,
    required String deviceId,
    required String deviceName,
    String inviteCode = '',
  }) async {
    final response = await _open(
      'POST',
      _uri('/v1/auth/register'),
      body: utf8.encode(jsonEncode({
        'username': username,
        'display': display,
        'password': password,
        'ledger_name': ledgerName,
        'device_id': deviceId,
        'device_name': deviceName,
        if (inviteCode.trim().isNotEmpty) 'invite_code': inviteCode.trim(),
      })),
      contentType: 'application/json; charset=utf-8',
    );
    await _ensureOk(response);
    return LoginResult.fromJson(await _jsonBody(response));
  }

  Future<void> _post(String path, Map<String, Object?> body) async {
    final response = await _open(
      'POST',
      _uri(path),
      body: utf8.encode(jsonEncode(body)),
      contentType: 'application/json; charset=utf-8',
    );
    await _ensureOk(response);
    await response.drain<void>();
  }

  @override
  Future<void> logout() => _post('/v1/auth/logout', const {});

  @override
  Future<void> changePassword({required String oldPassword, required String newPassword}) =>
      _post('/v1/account/password', {'old_password': oldPassword, 'new_password': newPassword});

  @override
  Future<List<AccountDevice>> accountDevices() async {
    final response = await _open('GET', _uri('/v1/account/devices'));
    await _ensureOk(response);
    final body = await _jsonBody(response);
    return [
      for (final item in (body['devices'] as List? ?? const []))
        if (item is Map) AccountDevice.fromJson(Map<String, dynamic>.from(item)),
    ];
  }

  @override
  Future<void> revokeDevice(int id) => _post('/v1/account/devices/revoke', {'id': id});

  @override
  Future<void> deleteAccount({required String password}) =>
      _post('/v1/account/delete', {'password': password});

  @override
  Future<List<LedgerSummary>> listLedgers() async {
    final response = await _open('GET', _uri('/v1/ledgers'));
    await _ensureOk(response);
    final body = await _jsonBody(response);
    return [
      for (final item in (body['ledgers'] as List? ?? const []))
        if (item is Map) LedgerSummary.fromJson(Map<String, dynamic>.from(item)),
    ];
  }

  @override
  Future<LedgerSession> createLedger(String name) async {
    final response = await _open(
      'POST',
      _uri('/v1/ledgers'),
      body: utf8.encode(jsonEncode({'name': name})),
      contentType: 'application/json; charset=utf-8',
    );
    await _ensureOk(response);
    return LedgerSession.fromJson(await _jsonBody(response));
  }

  @override
  Future<LedgerSession> switchLedger(String ledgerUuid) async {
    final response = await _open(
      'POST',
      _uri('/v1/ledgers/switch'),
      body: utf8.encode(jsonEncode({'ledger_uuid': ledgerUuid})),
      contentType: 'application/json; charset=utf-8',
    );
    await _ensureOk(response);
    return LedgerSession.fromJson(await _jsonBody(response));
  }

  @override
  Future<ShareLedgerResult> shareLedger() async {
    final response = await _open(
      'POST',
      _uri('/v1/ledgers/share'),
      body: utf8.encode('{}'),
      contentType: 'application/json; charset=utf-8',
    );
    await _ensureOk(response);
    return ShareLedgerResult.fromJson(await _jsonBody(response));
  }

  @override
  Future<LedgerSession> joinLedger(String code) async {
    final response = await _open(
      'POST',
      _uri('/v1/ledgers/join'),
      body: utf8.encode(jsonEncode({'code': code})),
      contentType: 'application/json; charset=utf-8',
    );
    await _ensureOk(response);
    return LedgerSession.fromJson(await _jsonBody(response));
  }

  @override
  Future<void> removeLedger(String ledgerUuid, {required bool leave}) async {
    final response = await _open(
      'POST',
      _uri(leave ? '/v1/ledgers/leave' : '/v1/ledgers/delete'),
      body: utf8.encode(jsonEncode({'ledger_uuid': ledgerUuid})),
      contentType: 'application/json; charset=utf-8',
    );
    await _ensureOk(response);
    await response.drain<void>();
  }

  @override
  Future<PushResult> push({
    required String deviceId,
    required List<SyncRecord> records,
  }) async {
    final response = await _open(
      'POST',
      _uri('/v1/sync/push'),
      body: utf8.encode(jsonEncode({
        'device_id': deviceId,
        'records': [for (final record in records) record.toJson()],
      })),
      contentType: 'application/json; charset=utf-8',
    );
    await _ensureOk(response);
    return PushResult.fromJson(await _jsonBody(response));
  }

  @override
  Future<PullResult> pull({required int since, int limit = 500}) async {
    final response = await _open(
      'GET',
      _uri('/v1/sync/pull', {'since': '$since', 'limit': '$limit'}),
    );
    await _ensureOk(response);
    return PullResult.fromJson(await _jsonBody(response));
  }

  Future<Map<String, dynamic>> _handoffBody(HttpClientResponse response) async {
    await _ensureOk(response);
    final body = await _jsonBody(response);
    if (ledgerUuid == null || response.headers.value(ledgerHeader) != ledgerUuid) {
      throw const SyncException('服务器未确认交接账本，请升级服务器后再试');
    }
    return body;
  }

  @override
  Future<({HandoffScope scope, PullResult page})> handoffPull(int since) async {
    final body = await _handoffBody(await _open(
      'GET', _uri('/v1/sync/handoff/pull', {'since': '$since'}),
    ));
    final page = PullResult.fromJson(body);
    if (body['next_since'] is! int || body['has_more'] is! bool ||
        (body['records'] as List).length != page.records.length) {
      throw const SyncException('服务器返回的交接进度不完整');
    }
    return (scope: (
      userUuid: body['user_uuid'] as String, memberUuid: body['member_uuid'] as String,
      ledgerUuid: body['ledger_uuid'] as String, epoch: page.epoch, maxSeq: body['max_seq'] as int,
    ), page: page);
  }

  @override
  Future<PushResult> handoffPush(HandoffScope scope, String deviceId, List<SyncRecord> records) async {
    final body = await _handoffBody(await _open(
      'POST', _uri('/v1/sync/handoff/push'),
      body: utf8.encode(jsonEncode({
        'scope': {
          'user_uuid': scope.userUuid, 'member_uuid': scope.memberUuid,
          'ledger_uuid': scope.ledgerUuid, 'epoch': scope.epoch, 'max_seq': scope.maxSeq,
        },
        'device_id': deviceId,
        'records': [for (final record in records) record.toJson()],
      })),
      contentType: 'application/json; charset=utf-8',
    ));
    if (body['server_seq'] is! int) throw const SyncException('服务器未确认交接进度');
    return PushResult.fromJson(body);
  }

  Uri _blobUri(String sha256, bool thumb) =>
      _uri('/v1/blobs/$sha256${thumb ? '/thumb' : ''}');

  @override
  Future<bool> blobExists(String sha256, {bool thumb = false}) async {
    final response = await _open('HEAD', _blobUri(sha256, thumb));
    if (response.statusCode == 200) {
      await response.drain<void>();
      return true;
    }
    if (response.statusCode == 404) {
      await response.drain<void>();
      return false;
    }
    await _ensureOk(response);
    return false;
  }

  @override
  Future<Uint8List> getBlob(String sha256, {bool thumb = false}) async {
    final response = await _open('GET', _blobUri(sha256, thumb));
    await _ensureOk(response);
    return _readBytes(response);
  }

  @override
  Future<ServerPlan> serverPlan() async {
    final signedIn = token != null && token!.isNotEmpty;
    final response = await _open('GET', _uri(signedIn ? '/v1/account/plan' : '/v1/server/info'));
    if (response.statusCode == 404) {
      await response.drain<void>();
      return ServerPlan.none;
    }
    await _ensureOk(response);
    return ServerPlan.fromJson(await _jsonBody(response));
  }

  @override
  Future<void> putBlob(String sha256, Uint8List bytes, {bool thumb = false}) async {
    final response = await _open(
      'PUT',
      _blobUri(sha256, thumb),
      body: bytes,
      contentType: 'application/octet-stream',
    );
    await _ensureOk(response);
    await response.drain<void>();
  }

  @override
  void close() {
    _client.close(force: true);
  }
}
