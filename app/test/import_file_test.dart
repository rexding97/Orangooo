import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chengtuan_ledger/ai/agent_actions.dart';
import 'package:chengtuan_ledger/ai/assistant_api.dart';
import 'package:chengtuan_ledger/ai/import/import_file.dart';
import 'package:chengtuan_ledger/ai/import/import_workspace.dart';
import 'package:chengtuan_ledger/data/database/app_database.dart';
import 'package:chengtuan_ledger/data/database/tables.dart';
import 'package:chengtuan_ledger/data/media/media_store.dart';
import 'package:chengtuan_ledger/data/repositories/attachment_repository.dart';
import 'package:chengtuan_ledger/data/repositories/bill_repository.dart';
import 'package:chengtuan_ledger/data/repositories/refund_repository.dart';
import 'package:chengtuan_ledger/data/repositories/tag_repository.dart';
import 'package:chengtuan_ledger/data/seed/seed_data.dart';

/// 造一个最小的旧版 .xls：一张表，含文字、日期、小数、整数。
Uint8List _xls() {
  final book = BytesBuilder();
  void record(int id, List<int> body) => book
    ..add([id & 255, id >> 8, body.length & 255, body.length >> 8])
    ..add(body);
  List<int> u16(int v) => [v & 255, v >> 8 & 255];
  List<int> u32(int v) => [...u16(v & 0xffff), ...u16(v >> 16)];
  List<int> f64(double v) => (ByteData(8)..setFloat64(0, v, Endian.little)).buffer.asUint8List();
  List<int> wide(String s) => [for (final c in s.codeUnits) ...u16(c)];
  final bof = [...u16(0x600), ...u16(5), ...List.filled(12, 0)];
  record(0x809, bof);
  record(0xe0, [...u16(0), ...u16(0), ...List.filled(16, 0)]);
  record(0xe0, [...u16(0), ...u16(22), ...List.filled(16, 0)]);
  final sheetName = wide('账单');
  final boundAt = book.length + 4;
  record(0x85, [...u32(0), 0, 0, 2, 1, ...sheetName]);
  // 第二个字符串断在两条记录中间，后半段换成单字节编码。
  record(0xfc, [...u32(3), ...u32(3), ...u16(2), 1, ...wide('时间'), ...u16(4), 1, ...wide('咖啡')]);
  record(0x3c, [0, 0x41, 0x42, ...u16(2), 1, ...wide('金额')]);
  record(0xa, []);
  final sheetAt = book.length;
  record(0x809, bof);
  record(0xfd, [...u16(0), ...u16(0), ...u16(0), ...u32(0)]);
  record(0xfd, [...u16(0), ...u16(2), ...u16(0), ...u32(2)]);
  record(0x203, [...u16(1), ...u16(0), ...u16(1), ...f64(46359.5)]);
  record(0xfd, [...u16(1), ...u16(1), ...u16(0), ...u32(1)]);
  record(0x27e, [...u16(1), ...u16(2), ...u16(0), ...u32((1990 << 2) | 3)]);
  record(0xbd, [...u16(2), ...u16(1), ...u16(0), ...u32((7 << 2) | 2), ...u16(0), ...u32((8 << 2) | 2), ...u16(2)]);
  record(0xa, []);
  final data = Uint8List(5120)..setAll(0, book.toBytes());
  data.setAll(boundAt, u32(sheetAt));

  const none = 0xffffffff;
  const end = 0xfffffffe;
  final file = BytesBuilder();
  file.add([
    0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1, ...List.filled(16, 0), //
    ...u16(0x3e), ...u16(3), ...u16(0xfffe), ...u16(9), ...u16(6), ...List.filled(6, 0),
    ...u32(0), ...u32(1), ...u32(1), ...u32(0), ...u32(4096), ...u32(end), ...u32(0), ...u32(end), ...u32(0),
    ...u32(0), for (var i = 0; i < 108; i++) ...u32(none),
  ]);
  // 扇区：0 分配表，1 目录，2–11 内容。
  file.add([
    ...u32(0xfffffffd), ...u32(end), for (var i = 3; i <= 11; i++) ...u32(i), ...u32(end),
    for (var i = 12; i < 128; i++) ...u32(none),
  ]);
  List<int> entry(String name, int type, int start, int size) => [
    ...wide(name), ...List.filled(64 - name.length * 2, 0), ...u16(name.length * 2 + 2), type, 1,
    ...u32(none), ...u32(none), ...u32(none), ...List.filled(36, 0), ...u32(start), ...u32(size), ...u32(0),
  ];
  file
    ..add(entry('Root Entry', 5, end, 0))
    ..add(entry('Workbook', 2, 2, data.length))
    ..add(List.filled(256, 0))
    ..add(data);
  return file.toBytes();
}

