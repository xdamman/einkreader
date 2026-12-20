import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_web_auth_2/flutter_web_auth_2.dart';
import 'package:http/http.dart' as http;

import 'app_log.dart';
import 'tweet_card.dart';
import 'twitter_markdown.dart';
import 'x_article_layout.dart';

/// A tweet reduced to what the reader needs.
class TweetItem {
  final String id;
  final String text;
  final String? authorName;
  final String? authorUsername;
  final DateTime? createdAt;

  /// First non-twitter URL in the tweet, used to fetch the full article.
  final String? articleUrl;

  /// True when this is a native long-form post (note tweet / X Article):
  /// [text] already holds the full body, so it is the article itself.
  final bool isLongForm;

  /// True when the post is a native X Article, whose API text lacks the
  /// pictures, code blocks and links.
  final bool isArticle;

  /// Status id of another X post this tweet links to, when present. Used to
  /// inline a referenced native article below the tweet.
  final String? linkedTweetId;

  /// The author's user id, needed to look up self-replies (threads).
  final String? authorId;

  const TweetItem({
    required this.id,
    required this.text,
    this.authorName,
    this.authorUsername,
    this.createdAt,
    this.articleUrl,
    this.isLongForm = false,
    this.isArticle = false,
    this.linkedTweetId,
    this.authorId,
  });

  String get tweetUrl => 'https://x.com/${authorUsername ?? 'i'}/status/$id';

  /// Returns a copy with [text] as its body.
  TweetItem withText(String text) => TweetItem(
        id: id,
        text: text,
        authorName: authorName,
        authorUsername: authorUsername,
        createdAt: createdAt,
        articleUrl: articleUrl,
        isLongForm: isLongForm,
        isArticle: isArticle,
        linkedTweetId: linkedTweetId,
        authorId: authorId,
      );

  /// Returns a copy whose [text] is this tweet followed by a horizontal rule
  /// and the full body of a native article it links to.
  TweetItem withArticle(String articleText) =>
      withText('$text\n\n---\n\n$articleText');

  /// Returns a copy carrying a whole self-thread as [text]. Marked long-form:
  /// a substantial thread IS the article — keep it rather than downloading a
  /// page it links to (a short announcement thread still counts as a link
  /// share; see SyncService._sharesLink).
  TweetItem asThread(String threadText) => TweetItem(
        id: id,
        text: threadText,
        authorName: authorName,
        authorUsername: authorUsername,
        createdAt: createdAt,
        articleUrl: articleUrl,
        isLongForm: true,
        linkedTweetId: linkedTweetId,
        authorId: authorId,
      );
}

/// Twitter / X API v2 client using OAuth 2.0 with PKCE.
///
/// The user supplies their own OAuth 2.0 Client ID (created for free at
/// developer.x.com) in the Settings screen; no client secret is required for
/// a public PKCE client.
class TwitterService {
  static const callbackScheme = 'einkreader';
  static const _redirectUri = 'einkreader://callback';
  static const _authorizeUrl = 'https://x.com/i/oauth2/authorize';
  static const _tokenUrl = 'https://api.x.com/2/oauth2/token';
  static const _apiBase = 'https://api.x.com/2';
  // tweet.write enables "Share on Twitter" from the reader, media.write the
  // screenshot sent when X refuses a quote; connections made before
  // either was added must be reconnected to grant it.
  static const _scopes =
      'tweet.read tweet.write users.read bookmark.read media.write '
      'offline.access';

  static const _storage = FlutterSecureStorage();
  static const _kAccessToken = 'twitter_access_token';
  static const _kRefreshToken = 'twitter_refresh_token';
  static const _kExpiresAt = 'twitter_expires_at';
  static const _kClientId = 'twitter_client_id';
  static const _kUserId = 'twitter_user_id';
  static const _kUsername = 'twitter_username';

  final http.Client _client;

  /// Test seam: when set, used instead of the stored OAuth token so the API
  /// layer can be driven by a fake [http.Client] without a real connection.
  final Future<String> Function()? _accessTokenOverride;

  TwitterService({http.Client? client, Future<String> Function()? accessToken})
      : _client = client ?? http.Client(),
        _accessTokenOverride = accessToken;

  Future<bool> get isConnected async =>
      (await _storage.read(key: _kRefreshToken)) != null;

  Future<String?> get username async => _storage.read(key: _kUsername);

