import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart' as hash;
import 'package:path/path.dart' as p;

import '../../ai/ai_preferences.dart';
import '../../sync/sync_engine.dart';
import '../../sync/versions/record_schema.dart';
import '../backup/ledger_backup.dart';
import '../database/app_database.dart';
import '../media/media_store.dart';
import 'backup_crypto.dart';
import 'webdav_client.dart';

class CloudBackupException implements Exception {
  const CloudBackupException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 这本账的备份进度，存在账本自己的目录里；丢了也没关系，下次会对着网盘重新核对。
class CloudBackupState {
  CloudBackupState(this._file);

  final File _file;

  /// 这本账开没开自动备份，什么时候开的。
  bool enabled = false;
  DateTime? enabledAt;

  /// 账单数据最近一次传成功的时间。
  DateTime? lastOk;
  DateTime? lastTry;
  String lastError = '';

  /// 上次传上去的账单数据的指纹，没变就不重复传。
  String lastHash = '';
  int images = 0;

  /// 还没传上去的图片数（没连 Wi-Fi，或者中途断了）。
  int pending = 0;

  /// 手机上没有原图（或分类图标）、也没要到的张数。
  int thumbOnly = 0;
  final Set<String> uploaded = {};

  /// 上面这些记的是哪个网盘位置、哪个恢复码；换了就都不算数。
  String target = '';

  /// 上次对着网盘核对图片都在不在的时间。
  DateTime? checkedAt;

  /// 忘掉「已经传过什么」，下次对着网盘重新核对。
  void forgetUploaded() {
    lastHash = '';
    uploaded.clear();
    checkedAt = null;
  }

  static File fileOf(MediaStore store) => File(p.join(store.rootDir.path, 'cloud_backup.json'));

  static CloudBackupState load(MediaStore store) {
    final state = CloudBackupState(fileOf(store));
    try {
      final j = jsonDecode(state._file.readAsStringSync()) as Map<String, dynamic>;
      DateTime? time(Object? v) => v is String ? DateTime.tryParse(v) : null;
      state
        ..enabled = j['enabled'] == true
        ..enabledAt = time(j['enabled_at'])
        ..lastOk = time(j['last_ok'])
        ..lastTry = time(j['last_try'])
        ..lastError = '${j['last_error'] ?? ''}'
        ..lastHash = '${j['last_hash'] ?? ''}'
        ..images = j['images'] as int? ?? 0
        ..pending = j['pending'] as int? ?? 0
        ..thumbOnly = j['thumb_only'] as int? ?? 0
        ..target = '${j['target'] ?? ''}'
        ..checkedAt = time(j['checked_at'])
        ..uploaded.addAll([for (final n in j['uploaded'] as List? ?? const []) '$n']);
    } catch (_) {}
    return state;
  }

  void save() => _file.writeAsStringSync(
    jsonEncode({
      'enabled': enabled,
      'enabled_at': enabledAt?.toIso8601String(),
      'last_ok': lastOk?.toIso8601String(),
      'last_try': lastTry?.toIso8601String(),
      'last_error': lastError,
      'last_hash': lastHash,
      'images': images,
      'pending': pending,
      'thumb_only': thumbOnly,
      'target': target,
      'checked_at': checkedAt?.toIso8601String(),
      'uploaded': uploaded.toList(),
    }),
    flush: true,
  );
}

/// 网盘上的一本账。
class CloudLedger {
  const CloudLedger({
    required this.uuid,
    required this.name,
    required this.backedUpAt,
    required this.bills,
    required this.images,
  });

  final String uuid;
  final String name;
  final DateTime backedUpAt;
  final int bills;
  final int images;
}

/// 备份或恢复做到哪一步了。
enum CloudStage { data, thumbs, originals, finishing }

class CloudProgress {
  const CloudProgress(this.stage, {this.done = 0, this.total = 0, this.before = 0, this.all = 0});

  final CloudStage stage;

  /// 这一步里做完了几个、一共几个。
  final int done;
  final int total;

  /// 前面几步已经做完的个数、所有步骤加起来的个数，用来算整体进度。
  final int before;
  final int all;

  /// 整体做了多少（0 到 1）；还说不准时为空。
  double? get fraction => switch (stage) {
    CloudStage.data => null,
    CloudStage.finishing => 1,
    _ => all <= 0 ? null : ((before + done) / all).clamp(0.0, 1.0),
  };

