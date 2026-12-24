import 'package:flutter/foundation.dart';

import '../p2p_contracts.dart';
import 'device_identity.dart';
import 'p2p_codec.dart';

/// 一本账最多的在用设备数；发现服务的关注上限是 64，留出其他账本的余量。
const int maxActiveDevices = 32;
const int maxMemberOps = 1024;
const int maxDeviceNameLength = 64;

/// 名单操作的时间最多比本机快这么多，超过就先不收，免得坏时钟把排序带偏。
const Duration maxOpFuture = Duration(hours: 24);

/// 一条带签名的名单操作：添加或移除设备。
@immutable
class MemberOp {
  const MemberOp._({
    required this.raw,
    required this.opId,
    required this.isAdd,
    required this.ledgerUuid,
    required this.device,
    required this.by,
    required this.ts,
    this.publicKey,
    this.memberUuid = '',
    this.name = '',
    this.survivors = const {},
  });

  /// 原样保留（包括不认识的字段），转发给其他设备时签名才对得上。
  final Map<String, dynamic> raw;
  final String opId;
  final bool isAdd;
  final String ledgerUuid;
  final String device;
  final String by;
  final int ts;
  final Uint8List? publicKey;
  final String memberUuid;
  final String name;
  final Set<String> survivors;

  /// 自己签自己：创建者的第一条，或者已在名单里的设备改名。
  bool get isSelfAdd => isAdd && by == device;

  /// 只检查格式，不验签。格式不对抛 [FormatException]。
  factory MemberOp.parse(Object? json) {
    if (json is! Map) throw const FormatException('名单操作格式不正确');
    final raw = Map<String, dynamic>.from(json);
    final kind = raw['op'];
    if (kind != 'add' && kind != 'remove') throw const FormatException('未知的名单操作');
    if (!isHashText(raw['device']) || !isHashText(raw['by'])) {
      throw const FormatException('设备编号不正确');
    }
    readText(raw, 'sig', max: 100);
    final device = raw['device'] as String;
    final isAdd = kind == 'add';
    Uint8List? publicKey;
    var survivors = const <String>{};
    if (isAdd) {
      publicKey = b64Decode(readText(raw, 'pubkey', max: 64), length: 32);
      if (deviceIdOf(publicKey) != device) throw const FormatException('公钥与设备编号不符');
    } else {
      final list = raw['survivors'];
      if (list is! List || list.length > maxMemberOps || !list.every(isHashText)) {
        throw const FormatException('保留的设备不正确');
      }
      survivors = list.cast<String>().toSet();
    }
    return MemberOp._(
      raw: raw,
      opId: hashText(signingInput(SignPurpose.member, raw)),
      isAdd: isAdd,
      ledgerUuid: readLedgerUuid(raw, 'ledger_uuid'),
      device: device,
      by: raw['by'] as String,
      ts: readInt(raw, 'ts'),
      publicKey: publicKey,
      memberUuid: isAdd ? readText(raw, 'member_uuid') : '',
      name: isAdd ? readText(raw, 'name', max: maxDeviceNameLength) : '',
      survivors: survivors,
    );
  }

  static int byTime(MemberOp a, MemberOp b) {
    final byTs = a.ts.compareTo(b.ts);
    return byTs != 0 ? byTs : a.opId.compareTo(b.opId);
  }
}

@immutable
class RosterEntry {
  const RosterEntry({
    required this.deviceId,
    required this.publicKey,
    required this.name,
    required this.memberUuid,
    required this.active,
  });

  final String deviceId;
  final Uint8List publicKey;
  final String name;
  final String memberUuid;

  /// false = 已被移除；保留记录是为了认出它并明确拒绝。
  final bool active;

  RosterEntry _renamed(String name) => RosterEntry(
        deviceId: deviceId,
        publicKey: publicKey,
        name: name,
        memberUuid: memberUuid,
        active: active,
      );
}

/// 由一组名单操作推算出的结果。只取决于操作集合本身，与到达顺序无关。
class DeviceRoster {
  const DeviceRoster._(this.entries);

  static const DeviceRoster empty = DeviceRoster._({});