  Future<void> disconnect() async {
    for (final key in [
      _kAccessToken, _kRefreshToken, _kExpiresAt, _kUserId, _kUsername,
    ]) {
      await _storage.delete(key: key);
    }
  }

  /// Runs the full OAuth 2.0 PKCE flow in a browser sheet and stores the
  /// resulting tokens. Returns the authenticated username.
  Future<String> connect(String clientId) async {
    final verifier = _randomString(64);
    final challenge = base64UrlEncode(
            sha256.convert(ascii.encode(verifier)).bytes)
        .replaceAll('=', '');
    final state = _randomString(24);

    final authUrl = Uri.parse(_authorizeUrl).replace(queryParameters: {
      'response_type': 'code',
      'client_id': clientId,
      'redirect_uri': _redirectUri,
      'scope': _scopes,
      'state': state,
      'code_challenge': challenge,
      'code_challenge_method': 'S256',
    });

    final result = await FlutterWebAuth2.authenticate(
        url: authUrl.toString(), callbackUrlScheme: callbackScheme);
    final params = Uri.parse(result).queryParameters;
    if (params['state'] != state) {
      throw Exception('OAuth state mismatch');
    }
    final code = params['code'];
    if (code == null) {
      throw Exception(params['error_description'] ??
          params['error'] ??
          'Authorization was denied');
    }

    final tokenResponse = await _client.post(Uri.parse(_tokenUrl), headers: {
      'Content-Type': 'application/x-www-form-urlencoded',
    }, body: {
      'grant_type': 'authorization_code',
      'code': code,
      'redirect_uri': _redirectUri,
      'client_id': clientId,
      'code_verifier': verifier,
    });
    if (tokenResponse.statusCode != 200) {
      throw Exception('Token exchange failed: ${tokenResponse.body}');
    }
    await _storeTokens(jsonDecode(tokenResponse.body));
    await _storage.write(key: _kClientId, value: clientId);

    final me = await _get('/users/me');
    final user = me['data'] as Map<String, dynamic>;
    await _storage.write(key: _kUserId, value: user['id'] as String);
    await _storage.write(key: _kUsername, value: user['username'] as String);
    return user['username'] as String;
  }

  /// Fetches the newest bookmarks, most recently bookmarked first (the API
  /// orders by bookmark time and has no date filter).
  ///
  /// The X API bills per post read, so this pages through 10 at a time and
  /// stops at the first page holding a bookmark [isKnown] already has:
  /// everything after it was bookmarked earlier and is in the library. A
  /// routine sync reads one page instead of re-reading 100 posts every
  /// time; a first sync (or after a long gap) still gets up to [limit].
  /// Known bookmarks are dropped before any follow-up lookups (linked
  /// articles), which cost reads too.
  Future<List<TweetItem>> fetchBookmarks({
    Future<bool> Function(String tweetId)? isKnown,
    int limit = 100,
  }) async {
    final userId = await _storage.read(key: _kUserId);
    if (userId == null) throw Exception('Twitter is not connected');
    final items = <TweetItem>[];
    String? nextToken;
    var pages = 0;
    var reachedKnown = false;
    do {
      final json = await _get('/users/$userId/bookmarks', query: {
        'max_results': '$_bookmarkPageSize',
        if (nextToken != null) 'pagination_token': nextToken,
        ..._tweetQuery,
      });
      pages++;
      final users = _usersFrom(json);
      final media = _mediaFrom(json);
      for (final t in (json['data'] as List?) ?? const []) {
        final item = _parseTweet(t as Map<String, dynamic>, users, media);
        if (isKnown != null && await isKnown(item.id)) {
          reachedKnown = true;
          continue;
        }
        items.add(item);
      }
      nextToken = (json['meta'] as Map?)?['next_token'] as String?;
    } while (!reachedKnown &&
        nextToken != null &&
        pages * _bookmarkPageSize < limit);
    await _log((log) => log.info(
        'Twitter: ${items.length} new bookmark${items.length == 1 ? '' : 's'} '
        '($pages page${pages == 1 ? '' : 's'} read'
        '${reachedKnown ? ', stopped at the first known one' : ''})'));
    // Inline any referenced native article below the tweet that links to it.
    return Future.wait(items
        .map((item) async => _withLinkedArticle(await _withLayout(item))));
  }

  static const _bookmarkPageSize = 10;

