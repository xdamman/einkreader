// An X Article with its pictures and code blocks where the author put them.
// Run:
//
//   flutter test test/screenshots/x_article_shot_test.dart \
//     --update-goldens --dart-define=screenshots=true
//
// Add --dart-define=post=<saved api.fxtwitter.com .json> to render a real
// article instead (its pictures are downloaded).
import 'dart:convert';
import 'dart:io';

import 'package:einkreader/db/app_database.dart';
import 'package:einkreader/models.dart';
import 'package:einkreader/screens/article_screen.dart';
import 'package:einkreader/services/archive_store.dart';
import 'package:einkreader/services/reading_settings.dart';
import 'package:einkreader/services/x_article_layout.dart';
import 'package:einkreader/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _enabled = bool.fromEnvironment('screenshots');
const _post = String.fromEnvironment('post');

/// A drawn picture, embedded as a PNG data URI.
String _picture(int w, int h, int seed) {
  final image = img.Image(width: w, height: h);
  img.fill(image, color: img.ColorRgb8(245, 245, 245));
  for (var x = 0; x < w; x += 24) {
    img.drawLine(image,
        x1: x, y1: 0, x2: x, y2: h, color: img.ColorRgb8(210, 210, 210));
  }
  for (var y = 0; y < h; y += 24) {
    img.drawLine(image,
        x1: 0, y1: y, x2: w, y2: y, color: img.ColorRgb8(210, 210, 210));
  }
  for (var i = 0; i < 9; i++) {
    final cx = (seed * 37 + i * 71) % w, cy = (seed * 53 + i * 47) % h;
    img.fillCircle(image,
        x: cx, y: cy, radius: 10 + (i * 7) % 22, color: img.ColorRgb8(60, 60, 60));
  }
  img.drawRect(image,
      x1: 0, y1: 0, x2: w - 1, y2: h - 1, color: img.ColorRgb8(0, 0, 0));
  return 'data:image/png;base64,${base64Encode(img.encodePng(image))}';
}