  final Map<String, RosterEntry> entries;

  Iterable<RosterEntry> get active => entries.values.where((e) => e.active);
  bool isActive(String deviceId) => entries[deviceId]?.active ?? false;
  bool isRemoved(String deviceId) => entries[deviceId]?.active == false;

  /// [ops] 必须都已验签。
  factory DeviceRoster.evaluate(String root, Iterable<MemberOp> ops) {
    final adds = [for (final op in ops) if (op.isAdd) op]..sort(MemberOp.byTime);
    final removes = [for (final op in ops) if (!op.isAdd) op]..sort(MemberOp.byTime);
    if (!adds.any((op) => op.isSelfAdd && op.device == root)) return empty;

    /// 被移除的设备 → 移除时保留的设备（多次移除取并集）。
    final removed = <String, Set<String>>{};
    var trusted = _trusted(root, adds, removed);
    for (final op in removes) {
      // 按时间依次生效：已经被移除的设备，后来再签的移除不算数。
      if (removed.containsKey(op.by) || !trusted.contains(op.by)) continue;
      removed.update(op.device, (s) => {...s, ...op.survivors}, ifAbsent: () => op.survivors);
      trusted = _trusted(root, adds, removed);
    }

    final entries = <String, RosterEntry>{};
    for (final op in adds) {
      final previous = entries[op.device];
      if (op.isSelfAdd && op.device != root) {
        // 自己签的添加只能改名字，不能把自己加进来，也不能改自己是哪位成员。
        if (previous != null) entries[op.device] = previous._renamed(op.name);
        continue;
      }
      final valid = trusted.contains(op.device) && _grants(op, removed, trusted, root);
      // 加它的人后来被移除、它又不在保留名单里：留一条失效记录，好认出它并拒绝。
      if (!valid && (previous?.active ?? false)) continue;
      entries[op.device] = RosterEntry(
        deviceId: op.device,
        publicKey: op.publicKey!,
        name: op.name,
        memberUuid: op.memberUuid,
        active: valid && !removed.containsKey(op.device),
      );
    }
    return DeviceRoster._(Map.unmodifiable(entries));
  }

  static bool _grants(
    MemberOp add,
    Map<String, Set<String>> removed,
    Set<String> trusted,
    String root,
  ) {
    if (add.isSelfAdd) return add.device == root;
    if (!trusted.contains(add.by)) return false;
    final survivors = removed[add.by];
    return survivors == null || survivors.contains(add.device);
  }

  /// 从创建者出发，沿「谁加了谁」能走到的设备（包括后来被移除的）。
  static Set<String> _trusted(
    String root,
    List<MemberOp> adds,
    Map<String, Set<String>> removed,
  ) {
    final trusted = {root};
    for (var grew = true; grew;) {
      grew = false;
      for (final op in adds) {
        if (!trusted.contains(op.device) && _grants(op, removed, trusted, root)) {
          trusted.add(op.device);
          grew = true;
        }
      }
    }
    return trusted;
  }
}

/// 名单的存放处。
abstract interface class MembershipStore {
  Future<({String? root, List<Map<String, dynamic>> ops})> load();

  /// 在一个事务里：追加 [added]，并把推算结果 [roster] 写进设备表。
  /// [replace] 为 true 时先清掉旧名单（换了一条信任链，例如重新转成设备直连）。
  Future<void> save({
    required String root,
    required List<MemberOp> added,
    required DeviceRoster roster,
    bool replace = false,
  });
}

/// 一本账的设备名单。
class MembershipBook extends ChangeNotifier {
  MembershipBook._(this._store, this.ledgerUuid, this._now);

  static Future<MembershipBook> open(
    MembershipStore store,
    String ledgerUuid, {
    DateTime Function() now = DateTime.now,
  }) async {
    final book = MembershipBook._(store, ledgerUuid, now);
    final saved = await store.load();
    book._root = saved.root;
    for (final json in saved.ops) {
      final op = MemberOp.parse(json);
      book._ops[op.opId] = op;
    }
    book._evaluate();
    return book;
  }