  /// Standard fields needed to render a tweet, including the long-form body.
  static const _tweetQuery = {
    // note_tweet carries the full body of "longer tweets"; article carries the
    // full body (plain_text) of native X Articles.
    'tweet.fields':
        'created_at,entities,author_id,note_tweet,referenced_tweets,article',
    'expansions': 'author_id,referenced_tweets.id,attachments.media_keys,'
        'article.cover_media,article.media_entities',
    'user.fields': 'name,username',
    'media.fields': 'url,preview_image_url,type',
  };

  /// Fetches a single tweet by id. A self-thread is returned whole (tweets
  /// separated by horizontal rules); otherwise, when the tweet links to
  /// another X post that is a native long-form article, the item's [text]
  /// holds the tweet followed by a rule and the full article body.
  Future<TweetItem> fetchTweet(String id) async {
    final item = await _fetchTweet(id);
    return await threadOf(item) ?? await _withLinkedArticle(item);
  }

  /// The status id in an x.com / twitter.com post URL, or null.
  static String? statusIdOf(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    final host = uri.host.toLowerCase();
    if (!(host == 'x.com' ||
        host.endsWith('.x.com') ||
        host == 'twitter.com' ||
        host.endsWith('.twitter.com'))) {
      return null;
    }
    return RegExp(r'/status(?:es)?/(\d+)').firstMatch(uri.path)?.group(1);
  }

