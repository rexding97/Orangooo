import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/ledgers/ledger_contracts.dart';
import '../p2p/identity/device_identity.dart' show SecretStore, SecureSecretStore;
import 'sync_api.dart';
import 'sync_models.dart';

String normalizeServerUrl(String input) {
  var value = input.trim();
  while (value.endsWith('/')) {
    value = value.substring(0, value.length - 1);
  }
  return value;
}

/// 服务器账号的登录凭据。含 token，不要打印。
@immutable
class ServerCredentials {
  const ServerCredentials({
    required this.serverUrl,
    required this.token,
    required this.userUuid,
    required this.username,
    required this.displayName,
  });

  final String serverUrl;
  final String token;
  final String userUuid;
  final String username;
  final String displayName;

  String get shownName => displayName.trim().isEmpty ? username : displayName.trim();

  /// 是不是同一个人在同一台服务器上的账号。老服务端不给用户编号，就比用户名。
  bool sameUser({required String serverUrl, String? userUuid, String? username}) {
    if (normalizeServerUrl(serverUrl) != normalizeServerUrl(this.serverUrl)) return false;
    final uuid = userUuid ?? '';
    if (uuid.isNotEmpty && this.userUuid.isNotEmpty) return uuid == this.userUuid;
    return username != null && username.isNotEmpty && username == this.username;
  }
}

/// 用一个账号操作服务器上的账本；只动服务器，本机的部分见 `ServerLedgers`。
class RemoteLedgers {
  RemoteLedgers({required this.credentials, required this.apiFactory, this.onUnauthorized});

  final ServerCredentials credentials;
  final SyncApiFactory apiFactory;
  final void Function(String token)? onUnauthorized;

  Future<List<LedgerSummary>> list() => _run((c) => c.listLedgers());
  Future<LedgerSession> create(String name) => _run((c) => c.createLedger(name));
  Future<LedgerSession> open(String ledgerUuid) => _run((c) => c.switchLedger(ledgerUuid));

  Future<LedgerSession> join(String code) => _run(
    (c) => c.joinLedger(code),
    text: (e) => e.statusCode == 404 || e.message == 'invalid_invite' ? '邀请码无效，请核对后重试' : null,
  );

  /// 删除只有自己的账本，或退出还有别人的账本。
  Future<void> remove(String ledgerUuid, {required bool leave}) => _run(
    (c) => c.removeLedger(ledgerUuid, leave: leave),
    text: (e) => switch (e.message) {
      'ledger_active' => '这是账号里最后一本账，不能删除',
      'ledger_has_members' => '还有其他成员在用，不能删除；可以刷新后选择退出',
      'last_member' => '只剩你一个成员了，请刷新后选择删除',
      'ledger_not_found' => '这本账本已经不在了，刷新一下看看',
      _ when e.statusCode == 404 => '服务器版本太旧，还不支持删除账本，请先更新服务端',
      _ => null,
    },
  );

  Future<T> _run<T>(
    Future<T> Function(SyncApiClient client) action, {
    String? Function(SyncException e)? text,
  }) async {
    final client = apiFactory.create(baseUrl: credentials.serverUrl, token: credentials.token);
    try {
      return await action(client);
    } on SyncException catch (e) {
      if (e.unauthorized) {
        onUnauthorized?.call(credentials.token);
        throw const SyncException('登录已过期，请重新登录账号', statusCode: 401);
      }
      final message = text?.call(e);
      if (message == null) rethrow;
      throw SyncException(message, statusCode: e.statusCode);
    } finally {
      client.close();
    }
  }
}

/// 这台手机登录的服务器账号，全 App 一个，和正在用哪本账、那本账怎么同步都没有关系。
///
/// 登录、退出都不改账本里的内容。用这个账号同步的账本会跟着换新登录信息，见 `SyncService`。
class ServerAccount extends ChangeNotifier {
  ServerAccount({
    required this.prefs,
    this.secrets = const SecureSecretStore(),
    this.apiFactory = const HttpSyncApiFactory(),
    this.deviceName,
  });

  /// 不涉及机密的部分（地址、用户名）存在普通设置里，token 只进系统安全存储。
  static const String infoKey = 'server_account_v1';
  static const String tokenKey = 'server_account_token';

  final SharedPreferences prefs;
  final SecretStore secrets;
  final SyncApiFactory apiFactory;

  /// 这台手机叫什么，登录时告诉服务器，好在「登录的设备」里认出来。
  final Future<String> Function()? deviceName;

  ServerCredentials? _known;
  bool _signedOut = false;
  bool _disposed = false;

  bool get signedIn => _known?.token.isNotEmpty ?? false;
  ServerCredentials? get credentials => signedIn ? _known : null;

  /// 上次用的账号，填登录表单用；token 可能是空的。
  ServerCredentials? get lastKnown => _known;

  /// 用户自己退出的；和登录过期不同，用这个账号的账本都要停下来。
  bool get signedOut => _signedOut;

  /// 登录过，但服务器已经不认了。
  bool get expired => _known != null && !signedIn && !_signedOut;