  /// 给用户看的一句话；[verb] 是「备份」或「下载」。
  String label(String verb) => switch (stage) {
    CloudStage.data => '正在$verb账单数据…',
    CloudStage.thumbs => '正在$verb缩略图 $done / $total',
    CloudStage.originals => '正在$verb原图 $done / $total',
    CloudStage.finishing => '正在收尾…',
  };
}

/// 已经传过的文件一晃就过，进度变得太快；隔一会儿才往外报一次，换步骤和做完时一定报。
void Function(CloudProgress) throttledProgress(void Function(CloudProgress) report) {
  final watch = Stopwatch()..start();
  CloudStage? last;
  return (p) {
    if (p.stage == last && p.done != p.total && watch.elapsedMilliseconds < 100) return;
    last = p.stage;
    watch.reset();
    report(p);
  };
}

class CloudImagesResult {
  int restored = 0;

  /// 网盘上没有原图（备份时那部手机也只有缩略图）。
  int missing = 0;
  int damaged = 0;
}

/// 加密备份到 WebDAV 网盘。
///
/// 网盘上的样子（都在用户填的地址下面的 `orangooo-backup/` 里，内容全部加密）：
/// - `key.check`：用来验证恢复码对不对。
/// - `ledgers/<账本编号>/snapshots/<时间>.ogb`：账单数据，每次一个文件。
/// - `ledgers/<账本编号>/info.ogb`：账本名字和笔数，恢复时列出来给人选。
/// - `blobs/<o|t|i>/<前两位>/<名字>.ogb`：原图、缩略图、图标，所有账本共用，只传一次。
class CloudBackup {
  CloudBackup({required this.dav, required this.key});

  final WebDavClient dav;
  final BackupKey key;

  static const root = 'orangooo-backup';
  static const keepDays = 7;

  /// 核对恢复码。网盘上还没有备份时，[create] 为真就开一个新的，并返回 true。
  Future<bool> checkKey({bool create = true}) async {
    final check = await dav.get('$root/key.check');
    if (check != null) {
      await key.open(check, 'check');
      return false;
    } else if (create) {
      await dav.ensureDir(root);
      await dav.put('$root/key.check', await key.seal(utf8.encode('orangooo'), 'check'));
      return true;
    } else {
      throw const CloudBackupException('这个网盘位置上没有橙团记账的备份');
    }
  }

  // ---------------------------------------------------------------------------
  // 备份
  // ---------------------------------------------------------------------------