  /// A linked post (e.g. a Daring Fireball link to a tweet) rendered as
  /// Markdown. x.com serves a logged-out page with no post in it, so page
  /// extraction yields only "Log in / Sign up": this reads the public embed
  /// data instead — no account or API credits needed — with the connected
  /// API as a fallback. Includes the post it replies to and any quoted post
  /// as context.
  Future<String> linkedPostMarkdown(String id) async {
    try {
      final response = await _client
          .get(Uri.https('cdn.syndication.twimg.com', '/tweet-result',
              {'id': id, 'token': 'a', 'lang': 'en'}))
          .timeout(const Duration(seconds: 20));
      if (response.statusCode == 200 && response.body.isNotEmpty) {
        final json = jsonDecode(response.body) as Map<String, dynamic>;
        if (json['article'] != null) {
          final article = await _articleLayout(id);
          if (article != null) return article;
        }
        if (json['text'] != null) return _syndicationMarkdown(json);
      }
      await _log((log) => log.warn(
          'Twitter: public embed for $id unavailable '
          '(HTTP ${response.statusCode})'));
    } catch (e) {
      await _log((log) => log.warn('Twitter: public embed for $id failed: $e'));
    }
    final item = await fetchTweet(id);
    final who = item.authorName ?? item.authorUsername ?? 'Post';
    return '**$who**'
        '${item.authorUsername != null ? ' ([@${item.authorUsername}](https://x.com/${item.authorUsername}))' : ''}'
        '\n\n${item.text}';
  }

  /// Markdown for one syndication tweet object: author line, text with
  /// t.co links expanded (media links dropped — the photos follow as
  /// images), the replied-to post above as context, a quoted post below.
  static String _syndicationMarkdown(Map<String, dynamic> tweet,
      {bool nested = false}) {
    final user = tweet['user'] as Map<String, dynamic>? ?? const {};
    final name = user['name'] as String?;
    final handle = user['screen_name'] as String?;
    final note = ((tweet['note_tweet'] as Map?)?['note_tweet_results']
        as Map?)?['result']?['text'] as String?;
    var text = note ?? (tweet['text'] as String? ?? '');
    final entities = tweet['entities'] as Map<String, dynamic>? ?? const {};
    for (final u in (entities['urls'] as List?) ?? const []) {
      final short = u['url'] as String?;
      final expanded = u['expanded_url'] as String?;
      final display = (u['display_url'] as String?) ?? expanded;
      if (short != null && expanded != null) {
        text = text.replaceAll(short, '[$display]($expanded)');
      }
    }
    for (final m in (entities['media'] as List?) ?? const []) {
      final short = m['url'] as String?;
      if (short != null) text = text.replaceAll(short, '');
    }
    final images = <String>[
      for (final m in (tweet['mediaDetails'] as List?) ?? const [])
        if (m['media_url_https'] != null) m['media_url_https'] as String,
    ];
    final header = [
      if (name != null) '**$name**',
      if (handle != null) '([@$handle](https://x.com/$handle))',
    ].join(' ');
    final parts = <String>[
      if (header.isNotEmpty) '$header:',
      text.trim(),
      for (final src in images) '![]($src)',
    ];
    final quoted = tweet['quoted_tweet'] as Map<String, dynamic>?;
    if (quoted != null && quoted['text'] != null) {
      final inner = _syndicationMarkdown(quoted, nested: true);
      // The reader renders one quote level: inside an already-quoted post,
      // label the quoted one instead of nesting another blockquote.
      parts.add(nested ? '*Quoting* $inner' : _quote(inner));
    }
    final parent = tweet['parent'] as Map<String, dynamic>?;
    if (!nested && parent != null && parent['text'] != null) {
      return '*In reply to:*\n\n'
          '${_quote(_syndicationMarkdown(parent, nested: true))}'
          '\n\n---\n\n${parts.join('\n\n')}';
    }
    return parts.join('\n\n');
  }

  /// Markdown blockquote of [text], every line quoted (blank ones too, so
  /// paragraph breaks survive).
  static String _quote(String text) => text
      .trim()
      .split('\n')
      .map((line) => line.trim().isEmpty ? '>' : '> $line')
      .join('\n');

  Future<TweetItem> _fetchTweet(String id) async {
    final json = await _get('/tweets/$id', query: _tweetQuery);
    return _withLayout(_parseTweet(json['data'] as Map<String, dynamic>,
        _usersFrom(json), _mediaFrom(json)));
  }

  /// An X Article with its pictures, code blocks, headings and links where
  /// the author put them. [item] is returned as is when it isn't an article
  /// or its layout can't be had: the API's bare text still reads.
  Future<TweetItem> _withLayout(TweetItem item) async {
    if (!item.isArticle) return item;
    final markdown = await _articleLayout(item.id);
    return markdown == null ? item : item.withText(markdown);
  }

  /// The X Article posted as [id], as Markdown, or null. X's API leaves the
  /// layout out, so it comes from FxTwitter's public API, which is sent
  /// nothing but the post's id, and only for articles.
  Future<String?> _articleLayout(String id) async {
    try {
      final response = await _client
          .get(Uri.https('api.fxtwitter.com', '/i/status/$id'))
          .timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) {
        throw Exception('HTTP ${response.statusCode}');
      }
      final json =
          jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
      final tweet = json['tweet'] as Map<String, dynamic>?;
      final article = tweet?['article'] as Map<String, dynamic>?;
      if (article == null) throw Exception('no article in the response');
      return articleLayoutMarkdown(article,
          postUrl: 'https://x.com/i/status/$id');
    } catch (e) {
      await _log((log) => log.warn(
          'Twitter: layout of article $id unavailable, using its text: $e'));
      return null;
    }
  }

  /// If [item] links to another X post that is a native article, fetches it and
  /// appends its full body below a horizontal rule. Network errors are ignored
  /// so a missing reference never breaks a sync.
  Future<TweetItem> _withLinkedArticle(TweetItem item) async {
    final linkedId = item.linkedTweetId;
    if (linkedId == null || linkedId == item.id) return item;
    try {
      final article = await _fetchTweet(linkedId);
      if (!article.isLongForm) return item;
      return item.withArticle(article.text);
    } catch (_) {
      return item;
    }
  }

  static Map<String, Map<String, dynamic>> _usersFrom(
      Map<String, dynamic> json) {
    final users = <String, Map<String, dynamic>>{};
    final includes = json['includes'] as Map<String, dynamic>?;
    for (final u in (includes?['users'] as List?) ?? const []) {
      users[u['id'] as String] = u as Map<String, dynamic>;
    }
    return users;
  }

  /// media_key -> image URL, from the response includes, so article cover and
  /// attached images can be rendered.
  static Map<String, String> _mediaFrom(Map<String, dynamic> json) {
    final media = <String, String>{};
    final includes = json['includes'] as Map<String, dynamic>?;
    for (final m in (includes?['media'] as List?) ?? const []) {
      final key = m['media_key'] as String?;
      final url = (m['url'] ?? m['preview_image_url']) as String?;
      if (key != null && url != null) media[key] = url;
    }
    return media;
  }

  static TweetItem _parseTweet(Map<String, dynamic> tweet,
      Map<String, Map<String, dynamic>> users, Map<String, String> media) {
    final author = users[tweet['author_id']];
    // Link/article references come from the note body when present, else the
    // tweet itself; an article's own entities point only at its own URL.
    final body = noteOf(tweet) ?? tweet;
    return TweetItem(
      id: tweet['id'] as String,
      text: tweetBodyMarkdown(tweet, mediaUrls: media),
      authorName: author?['name'] as String?,
      authorUsername: author?['username'] as String?,
      createdAt: DateTime.tryParse(tweet['created_at'] as String? ?? ''),
      articleUrl: firstExternalUrl(body),
      isLongForm: isLongFormTweet(tweet),
      isArticle: noteOf(tweet) == null && articleOf(tweet) != null,
      linkedTweetId: linkedTweetId(tweet, body),
      authorId: tweet['author_id'] as String?,
    );
  }

  /// Detects a self-thread under [item]: consecutive replies by the same
  /// author. Returns the item carrying the whole thread — tweets separated by
  /// horizontal rules, each with its own images — or null when [item] has no
  /// thread. One author-timeline lookup (since the root tweet) finds the
  /// chain; errors just mean "no thread" so a sync never breaks on it.
  Future<TweetItem?> threadOf(TweetItem item) async {
    final authorId = item.authorId;
    if (authorId == null) return null;
    try {
      final json = await _get('/users/$authorId/tweets', query: {
        'since_id': item.id,
        'max_results': '100',
        ..._tweetQuery,
      });
      final data = (json['data'] as List?) ?? const [];
      if (data.isEmpty) return null;
      final media = _mediaFrom(json);

      String? repliedTo(Map<String, dynamic> tweet) {
        for (final ref
            in (tweet['referenced_tweets'] as List?) ?? const []) {
          if (ref is Map && ref['type'] == 'replied_to') {
            return ref['id'] as String?;
          }
        }
        return null;
      }

      // The author's replies indexed by the tweet they answer.
      final byRepliedTo = <String, Map<String, dynamic>>{};
      for (final tweet in data.cast<Map<String, dynamic>>()) {
        final target = repliedTo(tweet);
        if (target != null) byRepliedTo.putIfAbsent(target, () => tweet);
      }

      // Walk the chain from the root.
      final parts = <String>[item.text];
      var currentId = item.id;
      while (parts.length < 100) {
        final next = byRepliedTo[currentId];
        if (next == null) break;
        parts.add(tweetBodyMarkdown(next, mediaUrls: media));
        currentId = next['id'] as String;
      }
      if (parts.length == 1) return null;
      await _log((log) =>
          log.info('Twitter: thread of ${parts.length} tweets under ${item.id}'));
      return item.asThread(parts.join('\n\n---\n\n'));
    } catch (e) {
      await _log((log) =>
          log.warn('Twitter: thread lookup failed for ${item.id}: $e'));
      return null;
    }
  }

  /// Best-effort logging: threadOf must never throw, including from the log
  /// call itself (unavailable in plain unit tests).
  Future<void> _log(Future<void> Function(AppLogService) write) async {
    try {
      await write(AppLogService.instance);
    } catch (_) {}
  }

  int? _cachedTweetMaxLength;

  /// Character budget for a tweet on this account. The API exposes no
  /// explicit length field; the available signal is users/me verified_type:
  /// Premium ("blue") and business accounts can post long tweets (25k
  /// chars), everyone else 280. Cached per session; falls back to 280 when
  /// the lookup fails.
  Future<int> tweetMaxLength() async {
    final cached = _cachedTweetMaxLength;
    if (cached != null) return cached;
    try {
      final json = await _get('/users/me',
          query: {'user.fields': 'verified_type'});
      final type =
          ((json['data'] as Map<String, dynamic>?)?['verified_type']
                  as String?) ??
              'none';
      return _cachedTweetMaxLength =
          (type == 'blue' || type == 'business') ? 25000 : 280;
    } catch (_) {
      return 280; // Unknown plan: use the universal limit; don't cache.
    }
  }

  /// The id of the tweet a twitter.com / x.com status URL points to, or null
  /// for any other URL. Lets shares of tweet-articles become native quote
  /// tweets instead of pasted links.
  static String? tweetIdFromUrl(String? url) {
    if (url == null) return null;
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    final host = uri.host.toLowerCase();
    const tweetHosts = ['twitter.com', 'x.com'];
    if (!tweetHosts.any((h) => host == h || host.endsWith('.$h'))) {
      return null;
    }
    final segments = uri.pathSegments;
    final statusIndex =
        segments.indexWhere((s) => s == 'status' || s == 'statuses');
    if (statusIndex == -1 || statusIndex + 1 >= segments.length) return null;
    final id = segments[statusIndex + 1];
    return RegExp(r'^\d+$').hasMatch(id) ? id : null;
  }

  /// Posts a tweet, optionally as a native quote of [quoteTweetId] (or of
  /// [quoted], which also carries what the post says). Needs the
  /// tweet.write scope: accounts connected before that scope was requested
  /// get a 403 until reconnected. Every step logs with a "Twitter:" prefix so
  /// the debug screen's search surfaces the whole story of a post.
  ///
  /// The quote is always tried first. When X refuses it (the author limits
  /// who may quote, or the API's own limits apply), the quoted post is
  /// treated like any other source: the text goes out again with a link to
  /// it (X previews it). Only when the link doesn't fit the character
  /// budget, or X refuses that post too, does a screenshot of the quoted
  /// post go out attached instead, drawn from [quoted] or, without it, from
  /// the post looked up by id.
  Future<void> postTweet(String text,
      {String? quoteTweetId, QuotedTweet? quoted}) async {
    quoteTweetId ??= quoted?.id;
    await AppLogService.instance.info(
      'Twitter: posting tweet (${text.length} chars'
      '${quoteTweetId != null ? ', quoting $quoteTweetId' : ''})',
    );
    final String token;
    try {
      token = await _validAccessToken();
    } catch (e) {
      await AppLogService.instance
          .error('Twitter: no valid access token for posting: $e');
      rethrow;
    }
    try {
      await _createTweet(token, {
        'text': text,
        if (quoteTweetId != null) 'quote_tweet_id': quoteTweetId,
      });
      return;
    } on _QuoteNotAllowed {
      await AppLogService.instance
          .info('Twitter: X refused to quote $quoteTweetId; linking to it');
    }
    final url = quoted?.url ?? 'https://x.com/i/status/$quoteTweetId';
    final linked =
        withLinkTo(text, url, maxLength: _cachedTweetMaxLength ?? 280);
    if (linked.contains(url)) {
      try {
        await _createTweet(token, {'text': linked});
        return;
      } on TwitterPostRefused catch (e) {
        // A duplicate means this exact post already went out: sending the
        // screenshot too would post it twice.
        if (e.duplicate) rethrow;
        await AppLogService.instance.info(
            'Twitter: X refused the post with a link ($e); attaching a '
            'screenshot instead');
      }
    } else {
      await AppLogService.instance.info(
          "Twitter: the link to $quoteTweetId doesn't fit; attaching a "
          'screenshot instead');
    }
    final card = quoted ?? await _quotedFromApi(quoteTweetId!);
    await _postWithScreenshot(token, text, card);
  }

  /// X counts every link as this many characters (t.co shortening).
  static const linkWeight = 23;

  /// [text] followed by a link to [url] on its own paragraph, unless the
  /// link is already in it or would push it past [maxLength] (each link
  /// counting [linkWeight], as X counts them).
  static String withLinkTo(String text, String url, {int maxLength = 280}) {
    if (text.contains(url)) return text;
    final weighted = text.replaceAll(
        RegExp(r'https?://\S+'), 'x' * linkWeight).length;
    final separator = text.isEmpty ? '' : '\n\n';
    if (weighted + separator.length + linkWeight > maxLength) return text;
    return '$text$separator$url';
  }

  Future<QuotedTweet> _quotedFromApi(String id) async {
    try {
      final tweet = await _fetchTweet(id);
      return QuotedTweet(
        id: tweet.id,
        authorName: tweet.authorName,
        username: tweet.authorUsername,
        text: tweet.text,
        createdAt: tweet.createdAt,
      );
    } catch (e) {
      throw Exception("Twitter doesn't allow quoting this post, and it "
          "couldn't be loaded to attach a screenshot instead: $e");
    }
  }

  Future<void> _postWithScreenshot(
      String token, String text, QuotedTweet quoted) async {
    final png = await renderTweetCard(quoted);
    final mediaId = await _uploadImage(token, png);
    await _createTweet(token, {
      'text': text,
      'media': {
        'media_ids': [mediaId]
      },
    });
  }

  /// POST /2/tweets. Throws [_QuoteNotAllowed] when X refuses a quote, and
  /// [TwitterPostRefused] for any other refusal.
  Future<void> _createTweet(String token, Map<String, Object?> body) async {
    // Timeout so a dead connection fails fast into the outbox instead of
    // hanging the caller.
    final response = await _client
        .post(
          Uri.parse('$_apiBase/tweets'),
          headers: {
            'Authorization': 'Bearer $token',
            'Content-Type': 'application/json',
          },
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 20));
    if (response.statusCode == 403) {
      if (body.containsKey('quote_tweet_id') &&
          isQuoteRefusal(response.body)) {
        throw const _QuoteNotAllowed();
      }
      await AppLogService.instance
          .error('Twitter: post refused (403): ${response.body}');
      throw TwitterPostRefused(refusalMessage(response.body),
          permanent: isPermanentRefusal(response.body),
          duplicate: response.body.toLowerCase().contains('duplicate'));
    }
    if (response.statusCode != 201) {
      await _throwApiError(response, 'posting a tweet');
    }
    final id =
        ((jsonDecode(response.body) as Map<String, dynamic>?)?['data']
            as Map<String, dynamic>?)?['id'];
    await AppLogService.instance.info('Twitter: tweet posted, id $id');
  }

