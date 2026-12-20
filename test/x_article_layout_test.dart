// X Articles with their pictures, code blocks, links and headings: the API
// gives bare text, the layout comes from FxTwitter. Shapes mirror
// https://x.com/addyosmani/status/2132737146096353512.
import 'dart:convert';

import 'package:einkreader/services/twitter_service.dart';
import 'package:einkreader/services/x_article_layout.dart';
import 'package:einkreader/widgets/markdown_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

Map<String, dynamic> _block(String type, String text,
        {List<Map<String, dynamic>> entities = const [],
        List<Map<String, dynamic>> styles = const []}) =>
    {
      'type': type,
      'text': text,
      'entityRanges': entities,
      'inlineStyleRanges': styles,
      'data': <String, dynamic>{},
    };

Map<String, dynamic> _embed(int key) => _block('atomic', ' ', entities: [
      {'key': key, 'offset': 0, 'length': 1}
    ]);

Map<String, dynamic> _entity(int key, String type, Map<String, dynamic> data) =>
    {
      'key': '$key',
      'value': {'type': type, 'data': data}
    };

final _article = <String, dynamic>{
  'title': 'How I build apps',
  'cover_media': {
    'media_info': {'original_img_url': 'https://pbs.twimg.com/media/cover.png'}
  },
  'media_entities': [
    {
      'media_id': '11',
      'media_info': {
        '__typename': 'ApiImage',
        'original_img_url': 'https://pbs.twimg.com/media/one.jpg'
      }
    },
    {
      'media_id': '12',
      'media_info': {
        '__typename': 'ApiVideo',
        'preview_image': {
          'original_img_url': 'https://pbs.twimg.com/thumb/v.jpg'
        }
      }
    },
  ],
  'content': {
    'blocks': [
      _block('unstyled', 'Be ambitious. 🎿 Read the docs now.', styles: [
        {'offset': 0, 'length': 14, 'style': 'Bold'},
      ], entities: [
        {'key': 0, 'offset': 26, 'length': 4}
      ]),
      _embed(1),
      _block('header-two', '1. Ask for the whole build', styles: [
        {'offset': 0, 'length': 26, 'style': 'Bold'},
      ]),
      _embed(2),
      _block('unstyled', 'Set my_var_name and *.dart files.'),
      _block('unordered-list-item', 'First'),
      _block('unordered-list-item', 'Second'),
      _embed(3),
      _block('unstyled', ''),
    ],
    'entityMap': [
      _entity(0, 'LINK', {'url': 'https://example.com/a_(b)'}),
      _entity(1, 'MEDIA', {
        'caption': 'The game.',
        'mediaItems': [
          {'mediaId': '11'}
        ]
      }),
      _entity(2, 'MARKDOWN', {'markdown': '```\nBuild a game.\n\n\nMake it fun.\n```'}),
      _entity(3, 'MEDIA', {
        'mediaItems': [
          {'mediaId': '12'}
        ]
      }),
    ],
  },
};

const _post = 'https://x.com/i/status/1';

void main() {
  test('pictures, code and links come out where the author put them', () {
    expect(articleLayoutMarkdown(_article, postUrl: _post), '''
# How I build apps

![](https://pbs.twimg.com/media/cover.png)

**Be ambitious.** 🎿 Read the [docs](https://example.com/a_%28b%29) now.

![](https://pbs.twimg.com/media/one.jpg)

_The game._

### 1. Ask for the whole build

```
Build a game.


Make it fun.
```

Set my\\_var\\_name and \\*.dart files.

- First
- Second

![](https://pbs.twimg.com/thumb/v.jpg)

[Watch the video on X]($_post)''');
  });

  test('escaped marks read as plain characters', () {
    final markdown = articleLayoutMarkdown(_article, postUrl: _post)!;
    expect(MarkdownView.plainBlockTexts(markdown),
        contains('Set my_var_name and *.dart files.'));
  });

  test('an article without a body gives nothing', () {
    expect(articleLayoutMarkdown({'title': 'T'}, postUrl: _post), isNull);
  });

  group('fetchTweet', () {
    TwitterService service(http.Response Function() layout,
            {List<Uri>? requests, bool article = true}) =>
        TwitterService(
          accessToken: () async => 'test-token',
          client: MockClient((request) async {
            requests?.add(request.url);
            if (request.url.host == 'api.fxtwitter.com') return layout();
            if (request.url.path.endsWith('/tweets/1')) {
              return http.Response(
                  jsonEncode({
                    'data': {
                      'id': '1',
                      'author_id': '9',
                      'text': 'https://t.co/x',
                      if (article)
                        'article': {
                          'title': 'How I build apps',
                          'plain_text': 'Be ambitious.',
                          'media_entities': ['3_11'],
                        },
                    },
                    'includes': {
                      'media': [
                        {
                          'media_key': '3_11',
                          'url': 'https://pbs.twimg.com/media/one.jpg'
                        }
                      ]
                    }
                  }),
                  200);
            }
            return http.Response('no', 404);
          }),
        );

    test('an article gets its full layout', () async {
      final item = await service(() => http.Response.bytes(
          utf8.encode(jsonEncode({
            'tweet': {'article': _article}
          })),
          200)).fetchTweet('1');
      expect(item.text, contains('```\nBuild a game.'));
      expect(item.text, contains('🎿'));
      expect(item.isLongForm, isTrue);
    });

    test('without the layout, the text and its pictures still come',
        () async {
      final item =
          await service(() => http.Response('down', 503)).fetchTweet('1');
      expect(item.text,
          '# How I build apps\n\nBe ambitious.\n\n![](https://pbs.twimg.com/media/one.jpg)');
    });

    test('an ordinary post is never looked up elsewhere', () async {
      final requests = <Uri>[];
      await service(() => http.Response('no', 500),
              requests: requests, article: false)
          .fetchTweet('1');
      expect(requests.map((u) => u.host), everyElement('api.x.com'));
    });
  });
}