  /// 备份一本账。账单数据先传；[withImages] 为假时图片留到下次（没连 Wi-Fi）。
  /// 手机上没有的原图用 [fetchOriginal] 临时取一份，用完由这里删掉。
  Future<CloudBackupState> backup({
    required AppDatabase db,
    required MediaStore mediaStore,
    bool withImages = true,
    Future<File?> Function(String sha256)? fetchOriginal,
    void Function(CloudProgress progress)? onProgress,
    DateTime? now,
    String? who,
  }) async {
    final state = CloudBackupState.load(mediaStore)
      ..lastTry = now ?? DateTime.now()
      ..save();
    try {
      onProgress?.call(const CloudProgress(CloudStage.data));
      final fresh = await checkKey();
      final target = key.name('target', dav.base);
      final today = now ?? DateTime.now();
      // 换了网盘或恢复码、网盘上的备份被清空了，或者很久没核对过：
      // 不能再信「已经传过」的记录，否则显示成功、网盘上却是空的。
      if (fresh || state.target != target) state.forgetUploaded();
      if (withImages &&
          (state.checkedAt == null || today.difference(state.checkedAt!) > const Duration(days: 30))) {
        state
          ..uploaded.clear()
          ..checkedAt = today;
      }
      state
        ..target = target
        ..save();
      final ledger = await (db.select(db.ledgers)
            ..where((l) => l.deletedAt.isNull())
            ..limit(1))
          .getSingle();
      final dir = '$root/ledgers/${ledger.uuid}';
      final records = [
        for (final r in RecordSchema.dropDangling(
          await SyncEngine(db: db, mediaStore: mediaStore).exportAllRecords(),
        ))
          // 各手机的备份情况不算账本内容：每次备份完都会变，算进去就天天都要重传。
          if (!(r.table == 'ai_memories' && r.data['kind'] == AiPreferencesRepository.backupKind))
            r.toJson(),
      ];
      final digest = hash.sha256.convert(utf8.encode(jsonEncode(records))).toString();
      final at = (now ?? DateTime.now()).toUtc();
      final kept = await dav.list('$dir/snapshots') ?? const <String>[];
      if (digest != state.lastHash || !kept.any(_snapshot.hasMatch)) {
        await dav.ensureDir('$dir/snapshots');
        final manifest = jsonEncode({
          'format': LedgerBackupService.format,
          'version': LedgerBackupService.version,
          'exported_at': at.toIso8601String(),
          'ledger_name': ledger.name,
          'include_images': false,
          'records': records,
        });
        await dav.putSafely(
          '$dir/snapshots/${snapshotName(at)}',
          await key.seal(gzip.encode(utf8.encode(manifest)), 'snapshot'),
        );
        state
          ..lastHash = digest
          ..save();
      }

      final images = await LedgerBackupService(db: db, mediaStore: mediaStore).images();
      final shards = <String, Map<String, int?>>{};
      var pending = 0;
      var thumbOnly = 0;
      var sinceSave = 0;

      /// 传一个文件；返回它现在在不在网盘上。
      Future<bool> upload(
        String kind,
        String sha,
        Future<File?> Function() onPhone, [
        Future<File?> Function()? orElse,
      ]) async {
        Future<File?> source() async => await onPhone() ?? await orElse?.call();
        final name = key.name(kind, sha);
        if (state.uploaded.contains('$kind$name')) return true;
        if (!withImages) return false;
        final shard = '$root/blobs/$kind/${name.substring(0, 2)}';
        var have = shards[shard];
        if (have == null) {
          final listed = await dav.sizes(shard);
          if (listed == null) await dav.ensureDir(shard);
          have = shards[shard] = {...?listed};
        }
        final there = have.containsKey('$name.ogb');
        final file = there ? await onPhone() : await source();
        // 传到一半断了，有的网盘会留下半个文件：大小对不上就重传。
        final size = have['$name.ogb'];
        final whole =
            there && (file == null || size == null || size == await file.length() + BackupKey.overhead);
        if (!whole) {
          if (file == null) return false;
          await dav.put('$shard/$name.ogb', await key.seal(await file.readAsBytes(), 'blob'));
        }
        state.uploaded.add('$kind$name');
        if (++sinceSave >= 20) {
          sinceSave = 0;
          state.save();
        }
        return true;
      }

      Future<File?> local(File? f) async => f != null && await f.exists() ? f : null;

      // 缩略图小，先传完：就算原图还没传完，恢复出来也看得到图。
      final thumbs = [for (final image in images) if (image.thumb != null) image];
      final all = thumbs.length + images.length;
      void report(CloudStage stage, int done, int total, int before) => onProgress?.call(
        CloudProgress(stage, done: done, total: total, before: before, all: all),
      );
      for (final (i, image) in thumbs.indexed) {
        report(CloudStage.thumbs, i, thumbs.length, 0);
        await upload('t', image.sha, () => local(image.thumb));
      }
      for (final (i, image) in images.indexed) {
        report(CloudStage.originals, i, images.length, thumbs.length);
        if (image.isIcon) {
          if (!await upload('i', image.sha, () => local(image.file))) {
            withImages ? thumbOnly++ : pending++;
          }
          continue;
        }
        File? fetched;
        final ok = await upload(
          'o',
          image.sha,
          () => local(image.file),
          () async => fetched = await fetchOriginal?.call(image.sha),
        );
        try {
          await fetched?.delete();
        } catch (_) {}
        if (ok) continue;
        withImages ? thumbOnly++ : pending++;
      }
      report(CloudStage.originals, images.length, images.length, thumbs.length);
      onProgress?.call(const CloudProgress(CloudStage.finishing));

      final bills = records.where((r) => r['table'] == 'bills' && r['deleted_at'] == null).length;
      await dav.ensureDir(dir);
      await dav.put(
        '$dir/info.ogb',
        await key.seal(
          utf8.encode(
            jsonEncode({
              'name': ledger.name,
              'at': at.toIso8601String(),
              'bills': bills,
              'images': images.length,
            }),
          ),
          'info',
        ),
      );
      // 清理旧的账单数据文件；清不掉不算这次备份失败，下次再清。
      try {
        for (final old in expired(await dav.list('$dir/snapshots') ?? const [])) {
          await dav.delete('$dir/snapshots/$old');
        }
      } on WebDavException {
        // 留着旧文件没有坏处。
      }
      // 记进账本，共用这本账的其他手机也能看到；记不上（比如账本只读）不算备份失败。
      if (who != null) {
        try {
          await AiPreferencesRepository(db).saveBackupNote(
            who: who,
            on: true,
            at: now ?? DateTime.now(),
            images: images.length,
            pending: pending,
          );
        } catch (_) {}
      }
      return state
        ..lastOk = now ?? DateTime.now()
        ..lastError = ''
        ..images = images.length
        ..pending = pending
        ..thumbOnly = thumbOnly
        ..save();
    } catch (e) {
      state
        ..lastError = switch (e) {
          WebDavException() || CloudBackupException() || BackupCryptoException() => '$e',
          _ => '备份时出错，下次会再试',
        }
        ..save();
      rethrow;
    }
  }

  static String snapshotName(DateTime utc) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${utc.year}${two(utc.month)}${two(utc.day)}-${two(utc.hour)}${two(utc.minute)}${two(utc.second)}.ogb';
  }

  static final _snapshot = RegExp(r'^(\d{6})(\d{2})-\d{6}\.ogb$');