  /// Uploads a PNG for a post (POST /2/media/upload); returns its media id.
  /// Needs the media.write scope, which connections made before screenshots
  /// existed lack: X's 403 then asks to reconnect.
  Future<String> _uploadImage(String token, Uint8List png) async {
    final request =
        http.MultipartRequest('POST', Uri.parse('$_apiBase/media/upload'))
          ..headers['Authorization'] = 'Bearer $token'
          ..fields['media_category'] = 'tweet_image'
          ..fields['media_type'] = 'image/png'
          ..files.add(http.MultipartFile.fromBytes('media', png,
              filename: 'post.png'));
    final response = await http.Response.fromStream(
        await _client.send(request).timeout(const Duration(seconds: 60)));
    if (response.statusCode == 403) {
      await AppLogService.instance
          .error('Twitter: image upload refused (403): ${response.body}');
      throw const TwitterPostRefused(
          'Twitter refused the screenshot upload — reconnect Twitter to '
          'grant the image permission');
    }
    if (response.statusCode != 200 && response.statusCode != 201) {
      await _throwApiError(response, 'uploading an image');
    }
    final json = jsonDecode(response.body) as Map<String, dynamic>;
    final id = (json['data'] as Map<String, dynamic>?)?['id'] ??
        json['media_id_string'];
    if (id == null) {
      throw Exception('Twitter accepted the image but returned no id');
    }
    await AppLogService.instance
        .info('Twitter: screenshot uploaded (${png.length}B), media $id');
    return '$id';
  }

