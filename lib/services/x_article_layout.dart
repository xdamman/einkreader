/// Turns the full layout of an X Article (Draft.js blocks, as the public
/// FxTwitter API returns it) into Markdown. X's own API only gives an
/// article's bare text: no pictures, code blocks, links or headings.
library;

/// Markdown for [article] (the `tweet.article` object), or null when it has
/// no body. [postUrl] is where its videos can be watched.
String? articleLayoutMarkdown(Map<String, dynamic> article,
    {required String postUrl}) {
  final content = _map(article['content']);
  final blocks = _list(content?['blocks']).map(_map).nonNulls.toList();
  final entities = _entitiesByKey(content?['entityMap']);
  final media = <String, Map<String, dynamic>>{
    for (final m in _list(article['media_entities']).map(_map).nonNulls)
      '${m['media_id']}': _map(m['media_info']) ?? const {},
  };

  final body = StringBuffer();
  String? previousList;
  final counters = <int, int>{};
  for (final block in blocks) {
    final type = block['type'] as String? ?? 'unstyled';
    final isList = type.endsWith('list-item');
    final String markdown;
    if (type == 'atomic') {
      markdown = _atomic(block, entities, media, postUrl);
    } else {
      final text = _inline(block, entities,
          lineBreak: type == 'unstyled' ? '\n\n' : ' ',
          // A heading is bold already.
          plain: type.startsWith('header'));
      if (text.isEmpty) continue;
      final depth = (block['depth'] as num?)?.toInt() ?? 0;
      if (!isList) counters.clear();
      switch (type) {
        case 'header-one':
          markdown = '## $text';
        case 'header-two':
          markdown = '### $text';
        case 'blockquote':
          markdown = '> $text';
        case 'unordered-list-item':
          markdown = '${'  ' * depth}- $text';
        case 'ordered-list-item':
          counters.removeWhere((level, _) => level > depth);
          final n = counters[depth] = (counters[depth] ?? 0) + 1;
          markdown = '${'  ' * depth}$n. $text';
        default:
          // A paragraph opening with a marker is still a paragraph.
          markdown = text.replaceFirstMapped(
              RegExp(r'^([#>+-])(?=\s)'), (m) => '\\${m[1]}');
      }
    }
    if (markdown.isEmpty) continue;
    if (body.isNotEmpty) {
      body.write(isList && previousList == type ? '\n' : '\n\n');
    }
    body.write(markdown);
    previousList = isList ? type : null;
  }
  if (body.isEmpty) return null;

  final title = (article['title'] as String?)?.trim() ?? '';
  final cover = _pictureUrl(_map(_map(article['cover_media'])?['media_info']));
  return [
    if (title.isNotEmpty) '# $title',
    if (cover != null) '![]($cover)',
    body.toString(),
  ].join('\n\n');
}

/// An embed: pictures and videos, code blocks and tables, posts, dividers.
String _atomic(
    Map<String, dynamic> block,
    Map<String, Map<String, dynamic>> entities,
    Map<String, Map<String, dynamic>> media,
    String postUrl) {
  final out = <String>[];
  for (final range in _list(block['entityRanges']).map(_map).nonNulls) {
    final entity = entities['${range['key']}'];
    final data = _map(entity?['data']) ?? const {};
    switch (entity?['type']) {
      case 'MEDIA':
        for (final item in _list(data['mediaItems']).map(_map).nonNulls) {
          final info = media['${item['mediaId']}'];
          final url = _pictureUrl(info);
          if (url != null) out.add('![]($url)');
          if (info?['__typename'] == 'ApiVideo') {
            out.add('[Watch the video on X]($postUrl)');
          }
        }
        final caption = (data['caption'] as String?)?.trim() ?? '';
        if (caption.isNotEmpty) {
          out.add(_styled(caption.replaceAll(RegExp(r'\s+'), ' '),
              italic: true));
        }
      case 'MARKDOWN':
        out.add((data['markdown'] as String? ?? '').trim());
      case 'TWEET':
        final id = data['tweetId'];
        if (id != null) out.add('[Post on X](https://x.com/i/status/$id)');
      case 'DIVIDER':
        out.add('---');
      case 'LATEX':
        final source = (block['text'] as String? ?? '').trim();
        if (source.isNotEmpty) out.add('```\n$source\n```');
    }
  }
  return out.where((part) => part.isNotEmpty).join('\n\n');
}