  /// 没登录时为 null。
  RemoteLedgers? get remote => signedIn
      ? RemoteLedgers(credentials: _known!, apiFactory: apiFactory, onUnauthorized: reportExpired)
      : null;

  Future<void> load() async {
    final raw = prefs.getString(infoKey);
    if (raw == null) return;
    final Map<String, dynamic> info;
    try {
      info = (jsonDecode(raw) as Map).cast<String, dynamic>();
    } catch (_) {
      return;
    }
    String text(String key) => (info[key] ?? '').toString();
    _signedOut = info['signed_out'] == true;
    var token = '';
    if (!_signedOut) {
      try {
        token = await secrets.read(tokenKey) ?? '';
      } catch (_) {
        // 读不出来就当作要重新登录，账本里的数据不受影响。
      }
    }
    _known = ServerCredentials(
      serverUrl: text('server_url'),
      token: token,
      userUuid: text('user_uuid'),
      username: text('username'),
      displayName: text('display_name'),
    );
    _notify();
  }

  /// 以前账号记在账本里：第一次用新版时，把已经登录的那个接过来，不用重新登录。
  Future<void> adoptFrom(LedgerManager manager, {required bool onlyActive}) async {
    if (_known != null) return;
    final activeId = manager.active.localId;
    final candidates = [
      ...manager.ledgers.where((l) => l.localId == activeId),
      if (!onlyActive) ...manager.ledgers.where((l) => l.localId != activeId),
    ];
    for (final ledger in candidates) {
      if (ledger.mode != LedgerMode.server) continue;
      try {
        final db = (await manager.open(ledger.localId)).db;
        final meta = {for (final m in await db.select(db.syncMeta).get()) m.key: m.value};
        final token = meta['token'] ?? '';
        final url = normalizeServerUrl(meta['server_url'] ?? '');
        if (token.isEmpty || url.isEmpty || _known != null) continue;
        await _save(
          ServerCredentials(
            serverUrl: url,
            token: token,
            userUuid: meta['user_uuid'] ?? '',
            username: meta['username'] ?? '',
            displayName: meta['display_name'] ?? '',
          ),
        );
        return;
      } catch (_) {
        // 某一本打不开，看下一本。
      }
    }
  }

  /// [remember] 为 false 时只拿登录信息，不换掉这台手机登录的账号。
  Future<ServerCredentials> signIn({
    required String serverUrl,
    required String username,
    required String password,
    bool remember = true,
  }) => _enter(
    remember: remember,
    serverUrl: serverUrl,
    username: username,
    password: password,
    action: '登录',
    request: (client, deviceId, name) => client.login(
      username: username.trim(),
      password: password,
      deviceId: deviceId,
      deviceName: name,
    ),
    text: (e) => e.statusCode == 401 ? '用户名或密码不正确' : null,
  );

  /// 注册后服务器上会有一本空账本，要不要下载由用户决定。
  Future<ServerCredentials> register({
    required String serverUrl,
    required String username,
    required String password,
    String display = '',
    String inviteCode = '',
    bool remember = true,
  }) {
    final shown = display.trim().isEmpty ? username.trim() : display.trim();
    return _enter(
      remember: remember,
      serverUrl: serverUrl,
      username: username,
      password: password,
      action: '注册',
      request: (client, deviceId, name) => client.register(
        username: username.trim(),
        display: shown,
        password: password,
        ledgerName: '$shown的账本',
        deviceId: deviceId,
        deviceName: name,
        inviteCode: inviteCode,
      ),
      text: (e) => switch (e.message) {
        'registration_closed' => '这台服务器没有开放注册，请让管理它的人帮你建账号',
        'invite_required' => '注册要填邀请码。没有的话，请向提供这个服务的人要一个',
        'invalid_invite' => '邀请码不对，或者已经用完、过期了',
        _ when e.statusCode == 409 => '这个用户名已经被注册了，换一个试试',
        'username_taken' => '这个用户名已经被注册了，换一个试试',
        'password_too_short' => _tooShort,
        'bad_request' => '注册信息不合适：用户名只能是字母数字下划线点横线，密码不能为空',
        _ => null,
      },
    );
  }

  /// 问不到就用应用名，不能因此登录不了。
  Future<String> _name() async {
    try {
      final name = (await deviceName?.call())?.trim() ?? '';
      if (name.isNotEmpty) return name;
    } catch (_) {}
    return '橙团记账';
  }