  /// X's 403 for a quote it won't allow, e.g. "You can only reply to or
  /// quote posts where you are mentioned or are the author."
  static bool isQuoteRefusal(String body) {
    final lower = body.toLowerCase();
    return lower.contains('quote') &&
        (lower.contains('mentioned') || lower.contains('author'));
  }

  /// Refusals that resending the same post can never fix.
  static bool isPermanentRefusal(String body) {
    final lower = body.toLowerCase();
    return lower.contains('duplicate') || isQuoteRefusal(body);
  }

  /// What to tell the reader when X refuses a post (HTTP 403). X uses 403
  /// for several unrelated reasons — a duplicate of an earlier post, a
  /// connection lacking the posting permission, a restricted account — so
  /// the reason is read from the response. Only a permission problem asks
  /// to reconnect (and gets the Reconnect button); anything else shows X's
  /// own explanation, since reconnecting would not change it.
  static String refusalMessage(String body) {
    String detail = '';
    try {
      final json = jsonDecode(body) as Map<String, dynamic>;
      detail = ((json['detail'] ?? json['title'] ??
                  ((json['errors'] as List?)?.firstOrNull as Map?)?['message'])
              as String?) ??
          '';
    } catch (_) {
      // Not JSON: fall through to the generic permission message.
    }
    final lower = detail.toLowerCase();
    if (lower.contains('duplicate')) {
      return 'Twitter refused the post: it duplicates one you already '
          'posted';
    }
    if (detail.isEmpty ||
        lower.contains('permission') ||
        lower.contains('scope') ||
        lower.contains('oauth') ||
        lower.contains('not permitted') ||
        lower.contains('forbidden')) {
      return 'Twitter refused the post — reconnect Twitter to grant the '
          'posting permission';
    }
    return 'Twitter refused the post: $detail';
  }