/// A block's text with its links, bold and italics. Offsets count UTF-16
/// units, like Dart strings.
String _inline(
    Map<String, dynamic> block, Map<String, Map<String, dynamic>> entities,
    {required String lineBreak, bool plain = false}) {
  final text = block['text'] as String? ?? '';
  ({int start, int end}) span(Map<String, dynamic> range) {
    final start = ((range['offset'] as num?)?.toInt() ?? 0)
        .clamp(0, text.length);
    final length = (range['length'] as num?)?.toInt() ?? 0;
    return (start: start, end: (start + length).clamp(start, text.length));
  }

  final links = <({int start, int end, String url})>[];
  for (final range in _list(block['entityRanges']).map(_map).nonNulls) {
    final entity = entities['${range['key']}'];
    final url = _map(entity?['data'])?['url'] as String?;
    if (entity?['type'] != 'LINK' || url == null) continue;
    final s = span(range);
    links.add((start: s.start, end: s.end, url: url));
  }
  final styles = [
    if (!plain)
      for (final range in _list(block['inlineStyleRanges']).map(_map).nonNulls)
        (span: span(range), style: '${range['style']}'.toLowerCase()),
  ];

  // Cut where anything starts or ends, except inside a link: its text is
  // shown as one piece.
  final cuts = {
    0,
    text.length,
    for (final l in links) ...[l.start, l.end],
    for (final s in styles) ...[s.span.start, s.span.end],
    for (final m in '\n'.allMatches(text)) ...[m.start, m.end],
  }.where((c) => !links.any((l) => c > l.start && c < l.end)).toList()
    ..sort();

  final out = StringBuffer();
  for (var i = 0; i + 1 < cuts.length; i++) {
    final start = cuts[i], end = cuts[i + 1];
    final piece = text.substring(start, end);
    if (piece == '\n') {
      out.write(lineBreak);
      continue;
    }
    bool has(String style) => styles.any((s) =>
        s.style == style && s.span.start <= start && s.span.end >= end);
    String? url;
    for (final l in links) {
      if (l.start == start && l.end == end) url = l.url;
    }
    out.write(_styled(piece,
        bold: has('bold'), italic: has('italic'), url: url));
  }
  return out.toString().replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
}

/// [text] escaped and wrapped in its Markdown marks, which must touch the
/// words: spaces at the edges stay outside.
String _styled(String text,
    {bool bold = false, bool italic = false, String? url}) {
  final core = text.trim();
  if (core.isEmpty) return text;
  final at = text.indexOf(core);
  var out = _escape(core);
  if (url != null) {
    final target = url
        .replaceAll('(', '%28')
        .replaceAll(')', '%29')
        .replaceAll(RegExp(r'\s'), '%20');
    out = '[${_escape(core.replaceAll('\n', ' '), keepUrls: false)}]($target)';
  }
  // The reader can't have the mark itself inside italics.
  if (italic && url == null) {
    if (!out.contains('_')) {
      out = '_${out}_';
    } else if (!bold && !out.contains('*')) {
      out = '*$out*';
    }
  }
  if (bold) out = '**$out**';
  return '${text.substring(0, at)}$out${text.substring(at + core.length)}';
}

final _bareUrl = RegExp(r'https?://\S+');

/// Escapes what would read as Markdown (`snake_case_name`, `*.dart`), but
/// not inside a bare web address, which the reader makes a link.
String _escape(String text, {bool keepUrls = true}) {
  String escape(String s) =>
      s.replaceAllMapped(RegExp(r'[\\`*_\[\]]'), (m) => '\\${m[0]}');
  if (!keepUrls) return escape(text);
  return text.splitMapJoin(_bareUrl,
      onMatch: (m) => m[0]!, onNonMatch: escape);
}

/// The picture of a media object: the image, or a video's first frame.
String? _pictureUrl(Map<String, dynamic>? info) =>
    (info?['original_img_url'] ??
        _map(info?['preview_image'])?['original_img_url']) as String?;

/// The entity map comes as a list of `{key, value}` or as a plain object.
Map<String, Map<String, dynamic>> _entitiesByKey(Object? raw) => {
      if (raw is Map)
        for (final e in raw.entries) '${e.key}': _map(e.value) ?? const {},
      if (raw is List)
        for (final e in raw.map(_map).nonNulls)
          '${e['key']}': _map(e['value']) ?? const {},
    };

Map<String, dynamic>? _map(Object? value) =>
    value is Map<String, dynamic> ? value : null;

List<dynamic> _list(Object? value) => value is List ? value : const [];