  Future<ServerCredentials> _enter({
    required String serverUrl,
    required String username,
    required String password,
    required bool remember,
    required String action,
    required Future<LoginResult> Function(SyncApiClient client, String deviceId, String name) request,
    required String? Function(SyncException e) text,
  }) async {
    final url = normalizeServerUrl(serverUrl);
    if (url.isEmpty) throw const SyncException('请填写服务器地址');
    if (username.trim().isEmpty || password.isEmpty) throw const SyncException('请填写用户名和密码');
    SyncApiClient? client;
    try {
      client = apiFactory.create(baseUrl: url);
      final result = await request(client, prefs.getString('device.id') ?? '', await _name());
      if (result.token.isEmpty) throw SyncException('$action响应不完整');
      final next = ServerCredentials(
        serverUrl: url,
        token: result.token,
        userUuid: result.userUuid,
        username: result.username.isEmpty ? username.trim() : result.username,
        displayName: result.display,
      );
      // 同一个人重新登录，服务器会让旧的登录信息失效，所以一定要换上新的。
      final same = _known?.sameUser(
        serverUrl: next.serverUrl,
        userUuid: next.userUuid,
        username: next.username,
      );
      if (remember || same == true) await _save(next);
      return next;
    } on SyncOfflineException {
      throw const SyncException('无法连接服务器，请检查地址和网络');
    } on SyncException catch (e) {
      throw SyncException(text(e) ?? e.message, statusCode: e.statusCode);
    } on IOException {
      throw const SyncException('无法连接服务器，请检查地址和网络');
    } on TimeoutException {
      throw const SyncException('连接服务器超时，请稍后再试');
    } on ArgumentError {
      throw const SyncException('服务器地址不对，应该像 https://ledger.example.com');
    } on FormatException {
      throw const SyncException('服务器地址不对，应该像 https://ledger.example.com');
    } finally {
      client?.close();
    }
  }

  static const _tooShort = '密码太短，至少要 8 位';

  /// 改密码；其他登录着的设备都要用新密码重新登录，这台不用。
  Future<void> changePassword({required String oldPassword, required String newPassword}) =>
      _manage((c) => c.changePassword(oldPassword: oldPassword, newPassword: newPassword));

  Future<List<AccountDevice>> devices() => _manage((c) => c.accountDevices());

  /// 让另一台设备退出登录。它本机的账都还在，只是不再同步。
  Future<void> removeDevice(int id) => _manage((c) => c.revokeDevice(id));

  /// 注销账号，服务器上的数据不能恢复。先看好本机还有没有跟着这个账号的账本，
  /// 见 `ServerLedgers.following`：账号没了以后它们就不能再转成别的同步方式。
  Future<void> deleteAccount(String password) async {
    await _manage((c) => c.deleteAccount(password: password));
    await signOut(revoke: false);
    // 不留着用户名：这个账号已经没有了。
    _known = null;
    await prefs.remove(infoKey);
    _notify();
  }

  Future<T> _manage<T>(Future<T> Function(SyncApiClient client) action) async {
    final remote = this.remote;
    if (remote == null) throw const SyncException('请先登录账号');
    return remote._run(
      action,
      text: (e) => switch (e.message) {
        'wrong_password' => '当前密码不对',
        'password_too_short' => _tooShort,
        'too_many_attempts' => '试得太多了，请过 10 分钟再试',
        'device_not_found' => '这台设备已经退出了，刷新一下看看',
        _ when e is SyncOfflineException => '无法连接服务器，请检查网络',
        _ when e.statusCode == 404 => '服务器版本太旧，还不支持，请先更新服务端',
        _ when e.statusCode > 0 => '服务器没有处理成功，请稍后再试',
        _ => null,
      },
    );
  }

  /// 账本里的内容都不动；用这个账号同步的账本停下来，重新登录后接着同步。
  Future<void> signOut({bool revoke = true}) async {
    final known = _known;
    if (known == null) return;
    // 顺便告诉服务器这份登录信息作废；连不上也照样退出。
    if (revoke && known.token.isNotEmpty) unawaited(_revoke(known));
    _signedOut = true;
    _known = _withToken(known, '');
    await _persist();
    _notify();
  }

  Future<void> _revoke(ServerCredentials known) async {
    SyncApiClient? client;
    try {
      client = apiFactory.create(baseUrl: known.serverUrl, token: known.token);
      await client.logout();
    } catch (_) {
      // 老服务端没有这个接口，或者没网。
    } finally {
      client?.close();
    }
  }

  /// 服务器不认 [token] 了。已经换过新的就不理会。
  void reportExpired(String token) {
    final known = _known;
    if (known == null || known.token.isEmpty || known.token != token) return;
    _known = _withToken(known, '');
    unawaited(_persist().catchError((_) {}));
    _notify();
  }

  static ServerCredentials _withToken(ServerCredentials c, String token) => ServerCredentials(
    serverUrl: c.serverUrl,
    token: token,
    userUuid: c.userUuid,
    username: c.username,
    displayName: c.displayName,
  );

  Future<void> _save(ServerCredentials next) async {
    _known = next;
    _signedOut = false;
    await _persist();
    _notify();
  }

  Future<void> _persist() async {
    final known = _known!;
    // 先处理 token：写到一半被杀，最多是要重新登录，不会留下退出过的登录信息。
    try {
      await (known.token.isEmpty
          ? secrets.delete(tokenKey)
          : secrets.write(tokenKey, known.token));
    } catch (_) {
      // 存不进去不影响这次使用，下次打开 App 要重新登录。
    }
    await prefs.setString(
      infoKey,
      jsonEncode({
        'server_url': known.serverUrl,
        'user_uuid': known.userUuid,
        'username': known.username,
        'display_name': known.displayName,
        if (_signedOut) 'signed_out': true,
      }),
    );
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