  // ----------------------------------------------------------------- tokens

  Future<Map<String, dynamic>> _get(String path,
      {Map<String, String>? query}) async {
    final token = await _validAccessToken();
    final uri =
        Uri.parse('$_apiBase$path').replace(queryParameters: query);
    final response = await _client
        .get(uri, headers: {'Authorization': 'Bearer $token'})
        .timeout(const Duration(seconds: 25));
    if (response.statusCode != 200) {
      await _throwApiError(response, 'GET $path');
    }
    return jsonDecode(response.body) as Map<String, dynamic>;
  }

  /// Turns an API error response into a message a reader can act on. The
  /// raw body (often a JSON problem document) goes to the debug log; the
  /// exception carries only the human-readable part, because this text ends
  /// up on screen in the source's error banner.
  Future<Never> _throwApiError(http.Response response, String doing) async {
    await _log((log) => log.warn(
        'Twitter: API error ${response.statusCode} while $doing: '
        '${response.body}'));
    switch (response.statusCode) {
      // A revoked/invalid token gets a 401 straight from the API (the
      // refresh path catches the expired-refresh-token case); both mean the
      // same thing to the reader: reconnect the account.
      case 401:
        throw Exception('Twitter session expired, please reconnect');
      // The X API's usage-based billing: the plan's monthly credits ran
      // out. Nothing to fix in the app — reconnecting would not help.
      case 402:
        throw Exception(
            "Twitter's monthly API credits are used up — this will work "
            'again once the X API plan renews');
      case 429:
        throw Exception('Twitter rate limit reached, try again later');
    }
    String? reason;
    try {
      final json = jsonDecode(response.body) as Map<String, dynamic>;
      reason = (json['detail'] ?? json['title']) as String?;
    } catch (_) {
      // Not a JSON problem document; the body stays in the log only.
    }
    throw Exception('Twitter API error ${response.statusCode}'
        '${reason == null ? '' : ': $reason'}');
  }

