import 'dart:io';

import 'package:einkreader/db/app_database.dart';
import 'package:einkreader/models.dart';
import 'package:einkreader/services/opml_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:xml/xml.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    tmp = Directory.systemTemp.createTempSync('einkreader_opml');
    AppDatabase.instance.debugDatabasePath = p.join(tmp.path, 'test.db');
    await AppDatabase.instance.debugReset();
  });

  tearDown(() async {
    await AppDatabase.instance.debugReset();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  test('export nests folders, includes only RSS and escapes XML', () async {
    final db = AppDatabase.instance;
    final news = await db.insertFolder('News & Views');
    await db.insertFolder('Empty');
    await db.insertSource(Source(
        type: SourceType.rss,
        title: 'A & B',
        url: 'https://a.example/feed?x=1&y=2',
        folderId: news.id,
        createdAt: 1));
    await db.insertSource(Source(
        type: SourceType.rss,
        title: 'Top <Feed>',
        url: 'https://top.example/feed',
        createdAt: 2));
    await db.insertSource(Source(
        type: SourceType.twitterBookmarks,
        title: 'Twitter person',
        url: 'someone',
        createdAt: 3));

    final file = await OpmlService().createExport(outputDir: tmp);
    expect(file, isNotNull);
    final xml = file!.readAsStringSync();

    expect(xml, contains('<opml version="2.0">'));
    expect(xml, contains('text="News &amp; Views"'));
    expect(xml, contains('xmlUrl="https://a.example/feed?x=1&amp;y=2"'));
    // `>` need not be escaped in XML text; XmlBuilder leaves it literal.
    expect(xml, contains('text="Top &lt;Feed>"'));
    expect(xml, contains('https://top.example/feed'));
    expect(xml, isNot(contains('someone')));
    expect(xml, isNot(contains('Twitter person')));

    final document = XmlDocument.parse(xml);
    final outlines = document.rootElement
        .findElements('body')
        .single
        .childElements
        .where((element) => element.name.local == 'outline')
        .toList();
    expect(outlines.map((element) => element.getAttribute('text')),
        ['News & Views', 'Top <Feed>'],
        reason: 'folders come first, then top-level feeds');
    final folder = outlines.first.childElements.single;
    expect(folder.getAttribute('type'), 'rss');
    expect(folder.getAttribute('xmlUrl'), 'https://a.example/feed?x=1&y=2');
    expect(xml, isNot(contains('Empty')),
        reason: 'a folder without RSS feeds is not exported');
  });

  test('export then import round-trips quotes, ampersands and angle brackets',
      () async {
    const title = 'He said "hi" & <ok>';
    const url = 'https://quotes.example/feed?a=1&b="two"<3';
    await AppDatabase.instance.insertSource(Source(
        type: SourceType.rss, title: title, url: url, createdAt: 1));

    final file = await OpmlService().createExport(outputDir: tmp);
    final xml = file!.readAsStringSync();

    // Import into a fresh database.
    AppDatabase.instance.debugDatabasePath = p.join(tmp.path, 'fresh.db');
    await AppDatabase.instance.debugReset();
    final result = await OpmlService().importXml(xml);

    expect(result.added, hasLength(1));
    expect(result.added.single.title, title);
    expect(result.added.single.url, url);
  });

  test('export returns null when there are no RSS feeds', () async {
    final db = AppDatabase.instance;
    await db.insertFolder('Empty');
    await db.insertSource(Source(
        type: SourceType.nostrNotes,
        title: 'Nostr',
        url: 'npub1x',
        createdAt: 1));

    final file = await OpmlService().createExport(outputDir: tmp);
    expect(file, isNull);
  });

  test('import recreates nested folders and keeps top-level feeds', () async {
    const xml = '''<?xml version="1.0" encoding="UTF-8"?>
<opml version="2.0"><head><title>x</title></head><body>
  <outline text="Tech">
    <outline text="Alpha" type="rss" xmlUrl="https://alpha.example/feed"/>
    <outline text="Beta" title="Beta Blog" type="rss"
             xmlUrl="https://beta.example/feed"/>
  </outline>
  <outline text="Top" type="rss" xmlUrl="https://top.example/feed"/>
</body></opml>''';

    final result = await OpmlService().importXml(xml);
    expect(result.added, hasLength(3));
    expect(result.skipped, 0);

    final sources = await AppDatabase.instance.getSources();
    final folders = await AppDatabase.instance.getFolders();
    final tech = folders.firstWhere((f) => f.title == 'Tech');
    final alpha =
        sources.firstWhere((s) => s.url == 'https://alpha.example/feed');
    final beta =
        sources.firstWhere((s) => s.url == 'https://beta.example/feed');
    final top = sources.firstWhere((s) => s.url == 'https://top.example/feed');

    expect(alpha.title, 'Alpha');
    expect(alpha.folderId, tech.id);
    expect(beta.title, 'Beta Blog');
    expect(beta.folderId, tech.id);
    expect(top.folderId, isNull);
  });

  test('import reuses an existing folder with the same name', () async {
    await AppDatabase.instance.insertFolder('Tech');
    const xml = '''<opml version="2.0"><body>
    <outline text="Tech">
      <outline text="A" xmlUrl="https://a.example/feed"/>
    </outline>
  </body></opml>''';

    await OpmlService().importXml(xml);
    expect(
        (await AppDatabase.instance.getFolders())
            .where((f) => f.title.toLowerCase() == 'tech'),
        hasLength(1));
  });

  test('import skips existing and repeated URLs and reports counts', () async {
    await AppDatabase.instance.insertSource(Source(
        type: SourceType.rss,
        title: 'Existing',
        url: 'https://old.example/feed',
        createdAt: 1));
    const xml = '''<opml version="2.0"><body>
    <outline text="Old" xmlUrl="https://old.example/feed"/>
    <outline text="New" xmlUrl="https://new.example/feed"/>
    <outline text="New again" xmlUrl="https://new.example/feed"/>
  </body></opml>''';

    final result = await OpmlService().importXml(xml);
    expect(result.added, hasLength(1));
    expect(result.skipped, 2);
    expect(await AppDatabase.instance.getSources(), hasLength(2));
  });

  test('import falls back title -> text -> host -> URL and decodes entities',
      () async {
    const xml = '''<opml version="2.0"><body>
    <outline title="A &amp; B" text="Text loses"
             xmlUrl="https://amp.example/feed?a=1&amp;b=2"/>
    <outline text="Text wins" xmlUrl="https://two.example/feed"/>
    <outline xmlUrl="https://three.example/feed"/>
    <outline xmlUrl="/not/a/url"/>
  </body></opml>''';

    final result = await OpmlService().importXml(xml);
    expect(result.added.map((s) => s.title), [
      'A & B',
      'Text wins',
      'three.example',
      '/not/a/url',
    ]);
    expect(result.added.first.url, 'https://amp.example/feed?a=1&b=2');
  });

  test('import uses the category attribute when there is no outline folder',
      () async {
    const xml = '''<opml version="2.0"><body>
    <outline text="Cat" category="/Tech/Web,/News"
             xmlUrl="https://cat.example/feed"/>
  </body></opml>''';

    await OpmlService().importXml(xml);
    final folder = (await AppDatabase.instance.getFolders()).single;
    expect(folder.title, 'Web');
  });

  test('import flattens deep folders and ignores empty folder names', () async {
    const xml = '''<opml version="2.0"><body>
    <outline text="Outer">
      <outline text="">
        <outline text="Inner">
          <outline text="Deep" xmlUrl="https://deep.example/feed"/>
        </outline>
      </outline>
    </outline>
  </body></opml>''';

    await OpmlService().importXml(xml);
    final folders = await AppDatabase.instance.getFolders();
    expect(folders.map((f) => f.title), ['Inner']);
    final source = (await AppDatabase.instance.getSources()).single;
    expect(source.folderId, folders.single.id);
  });

  test('import tolerates a leading BOM', () async {
    const xml = '\uFEFF<opml version="2.0"><body>'
        '<outline text="A" xmlUrl="https://a.example/feed"/>'
        '</body></opml>';
    final result = await OpmlService().importXml(xml);
    expect(result.added, hasLength(1));
  });

  test('import rejects non-OPML input without writing anything', () async {
    await expectLater(OpmlService().importXml('<html><body>hello</body></html>'),
        throwsFormatException);
    await expectLater(
        OpmlService().importXml('not xml at all'), throwsFormatException);
    expect(await AppDatabase.instance.getSources(), isEmpty);
    expect(await AppDatabase.instance.getFolders(), isEmpty);
  });

  test('import with no feeds creates nothing', () async {
    const xml = '<opml version="2.0"><body>'
        '<outline text="Empty folder"/></body></opml>';
    final result = await OpmlService().importXml(xml);
    expect(result.added, isEmpty);
    expect(result.skipped, 0);
    expect(await AppDatabase.instance.getFolders(), isEmpty);
  });
}
