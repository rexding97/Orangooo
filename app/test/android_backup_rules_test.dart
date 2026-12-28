import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xml/xml.dart';

/// 账本、图片和 AI 密钥不能跟着系统云备份离开手机；换机直传保留，设备私钥两边都不带。
void main() {
  const res = 'android/app/src/main/res';
  const all = {'root', 'file', 'database', 'sharedpref', 'external'};
  const secrets = {
    'handoff/',
    'mikanoo_p2p.xml',
    'FlutterSecureKeyStorage:mikanoo_p2p.xml',
    'FlutterSecureStorageConfiguration:mikanoo_p2p.xml',
    'p2p_service.xml',
  };
  XmlElement read(String path) => XmlDocument.parse(File('$res/$path').readAsStringSync()).rootElement;
  Set<String> whole(XmlElement e, String tag) => {
    for (final r in e.findElements(tag))
      if (r.getAttribute('path') == '.') r.getAttribute('domain')!,
  };
  Set<String> named(XmlElement e) => {
    for (final r in e.findElements('exclude'))
      if (r.getAttribute('path') != '.') r.getAttribute('path')!,
  };

  test('清单引用了两份规则', () {
    final app = XmlDocument.parse(File('android/app/src/main/AndroidManifest.xml').readAsStringSync())
        .rootElement.getElement('application')!;
    expect(app.getAttribute('android:fullBackupContent'), '@xml/backup_rules');
    expect(app.getAttribute('android:dataExtractionRules'), '@xml/data_extraction_rules');
  });

  test('Android 12 及以上：云备份全部排除，直传只排除私钥', () {
    final rules = read('xml/data_extraction_rules.xml');
    final cloud = rules.getElement('cloud-backup')!;
    expect(cloud.findElements('include'), isEmpty);
    expect(whole(cloud, 'exclude'), containsAll(all));
    expect(whole(cloud, 'exclude'), containsAll(['device_root', 'device_sharedpref']));
    final direct = rules.getElement('device-transfer')!;
    expect(whole(direct, 'exclude'), isEmpty);
    expect(named(direct), secrets);
  });

  test('Android 9 到 11 只允许直传；更早的全部排除', () {
    final v28 = read('xml-v28/backup_rules.xml');
    expect(whole(v28, 'include'), all);
    expect(
      {for (final r in v28.findElements('include')) r.getAttribute('requireFlags')},
      {'deviceToDeviceTransfer'},
    );
    expect(named(v28), secrets);
    final old = read('xml/backup_rules.xml');
    expect(old.findElements('include'), isEmpty);
    expect(whole(old, 'exclude'), all);
  });
}