  final MembershipStore _store;
  final String ledgerUuid;
  final DateTime Function() _now;

  String? _root;
  final Map<String, MemberOp> _ops = {};
  DeviceRoster _roster = DeviceRoster.empty;
  Future<void> _tail = Future.value();

  /// 创建者的设备编号；信任从它开始，配对时由邀请方告知并就此固定。
  String? get root => _root;
  DeviceRoster get roster => _roster;

  /// 随 hello 一起发给对方。
  List<Map<String, dynamic>> export() =>
      [for (final op in _ops.values.toList()..sort(MemberOp.byTime)) op.raw];

  void _evaluate() {
    final root = _root;
    _roster = root == null ? DeviceRoster.empty : DeviceRoster.evaluate(root, _ops.values);
  }

  /// 首次进入设备直连：把本机登记为创建者。
  Future<void> createRoot(
    DeviceIdentity me, {
    required String name,
    required String memberUuid,
  }) =>
      _locked(() async {
        if (_root != null) throw StateError('这本账已经有设备名单');
        final op = await _signAdd(me, me.deviceId, me.publicKey, name, memberUuid);
        await _commit(root: me.deviceId, added: [op]);
      });

  /// 同意配对后把新设备加进来。
  Future<void> add(
    DeviceIdentity me, {
    required List<int> publicKey,
    required String name,
    required String memberUuid,
  }) =>
      _locked(() async {
        _requireActive(me);
        final device = deviceIdOf(publicKey);
        // 移除是永久的，同一把密钥不能再加回来；对方要重新生成设备身份。
        if (_roster.isRemoved(device) && _wasRemoved(device)) {
          throw const P2pException(P2pErrorCode.notMember, 'removed_device');
        }
        if (!_roster.isActive(device) && _roster.active.length >= maxActiveDevices) {
          throw const P2pException(P2pErrorCode.tooLarge, 'too_many_devices');
        }
        await _commit(added: [await _signAdd(me, device, publicKey, name, memberUuid)]);
      });

  /// 移除设备，永久有效。
  Future<void> remove(DeviceIdentity me, String deviceId) => _locked(() async {
        _requireActive(me);
        if (!_roster.isActive(deviceId)) return;
        await _commit(added: [
          MemberOp.parse(await me.sign(SignPurpose.member, {
            'op': 'remove',
            'ledger_uuid': ledgerUuid,
            'device': deviceId,
            'survivors': [
              for (final e in _roster.active)
                if (e.deviceId != deviceId) e.deviceId,
            ]..sort(),
            'by': me.deviceId,
            'ts': _nextTs(),
          })),
        ]);
      });

  /// 改本机的名字。
  Future<void> rename(DeviceIdentity me, String name) => _locked(() async {
        _requireActive(me);
        final self = _roster.entries[me.deviceId]!;
        await _commit(
            added: [await _signAdd(me, me.deviceId, me.publicKey, name, self.memberUuid)]);
      });

  /// 并入对方发来的名单；验签不过、来路不明的条目直接丢弃。返回名单是否有变化。
  Future<bool> merge(List<dynamic> remote) => _locked(() async {
        if (_root == null) return false;
        final added = await _verified(remote, _root!, _ops);
        if (added.isEmpty) return false;
        await _commit(added: added);
        return true;
      });

  /// 加入方收到邀请方的名单：核对本机和邀请方都在里面，然后固定信任起点。
  Future<void> bootstrap({
    required String root,
    required List<dynamic> remote,
    required String inviter,
    required DeviceIdentity me,
  }) =>
      _locked(() async {
        final replace = _root != root;
        final base = replace ? <String, MemberOp>{} : _ops;
        final added = await _verified(remote, root, base);
        final next = DeviceRoster.evaluate(root, [...base.values, ...added]);
        if (!next.isActive(inviter) || !next.isActive(me.deviceId)) {
          throw const P2pException(P2pErrorCode.badSignature, 'roster');
        }
        await _commit(root: root, added: added, replace: replace);
      });