List<int> _xlsx() {
  final a = Archive();
  void add(String name, String xml) => a.addFile(ArchiveFile.string(name, xml));
  add('xl/workbook.xml', '<workbook xmlns:r="r"><sheets><sheet name="流水" r:id="rId1"/></sheets></workbook>');
  add('xl/_rels/workbook.xml.rels', '<Relationships><Relationship Id="rId1" Target="worksheets/sheet1.xml"/></Relationships>');
  add('xl/sharedStrings.xml', '<sst><si><t>时间</t></si><si><r><t>金</t></r><r><t>额</t></r><rPh><t>jin</t></rPh></si></sst>');
  add('xl/styles.xml', '<styleSheet><numFmts><numFmt numFmtId="170" formatCode="yyyy\\-mm\\-dd hh:mm"/></numFmts><cellXfs><xf numFmtId="0"/><xf numFmtId="170"/></cellXfs></styleSheet>');
  add('xl/worksheets/sheet1.xml', '<worksheet><sheetData><row><c r="A1" t="s"><v>0</v></c><c r="C1" t="s"><v>1</v></c></row>'
      '<row><c r="A2" s="1"><v>46359.5</v></c><c r="B2" t="inlineStr"><is><t>午饭</t></is></c><c r="C2"><v>19.9</v></c></row></sheetData></worksheet>');
  return ZipEncoder().encode(a);
}

const _wechat = '''
微信支付账单明细,,,,,,,,
起始时间：[2026-11-01 00:00:00],,,,,,,,
交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注
2026-11-09 12:00:00,商户消费-退款,示例咖啡,"生椰拿铁",收入,¥5.00,零钱,已全额退款,1	,"1	","/"
2026-11-08 12:00:00,商户消费,示例咖啡,"生椰拿铁",支出,¥19.90,零钱,已退款(￥5.00),2	,"2	","/"
2026-11-07 12:00:00,商户消费,橙子火锅,"套餐, 双人",支出,"¥1,238.00",零钱,支付成功,3	,"3	","少辣"
2026-11-06 12:00:00,零钱提现,招商银行,"/",/,¥500.00,招商银行,提现已到账,4	,"/","服务费¥0.50"
2026-11-05 12:00:00,微信红包,小橙,"/",收入,¥66.00,/,已存入零钱,5	,"/","/"
''';