Map<String, dynamic> _syntheticArticle() {
  Map<String, dynamic> text(String type, String text) =>
      {'type': type, 'text': text};
  Map<String, dynamic> embed(int key) => {
        'type': 'atomic',
        'text': ' ',
        'entityRanges': [
          {'key': key, 'offset': 0, 'length': 1}
        ],
      };
  const para = 'Describe what it should feel like, then ask for all of it. '
      'The details are easier to settle once there is something to try.';
  return {
    'title': 'How I build small games',
    'media_entities': [
      {
        'media_id': '1',
        'media_info': {'original_img_url': _picture(600, 340, 1)}
      }
    ],
    'content': {
      'blocks': [
        text('unstyled', para),
        embed(0),
        text('header-two', '1. Ask for the whole build'),
        text('unstyled', para),
        embed(1),
        text('unstyled', para),
      ],
      'entityMap': {
        '0': {
          'type': 'MEDIA',
          'data': {
            'caption': 'The first version, after an evening.',
            'mediaItems': [
              {'mediaId': '1'}
            ]
          }
        },
        '1': {
          'type': 'MARKDOWN',
          'data': {
            'markdown': '```\nBuild a snowboarding game.\n'
                'It has to work on my phone.\n```'
          }
        },
      },
    },
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late int id;

  setUpAll(() async {
    if (!_enabled) return;
    if (_post.isNotEmpty) HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    final db = AppDatabase.instance;
    db.debugDatabasePath = p.join(
        Directory.systemTemp.createTempSync('einkreader_xarticle_shot').path,
        'test.db');
    ArchiveStore.instance.debugConfigure(
        basePath: Directory.systemTemp
            .createTempSync('einkreader_xarticle_arch')
            .path);
    await _loadFonts();
    final article = _post.isEmpty
        ? _syntheticArticle()
        : (jsonDecode(File(_post).readAsStringSync())
            as Map<String, dynamic>)['tweet']['article'] as Map<String, dynamic>;
    final markdown = articleLayoutMarkdown(article,
        postUrl: 'https://x.com/i/status/1')!;
    // What sync does: the pictures are stored on the device.
    final stored = await ArchiveStore.instance.localizeMarkdown(markdown,
        relDir: '2026/x', maxDimension: 1500);
    final source = await db.insertSource(Source(
        type: SourceType.twitterBookmarks,
        title: 'X bookmarks',
        url: 'https://x.com',
        createdAt: 0));
    await db.insertArticleIfNew(Article(
        sourceId: source.id!,
        guid: '1',
        title: article['title'] as String,
        contentMarkdown: stored,
        publishedAt: DateTime(2026, 12, 15).millisecondsSinceEpoch,
        createdAt: DateTime(2026, 12, 15).millisecondsSinceEpoch,
        fetched: 1,
        read: 1));
    id = (await db.getArticles()).single.id!;
    expect(stored, contains(ArchiveStore.scheme));
    await ReadingSettings.instance
        .update(const ReadingPrefs(paginated: false, fontSize: 20));
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pumpAndSettle();
    }
  }

  Future<void> shoot(WidgetTester tester, String golden,
      {Finder? scrollTo, double alignment = 1.0}) async {
    tester.view.physicalSize = const Size(750, 1000) * 2.0;
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildEinkTheme(),
        home: ArticleScreen(articleId: id)));
    await settle(tester);
    if (scrollTo != null) {
      await tester.scrollUntilVisible(scrollTo, 300,
          scrollable: find.byType(Scrollable).first);
      // The caption at the bottom: the pictures above it in view.
      await tester.runAsync(() => Scrollable.ensureVisible(
          scrollTo.evaluate().first,
          alignment: alignment));
      await settle(tester);
    }
    // Decode the stored pictures for real (the test clock doesn't load
    // files on its own).
    await tester.runAsync(() async {
      for (final element in find.byType(Image).evaluate()) {
        await precacheImage((element.widget as Image).image, element)
            .timeout(const Duration(seconds: 5), onTimeout: () {});
      }
      await Future<void>.delayed(const Duration(seconds: 1));
    });
    await settle(tester);
    // Decoded pictures have grown to their size: center again.
    if (scrollTo != null) {
      await tester.runAsync(() => Scrollable.ensureVisible(
          scrollTo.evaluate().first,
          alignment: alignment));
      await settle(tester);
    }
    await expectLater(find.byType(MaterialApp),
        matchesGoldenFile('goldens/$golden.png'));
  }

  testWidgets('a picture in an X Article', (tester) async {
    await shoot(tester, 'x_article_1',
        scrollTo: find.byType(Image).at(_post.isEmpty ? 0 : 2),
        alignment: 0.5);
  }, skip: !_enabled);

  testWidgets('a code block in an X Article', (tester) async {
    await shoot(tester, 'x_article_2',
        scrollTo: find.textContaining('snowboarding game').last,
        alignment: 0.5);
  }, skip: !_enabled);
}

Future<void> _loadFonts() async {
  final flutterRoot = Platform.environment['FLUTTER_ROOT']!;
  final cache =
      p.join(flutterRoot, 'bin', 'cache', 'artifacts', 'material_fonts');
  Future<void> load(String family, List<String> paths) async {
    final loader = FontLoader(family);
    for (final path in paths) {
      final bytes = await File(path).readAsBytes();
      loader.addFont(
          Future.value(ByteData.sublistView(Uint8List.fromList(bytes))));
    }
    await loader.load();
  }

  await load('Roboto', [
    for (final f in ['Regular', 'Medium', 'Bold', 'Italic'])
      p.join(cache, 'Roboto-$f.ttf'),
  ]);
  // Code blocks; Android has its own, this stands in for it.
  const mono = '/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf';
  if (File(mono).existsSync()) await load('monospace', [mono]);
  await load('MaterialIcons', [p.join(cache, 'MaterialIcons-Regular.otf')]);
  await load(readingFontFamily, [
    for (final f in ['Regular', 'Bold', 'Italic'])
      p.join('test', 'screenshots', 'fonts', 'PTSerif-$f.ttf'),
  ]);
}