  /// 丢掉不合格的条目，返回可以入库的新条目。
  Future<List<MemberOp>> _verified(
    List<dynamic> remote,
    String root,
    Map<String, MemberOp> known,
  ) async {
    final latestTs = _now().add(maxOpFuture).millisecondsSinceEpoch;
    final fresh = <String, MemberOp>{};
    for (final json in remote.take(maxMemberOps)) {
      final MemberOp op;
      try {
        op = MemberOp.parse(json);
      } on FormatException {
        continue;
      }
      if (op.ledgerUuid != ledgerUuid || op.ts > latestTs || known.containsKey(op.opId)) continue;
      fresh[op.opId] = op;
    }
    if (fresh.isEmpty) return const [];
    // 公钥由设备编号自证，从哪条操作里取都一样。
    final keys = {
      for (final op in [...known.values, ...fresh.values])
        if (op.isAdd) op.device: op.publicKey!,
    };
    final checked = <MemberOp>[];
    for (final op in fresh.values) {
      final key = keys[op.by];
      if (key != null && await verifySigned(SignPurpose.member, op.raw, publicKey: key)) {
        checked.add(op);
      }
    }
    // 只收能连到创建者的，陌生人自签的一概不要，免得名单被塞满。
    final adds = [...known.values, ...checked].where((op) => op.isAdd).toList();
    final connected = DeviceRoster._trusted(root, adds, const {});
    final accepted = [for (final op in checked) if (connected.contains(op.by)) op]
      ..sort(MemberOp.byTime);
    return accepted.take(maxMemberOps - known.length).toList();
  }

  bool _wasRemoved(String device) => _ops.values.any((op) => !op.isAdd && op.device == device);

  void _requireActive(DeviceIdentity me) {
    if (!_roster.isActive(me.deviceId)) throw const P2pException(P2pErrorCode.notMember);
  }

  Future<MemberOp> _signAdd(
    DeviceIdentity me,
    String device,
    List<int> publicKey,
    String name,
    String memberUuid,
  ) async =>
      MemberOp.parse(await me.sign(SignPurpose.member, {
        'op': 'add',
        'ledger_uuid': ledgerUuid,
        'device': device,
        'pubkey': b64Encode(publicKey),
        'member_uuid': memberUuid,
        'name': cleanDeviceName(name),
        'by': me.deviceId,
        'ts': _nextTs(),
      }));

  /// 比已知的都晚：本机时钟偏慢时，也不会让后做的操作排到前面。
  int _nextTs() {
    var ts = _now().millisecondsSinceEpoch;
    for (final op in _ops.values) {
      if (op.ts >= ts) ts = op.ts + 1;
    }
    return ts;
  }

  Future<void> _commit({
    String? root,
    required List<MemberOp> added,
    bool replace = false,
  }) async {
    final nextRoot = root ?? _root!;
    final next = {if (!replace) ..._ops, for (final op in added) op.opId: op};
    if (next.length > maxMemberOps) {
      throw const P2pException(P2pErrorCode.tooLarge, 'member_ops');
    }
    final roster = DeviceRoster.evaluate(nextRoot, next.values);
    await _store.save(root: nextRoot, added: added, roster: roster, replace: replace);
    // 落库成功才改内存，两边不会不一致。
    _root = nextRoot;
    _ops
      ..clear()
      ..addAll(next);
    _roster = roster;
    notifyListeners();
  }

  /// 名单操作排队执行，避免两次修改基于同一份旧名单。
  Future<T> _locked<T>(Future<T> Function() body) {
    final result = _tail.then((_) => body());
    _tail = result.then<void>((_) {}, onError: (_) {});
    return result;
  }
}

/// 设备名：去掉控制字符，截断到上限。
String cleanDeviceName(String name) {
  final cleaned = name.replaceAll(RegExp(r'[\u0000-\u001f\u007f-\u009f\u2028\u2029]'), ' ').trim();
  if (cleaned.isEmpty) return '未命名设备';
  final out = StringBuffer();
  for (final rune in cleaned.runes) {
    final char = String.fromCharCode(rune);
    if (out.length + char.length > maxDeviceNameLength) break;
    out.write(char);
  }
  return out.toString();
}