  Future<String> _validAccessToken() async {
    final override = _accessTokenOverride;
    if (override != null) return override();
    final expiresAtRaw = await _storage.read(key: _kExpiresAt);
    final accessToken = await _storage.read(key: _kAccessToken);
    final expiresAt = int.tryParse(expiresAtRaw ?? '') ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (accessToken != null && now < expiresAt - 60000) return accessToken;
    return _refresh();
  }

  Future<String> _refresh() async {
    final refreshToken = await _storage.read(key: _kRefreshToken);
    final clientId = await _storage.read(key: _kClientId);
    if (refreshToken == null || clientId == null) {
      throw Exception('Twitter is not connected');
    }
    final response = await _client.post(Uri.parse(_tokenUrl), headers: {
      'Content-Type': 'application/x-www-form-urlencoded',
    }, body: {
      'grant_type': 'refresh_token',
      'refresh_token': refreshToken,
      'client_id': clientId,
    }).timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) {
      throw Exception('Twitter session expired, please reconnect '
          '(${response.statusCode})');
    }
    final json = jsonDecode(response.body) as Map<String, dynamic>;
    await _storeTokens(json);
    return json['access_token'] as String;
  }

  Future<void> _storeTokens(Map<String, dynamic> json) async {
    await _storage.write(
        key: _kAccessToken, value: json['access_token'] as String);
    if (json['refresh_token'] != null) {
      await _storage.write(
          key: _kRefreshToken, value: json['refresh_token'] as String);
    }
    final expiresIn = (json['expires_in'] as num?)?.toInt() ?? 7200;
    final expiresAt =
        DateTime.now().millisecondsSinceEpoch + expiresIn * 1000;
    await _storage.write(key: _kExpiresAt, value: expiresAt.toString());
  }

  static String _randomString(int length) {
    const chars =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~';
    final random = Random.secure();
    return List.generate(length, (_) => chars[random.nextInt(chars.length)])
        .join();
  }
}

/// X refused a post. [permanent] refusals (a duplicate, a quote X won't
/// allow) would fail the same way on every retry.
class TwitterPostRefused implements Exception {
  final String message;
  final bool permanent;

  /// X refused it as a duplicate of a post already made.
  final bool duplicate;

  const TwitterPostRefused(this.message,
      {this.permanent = false, this.duplicate = false});

  @override
  String toString() => message;
}

class _QuoteNotAllowed implements Exception {
  const _QuoteNotAllowed();
}