const _alipay = '''
支付宝账户：t***@example.com
交易时间,交易分类,交易对方,对方账号,商品说明,收/支,金额,收/付款方式,交易状态,交易订单号,商家订单号,备注,
2026-11-22 10:00:00,退款,示例服装店,s,退款-外套,不计收支,53.41,花呗,退款成功,2026001_1	,T1	,,
2026-11-20 20:11:03,服饰装扮,示例服装店,s,外套,支出,253.41,花呗&红包,交易成功,2026001	,T1	,,
2026-11-15 09:00:00,投资理财,余额宝,/,自动转入,不计收支,1000.00,账户余额,交易成功,2026002	,	,,
2026-11-10 08:20:00,日用百货,示例百货店,/,洗衣液,支出,59.90,花呗,交易关闭,2026003	,D2	,,
''';

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('import_file_'));
  tearDown(() => dir.deleteSync(recursive: true));

  Future<ImportFile> open(List<int> bytes, {String name = 'a', String? password, LegacyTextDecoder? legacy}) {
    final f = File('${dir.path}/f')..writeAsBytesSync(bytes);
    return openImportFile(f.path, name: name, password: password, decodeLegacy: legacy);
  }

  Matcher fails(String text) =>
      throwsA(isA<ImportFileException>().having((e) => e.message, 'message', contains(text)));

  test('旧版 Excel：文字、日期、压缩数字，字符串断在两条记录之间也读得对', () async {
    final t = (await open(_xls())).tables.single;
    expect(t.name, '账单');
    expect(t.rows, [
      ['时间', '', '金额'],
      ['2026-12-03 12:00:00', '咖啡AB', '19.9'],
      ['', '7', '8'],
    ]);
  });

  test('新版 Excel：共享字符串、日期格式、空单元格', () async {
    final t = (await open(_xlsx())).tables.single;
    expect(t.name, '流水');
    expect(t.rows, [
      ['时间', '', '金额'],
      ['2026-12-03 12:00:00', '午饭', '19.9'],
    ]);
  });

  test('CSV：引号里的逗号和换行、分号分隔、BOM、GBK、JSON、网页表格', () async {
    Future<List<List<String>>> rows(String s) async => (await open(utf8.encode(s))).tables.single.rows;
    expect(await rows('﻿a,b\n"x,1","y\n""2"""\n\n'), [['a', 'b'], ['x,1', 'y\n"2"']]);
    expect(await rows('a;b\n1,5;2,5\n3;4'), [['a', 'b'], ['1,5', '2,5'], ['3', '4']]);
    expect(await rows('{"data":{"list":[{"金额":1.5,"名":"咖啡"},{"金额":2}]}}'), [['金额', '名'], ['1.5', '咖啡'], ['2', '']]);
    expect(await rows('<html><table><tr><th>金额</th></tr><tr><td>1&amp;2<br>x</td></tr></table></html>'), [['金额'], ['1&2\nx']]);
    final gbk = await open([0xbd, 0xf0, 0xb6, 0xee], legacy: (_) async => '金额');
    expect(gbk.tables.single.rows, [['金额']]);
    await expectLater(open([0xbd, 0xf0]), fails('编码'));
    await expectLater(open(utf8.encode('%PDF-1.7')), fails('PDF'));
    // 图片不能当成 GBK 文字读，读出来是一篇乱码。
    for (final head in [
      [0xff, 0xd8, 0xff, 0xe0],
      [0x89, 0x50, 0x4e, 0x47],
      [...utf8.encode('RIFF'), 1, 2, 3, 4, ...utf8.encode('WEBP')],
      [0, 0, 0, 24, ...utf8.encode('ftypheic')],
    ]) {
      await expectLater(open([...head, 0xbd, 0xf0], legacy: (_) async => '乱码'), fails('图片'));
    }
    await expectLater(open([]), fails('空的'));
  });

  test('压缩包：里面的表格和图片都认；有密码要问，密码错了说清楚', () async {
    final a = Archive()
      ..addFile(ArchiveFile.string('导出/账单.csv', '时间,金额\n2026-12-03,5'))
      ..addFile(ArchiveFile.bytes('导出/图/1.jpg', [1, 2, 3]));
    final f = await open(ZipEncoder().encode(a));
    expect(f.tables.single.rows, hasLength(2));
    expect(f.images['1.jpg']!(), [1, 2, 3]);
    f.close();

    final locked = ZipEncoder(password: '123456').encode(a);
    final needs = throwsA(isA<ImportFileException>().having((e) => e.needPassword, 'needPassword', isTrue));
    await expectLater(open(locked), needs);
    await expectLater(open(locked, password: '000000'), needs);
    expect((await open(locked, password: '123456')).tables.single.rows.last, ['2026-12-03', '5']);
    await expectLater(open(ZipEncoder().encode(Archive()..addFile(ArchiveFile.string('a.pdf', 'x')))), fails('PDF'));
  });

  group('工作区', () {
    late AppDatabase db;
    late BillRepository repo;
    setUp(() async {
      db = AppDatabase(NativeDatabase.memory(), deviceId: 'd');
      repo = BillRepository(db);
      await seedIfNeeded(db, now: DateTime(2026, 12, 1));
    });
    tearDown(() => db.close());

    Future<ImportWorkspace> workspace(String csv) async {
      final w = ImportWorkspace(id: 'f1', file: await open(utf8.encode(csv), name: '账单.csv'), db: db);
      await w.open();
      return w;
    }

    test('微信账单：退款并到原来那笔，提现不计，合计对得上', () async {
      final w = await workspace(_wechat);
      expect(w.preset, '微信支付账单');
      final r = w.report;
      expect(r['will_import'], 3);
      expect(r['expense_total'], '1257.90');
      expect(r['income_total'], '66.00');
      expect(r['refund_total'], '5.00');
      expect(r.containsKey('rows_not_in_draft'), isFalse, reason: '表头和说明不算漏');
      final coffee = w.ready.firstWhere((b) => b.merchant == '示例咖啡');
      expect(coffee.refundCents, 500);
      expect(coffee.refundAt, DateTime(2026, 11, 9, 12));
      expect(coffee.row, 5);
      expect(w.ready.firstWhere((b) => b.merchant == '橙子火锅').title, '套餐, 双人');
    });

    test('支付宝账单：按订单号找到原来那笔退款，关闭的和转存不计', () async {
      final w = await workspace(_alipay);
      expect(w.preset, '支付宝账单');
      expect(w.ready.single.refundCents, 5341);
      expect(w.report['skipped'], {'退款，已经记在原来那笔上': 1, '不计收支（转存、还款、理财等）': 1, '交易关闭，没有付款': 1});
      expect((w.report['names_not_in_ledger']! as Map)['category'], {'服饰装扮': 1});
    });

    const yimu = '''
日期,收支类型,金额,类别,二级分类,账户,账本,退款,退款明细,优惠,备注,标签,报销账户,报销金额,报销明细,附件1
2026-11-05 20:10,支出,-200,服饰,衣服,花呗,我们的家,53.41,2026/11/08退款到花呗53.41（尺码不合适）,,外套,🎎约会🎎,,,,a.jpg
2026-11-07 18:00,支出,-0,购物,数码,花呗,我们的家,299,2026/11/09退款到花呗299,,耳机,,,,,
2026-11-08 18:00,支出,-86,餐饮,,花呗,我们的家,,,14,火锅,,公司,0,,
2026-11-09 18:00,支出,-800,差旅,,花呗,我们的家,,,,机票,,公司,800,2026/12/19到账800.0,
''';

    test('一木记账：金额是扣掉退款之后的，要加回去；报销有没有到账分得清', () async {
      final w = await workspace(yimu);
      expect(w.preset, '一木记账');
      expect([for (final b in w.ready) (b.amountCents, b.refundCents)], [(25341, 5341), (29900, 29900), (8600, 0), (80000, 0)]);
      expect(w.ready.first.refundAt, DateTime(2026, 11, 8));
      expect(w.ready.first.refundNote, '退款到花呗53.41（尺码不合适）');
      expect(w.ready[2].originalCents, 10000);
      expect(w.ready[2].reimburse, ReimburseStatus.pending);
      expect(w.ready[3].reimbursedCents, 80000);
      expect((w.report['names_not_in_ledger']! as Map)['tags'], {'约会': 1});
      expect(w.report.containsKey('problems'), isFalse);
    });

    test('有的行加回了退款、有的没加：拦下来不让预览', () async {
      final w = await workspace(yimu);
      final r = await w.run('draft[0].amount = 200;');
      final problem = ((r['report']! as Map)['problems'] as Map)['有退款的行处理得不一致'];
      expect(problem, allOf(contains('第 2 行直接用了'), contains('第 3 行把退款加了回去')));
      // 算反了正负号：-200 + 53.41。
      final wrong = (await w.run('draft[0].amount = 146.59;'))['report']! as Map;
      expect((wrong['amount_not_found_in_row'] as Map)['count'], 1);
      expect(w.ready.first.amountUnclear, isTrue);
      expect(((await w.run('draft[0].amount = 253.41;'))['report']! as Map).containsKey('amount_not_found_in_row'), isFalse);
    });

    test('报告说清问题：漏掉的行、写错的字段、没有的名称；程序出错草稿不变', () async {
      final w = await workspace('日期,金额,分类\n2026-12-01,¥12.5,餐饮/奶茶\n乱写,3,\n2026-12-03,8,火星\n合计,23.5,');
      expect(w.preset, isEmpty);
      final r = await w.run('''
        draft = objects(tables[0], 0).filter((o) => o["日期"] !== "合计").map((o) => ({
          row: o._row, time: parseTime(o["日期"]), type: "expense", amount: money(o["金额"]), category: o["分类"],
        }));
        print("好了", "电话 13812345678");
      ''');
      expect(r['printed'], '好了 电话 13812345678', reason: '遮挡在拼提示词时统一做');
      final report = r['report']! as Map;
      expect(report['will_import'], 2);
      expect((report['problems'] as Map).values.single, contains('第 3 行'));
      expect((report['rows_not_in_draft'] as Map)['count'], 2);
      expect(report['names_not_in_ledger'], {'category': {'火星': 1}});
      final bad = await w.run('draft = [];\nfoo.bar');
      expect(bad['error'], startsWith('第 2 行出错'), reason: '行号要对得上 AI 自己写的代码');
      expect(w.ready, hasLength(2));
      expect((await w.run('print(names.accounts.length > 0, typeof known)'))['printed'], 'true object');
    });

    test('重复的默认不勾，一笔只抵一次；用户勾过的，AI 再改也保留', () async {
      await repo.createBill(
        ledgerId: (await db.select(db.ledgers).get()).first.id,
        type: BillType.expense,
        amountCents: 1200,
        occurredAt: DateTime(2026, 12, 1, 9),
        note: '',
      );
      final w = await workspace('日期,金额\n2026-12-01,12\n2026-12-01,12\n2026-12-02,5');
      const code = 'draft = objects(tables[0], 0).map((o) => ({ row: o._row, time: o["日期"], type: "expense", amount: Number(o["金额"]) }));';
      await w.run(code);
      expect([for (final b in w.bills) b.selected], [false, true, true]);
      w.bills[2].pick(false);
      await w.run('$code draft.forEach((b) => { b.note = "改过"; });');
      expect([for (final b in w.bills) b.selected], [false, true, false]);
      await w.setCategory(w.bills[1], '餐饮/奶茶');
      await w.run('draft[0].note = "再改";');
      expect(w.bills[1].categoryPath, '餐饮/奶茶');
      expect([for (final b in w.bills) b.selected], [false, true, false]);
    });

    test('确认后入账：退款、报销、优惠、标签、图片都带上，整批可撤销', () async {
      final a = Archive()
        ..addFile(ArchiveFile.string('a.csv', '日期,金额\n2026-12-01 08:00,100\n2026-12-02,50'))
        ..addFile(ArchiveFile.bytes('1.png', File('assets/demo/demo_1.png').readAsBytesSync()));
      final w = ImportWorkspace(id: 'f1', file: await open(ZipEncoder().encode(a), name: 'a.zip'), db: db);
      await w.open();
      await w.run('''
        draft = objects(tables[0], 0).map((o) => ({
          row: o._row, time: o["日期"], type: "expense", amount: Number(o["金额"]), title: "午饭", category: "餐饮/正餐",
        }));
        Object.assign(draft[0], { refund: 20, original: 120, images: ["1.png", "没有.png"] });
        Object.assign(draft[1], { reimburse: "done" });
      ''');
      final store = MediaStore(Directory('${dir.path}/media'));
      final ex = AgentActionExecutor(
        db,
        fileOf: (id) => id == 'f1' ? w : null,
        saveImport: (f) => f.commit(mediaStore: store),
      );
      AgentAction act(Map<String, dynamic> args) =>
          AgentAction(id: 'a', name: 'import.preview', risk: 'L2', arguments: args);
      await expectLater(ex.prepare(act({'file': 'f9'})), throwsA(isA<AgentActionException>()));
      final prep = await ex.prepare(act({'file': 'f1'}));
      expect(prep.summary, '导入 2 笔账单');
      expect(prep.preview, contains('支出 ¥150.00（其中已退 ¥20.00）'));
      final done = await ex.execute(prep);
      final items = await repo.getBillList(start: DateTime(2026, 12), end: DateTime(2027));
      expect(items, hasLength(2));
      final first = items.firstWhere((i) => i.bill.amount == 10000);
      expect(first.refundedCents, 2000);
      expect(first.discountCents, 2000);
      expect(first.attachments, hasLength(1));
      expect(items.firstWhere((i) => i.bill.amount == 5000).reimbursedCents, 5000);
      await expectLater(ex.prepare(act({'file': 'f1'})), throwsA(isA<AgentActionException>()));
      expect(await ex.undo(jsonDecode(jsonEncode(done.undo)) as Map<String, dynamic>), '已撤销，删掉了这次导入的 2 笔');
      expect(await repo.getBillList(start: DateTime(2026, 12), end: DateTime(2027)), isEmpty);
    });

    /// 导入 [amounts] 这几笔（元），金额 100 的自带一笔退款和标签，200 的已报销。
    Future<(AgentActionExecutor, Map<String, dynamic>, Map<int, int>)> imported(List<int> amounts) async {
      final ledger = (await db.select(db.ledgers).get()).single.id;
      if ((await TagRepository(db).getTags()).isEmpty) {
        await TagRepository(db).createTag(ledgerId: ledger, name: '团子');
      }
      final w = await workspace('日期,金额\n${[for (final n in amounts) '2026-12-01,$n'].join('\n')}\n');
      await w.run('''
        draft = objects(tables[0], 0).map((o) => {
          const bill = { row: o._row, time: o["日期"], type: "expense", amount: Number(o["金额"]) };
          if (bill.amount === 100) Object.assign(bill, { refund: 20, tags: ["团子"] });
          if (bill.amount === 200) bill.reimburse = "done";
          return bill;
        });
      ''');
      final ex = AgentActionExecutor(db, fileOf: (_) => w, saveImport: (f) => f.commit());
      final done = await ex.execute(
        await ex.prepare(AgentAction(id: 'a', name: 'import.preview', risk: 'L2', arguments: {'file': 'f1'})),
      );
      final ids = {for (final b in await repo.getBills()) b.amount ~/ 100: b.id};
      return (ex, jsonDecode(jsonEncode(done.undo)) as Map<String, dynamic>, ids);
    }

    Future<List<int>> left() async => [for (final b in await repo.getBills()) b.amount ~/ 100]..sort();

    test('撤销导入：后来改过账单、退款、图片、标签的留下，导入时自带的不算', () async {
      final (ex, undo, ids) = await imported([100, 200, 300, 400, 500, 600, 700, 800, 900]);
      final refunds = RefundRepository(db);
      final at = DateTime(2026, 12, 2);
      await repo.updateTexts(ids[300]!, note: '橙子改的');
      await refunds.addRefund(billId: ids[400]!, amountCents: 100, occurredAt: at);
      await repo.batchAddTags([ids[500]!], [(await TagRepository(db).getTags()).single.id]);
      await AttachmentRepository(db).addAttachments(
        ownerType: AttachmentOwnerType.bill,
        ownerId: ids[600]!,
        items: [NewAttachment(sha256: 'x', originalPath: 'o', thumbPath: 't')],
      );
      // 加了又删掉的退款也算动过。
      await refunds.softDeleteRefund(await refunds.addRefund(billId: ids[700]!, amountCents: 100, occurredAt: at));
      await repo.softDeleteBill(ids[800]!);
      expect(await ex.undo(undo), '已撤销，删掉了这次导入的 3 笔，5 笔后来改过，没有动');
      expect(await left(), [300, 400, 500, 600, 700]);
    });

    test('撤销导入：自带退款改过或删掉的留下；删掉整个标签不算改账单', () async {
      final (ex, undo, ids) = await imported([100, 300]);
      final refunds = RefundRepository(db);
      await refunds.softDeleteRefund((await refunds.getRefunds(ids[100]!)).single.id);
      expect(await ex.undo(undo), '已撤销，删掉了这次导入的 1 笔，1 笔后来改过，没有动');
      expect(await left(), [100]);

      await repo.batchDeleteBills([for (final b in await repo.getBills()) b.id]);
      final (again, second, _) = await imported([100]);
      await TagRepository(db).deleteTag((await TagRepository(db).getTags()).single.id);
      expect(await again.undo(second), '已撤销，删掉了这次导入的 1 笔');
    });

    test('撤销导入：编号和退款撞上的物品、存钱目标图片不算', () async {
      final (ex, undo, ids) = await imported([100, 300]);
      final refund = (await RefundRepository(db).getRefunds(ids[100]!)).single.id;
      for (final type in [AttachmentOwnerType.item, AttachmentOwnerType.savingsGoal]) {
        await AttachmentRepository(db).addAttachments(
          ownerType: type,
          ownerId: refund,
          items: [NewAttachment(sha256: type.name, originalPath: 'o', thumbPath: 't')],
        );
      }
      expect(await ex.undo(undo), '已撤销，删掉了这次导入的 2 笔');
    });

    test('撤销导入：全都改过就没有撤销', () async {
      final (ex, undo, ids) = await imported([300]);
      await repo.updateTexts(ids[300]!, note: '团子改的');
      await expectLater(ex.undo(undo), throwsA(isA<AgentActionException>()));
      expect(await left(), [300]);
    });

    test('撤销导入：旧版记录只删一看就没动过的', () async {
      final (ex, undo, ids) = await imported([100, 200, 300, 400]);
      undo.remove('marks');
      await repo.updateTexts(ids[300]!, note: '橙子改的');
      final text = await ex.undo(undo);
      expect(text, startsWith('已撤销，删掉了这次导入的 1 笔，3 笔'));
      expect(await left(), [100, 200, 300]);
    });
  });
}