  /// 该删的旧备份：留最近 [keepDays] 天每天最后一份，再加每个月最后一份。别的文件不碰。
  static List<String> expired(List<String> names) {
    final ours = names.where(_snapshot.hasMatch).toList()..sort();
    final lastOfDay = <String, String>{};
    final lastOfMonth = <String, String>{};
    for (final n in ours) {
      final m = _snapshot.firstMatch(n)!;
      lastOfDay['${m[1]}${m[2]}'] = n;
      lastOfMonth[m[1]!] = n;
    }
    final days = lastOfDay.keys.toList()..sort();
    final keep = {
      ...lastOfMonth.values,
      for (final d in days.skip(days.length > keepDays ? days.length - keepDays : 0)) lastOfDay[d]!,
    };
    return ours.where((n) => !keep.contains(n)).toList();
  }

  // ---------------------------------------------------------------------------
  // 恢复
  // ---------------------------------------------------------------------------

  /// 网盘上备份着哪些账本，最近备份的在前。
  Future<List<CloudLedger>> ledgers() async {
    await checkKey(create: false);
    final out = <CloudLedger>[];
    for (final uuid in await dav.list('$root/ledgers') ?? const <String>[]) {
      final sealed = await dav.get('$root/ledgers/$uuid/info.ogb');
      if (sealed == null) continue;
      try {
        final j = jsonDecode(utf8.decode(await key.open(sealed, 'info'))) as Map<String, dynamic>;
        out.add(
          CloudLedger(
            uuid: uuid,
            name: '${j['name'] ?? ''}',
            backedUpAt: DateTime.parse('${j['at']}').toLocal(),
            bills: j['bills'] as int? ?? 0,
            images: j['images'] as int? ?? 0,
          ),
        );
      } on BackupCryptoException {
        rethrow;
      } catch (_) {}
    }
    return out..sort((a, b) => b.backedUpAt.compareTo(a.backedUpAt));
  }

  /// 一本账留着的备份，最新的在前。
  Future<List<String>> snapshots(String ledgerUuid) async => [
    ...(await dav.list('$root/ledgers/$ledgerUuid/snapshots') ?? const <String>[]).where(
      _snapshot.hasMatch,
    ),
  ].reversed.toList();

  /// 把一份备份取下来，存成和手动导出一样的文件（只有账单数据，图片另外补）。
  Future<void> downloadSnapshot(String ledgerUuid, String name, File target) async {
    final sealed = await dav.get('$root/ledgers/$ledgerUuid/snapshots/$name');
    if (sealed == null) throw const CloudBackupException('网盘上找不到这份备份');
    final manifest = gzip.decode(await key.open(sealed, 'snapshot'));
    final zip = ZipFileEncoder()..create(target.path);
    zip.addArchiveFile(ArchiveFile.bytes('backup.json', manifest));
    await zip.close();
  }

  /// 给恢复出来的账本补图片：先补缩略图，再补原图。已经有的跳过，断了可以接着来。
  Future<CloudImagesResult> restoreImages({
    required AppDatabase db,
    required MediaStore mediaStore,
    void Function(CloudProgress progress)? onProgress,
  }) async {
    final result = CloudImagesResult();
    final images = await LedgerBackupService(db: db, mediaStore: mediaStore).images();

    /// 取不到返回 false。
    Future<bool> fetch(String kind, String sha, File target, {bool verify = false}) async {
      if (await target.exists()) return true;
      final name = key.name(kind, sha);
      final sealed = await dav.get('$root/blobs/$kind/${name.substring(0, 2)}/$name.ogb');
      if (sealed == null) return false;
      final List<int> bytes;
      try {
        bytes = await key.open(sealed, 'blob');
      } on BackupCryptoException {
        result.damaged++;
        return true;
      }
      if (verify && hash.sha256.convert(bytes).toString() != sha) {
        result.damaged++;
        return true;
      }
      await target.parent.create(recursive: true);
      final part = File('${target.path}.part');
      await part.writeAsBytes(bytes, flush: true);
      await part.rename(target.path);
      result.restored++;
      return true;
    }

    final thumbs = [for (final image in images) if (image.thumb != null) image];
    final all = thumbs.length + images.length;
    void report(CloudStage stage, int done, int total, int before) => onProgress?.call(
      CloudProgress(stage, done: done, total: total, before: before, all: all),
    );
    for (final (i, image) in thumbs.indexed) {
      report(CloudStage.thumbs, i, thumbs.length, 0);
      await fetch('t', image.sha, image.thumb!);
    }
    mediaStore.forgetVerifiedThumbs();
    for (final (i, image) in images.indexed) {
      report(CloudStage.originals, i, images.length, thumbs.length);
      final ok = image.isIcon
          ? await fetch('i', image.sha, image.file, verify: true)
          : await fetch('o', image.sha, image.file, verify: true);
      if (!ok) result.missing++;
    }
    report(CloudStage.originals, images.length, images.length, thumbs.length);
    return result;
  }
}
