import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:xml/xml.dart';

import '../db/app_database.dart';
import '../models.dart';

/// What an import changed: the sources it inserted and how many feed entries
/// were skipped because they were already subscribed (or repeated in the file).
class OpmlImport {
  final List<Source> added;
  final int skipped;

  const OpmlImport({required this.added, required this.skipped});
}

/// Exports RSS subscriptions as OPML 2.0 and imports OPML files back into
/// sources and folders. OPML cannot describe Twitter, Nostr or Saved Links
/// sources, so only [SourceType.rss] sources take part.
class OpmlService {
  static const fileName = 'einkreader-subscriptions.opml';

  final AppDatabase _db;

  OpmlService({AppDatabase? database}) : _db = database ?? AppDatabase.instance;

  /// Adds the RSS feeds in [xmlString] to the library. Import is additive and
  /// trusts the file: no feed is fetched to validate it. Folders are recreated
  /// (or reused by name) and already-subscribed URLs are skipped.
  Future<OpmlImport> importXml(String xmlString) async {
    final source =
        xmlString.startsWith('\uFEFF') ? xmlString.substring(1) : xmlString;
    XmlDocument doc;
    try {
      doc = XmlDocument.parse(source);
    } on XmlException {
      throw const FormatException('Not an OPML file');
    }
    if (doc.rootElement.name.local != 'opml') {
      throw const FormatException('Not an OPML file');
    }
    XmlElement? body;
    for (final element in doc.findAllElements('body')) {
      body = element;
      break;
    }
    if (body == null) throw const FormatException('Not an OPML file');

    final existing = await _db.getSources();
    final seen = {
      for (final source in existing)
        if (source.type == SourceType.rss) source.url.trim(),
    };
    final folders = await _db.getFolders();
    final folderIds = {
      for (final folder in folders) folder.title.toLowerCase(): folder.id,
    };
    final added = <Source>[];
    var skipped = 0;
    var index = 0;
    final now = DateTime.now().millisecondsSinceEpoch;

    Future<int?> folderIdFor(String? name) async {
      if (name == null) return null;
      final key = name.toLowerCase();
      final existingId = folderIds[key];
      if (existingId != null) return existingId;
      final folder = await _db.insertFolder(name);
      folderIds[key] = folder.id;
      return folder.id;
    }

    Future<void> walk(XmlElement parent, String? folderName) async {
      for (final element in parent.childElements
          .where((element) => element.name.local == 'outline')) {
        final url = _nonBlank(_attr(element, 'xmlUrl'));
        if (url != null) {
          if (!seen.add(url)) {
            skipped++;
            continue;
          }
          final folder =
              folderName ?? _categoryFolder(_attr(element, 'category'));
          final title = _nonBlank(_attr(element, 'title')) ??
              _nonBlank(_attr(element, 'text')) ??
              _titleFromUrl(url);
          final folderId = await folderIdFor(folder);
          final inserted = await _db.insertSource(Source(
            type: SourceType.rss,
            title: title,
            url: url,
            folderId: folderId,
            createdAt: now + index++,
          ));
          added.add(inserted);
        } else {
          final name = _nonBlank(_attr(element, 'title')) ??
              _nonBlank(_attr(element, 'text'));
          await walk(element, name ?? folderName);
        }
      }
    }

    await walk(body, null);
    return OpmlImport(added: added, skipped: skipped);
  }

  /// Writes the current RSS subscriptions to [fileName] in [outputDir]
  /// (defaults to the temp directory), or returns null when there is nothing
  /// to export.
  Future<File?> createExport({Directory? outputDir}) async {
    final sources = await _db.getSources();
    final folders = await _db.getFolders();
    if (!sources.any((s) => s.type == SourceType.rss)) return null;
    final dir = outputDir ?? await getTemporaryDirectory();
    final file = File(p.join(dir.path, fileName));
    await file.writeAsString(buildOpml(sources, folders), flush: true);
    return file;
  }

  /// Builds an OPML 2.0 document with folders as nested outlines and feeds
  /// that are not in a folder directly under `<body>`. [XmlBuilder] escapes
  /// titles and URLs.
  static String buildOpml(List<Source> sources, List<Folder> folders) {
    final rss = sources.where((s) => s.type == SourceType.rss).toList()
      ..sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
    final orderedFolders = [...folders]
      ..sort(
          (a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
    final folderIds = {for (final folder in orderedFolders) folder.id};

    final builder = XmlBuilder();
    builder.processing('xml', 'version="1.0" encoding="UTF-8"');
    builder.element('opml', attributes: {'version': '2.0'}, nest: () {
      builder.element('head', nest: () {
        builder.element('title', nest: 'einkreader subscriptions');
      });
      builder.element('body', nest: () {
        for (final folder in orderedFolders) {
          final members = rss.where((s) => s.folderId == folder.id).toList();
          if (members.isEmpty) continue;
          builder.element('outline', attributes: {
            'text': folder.title,
            'title': folder.title,
          }, nest: () {
            for (final source in members) {
              _feedOutline(builder, source);
            }
          });
        }
        for (final source in rss) {
          if (source.folderId == null || !folderIds.contains(source.folderId)) {
            _feedOutline(builder, source);
          }
        }
      });
    });
    return builder.buildDocument().toXmlString(pretty: true, indent: '  ');
  }

  static void _feedOutline(XmlBuilder builder, Source source) {
    builder.element('outline', attributes: {
      'type': 'rss',
      'text': source.title,
      'title': source.title,
      'xmlUrl': source.url,
    });
  }

  /// OPML exports vary in attribute casing, so match names case-insensitively.
  static String? _attr(XmlElement element, String name) {
    for (final attribute in element.attributes) {
      if (attribute.name.local.toLowerCase() == name.toLowerCase()) {
        return attribute.value;
      }
    }
    return null;
  }

  static String? _nonBlank(String? value) {
    final trimmed = value?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  }

  static String? _categoryFolder(String? raw) {
    if (raw == null) return null;
    for (final entry in raw.split(',')) {
      final cleaned = entry.trim();
      if (cleaned.isEmpty) continue;
      final parts = cleaned
          .split('/')
          .map((part) => part.trim())
          .where((part) => part.isNotEmpty)
          .toList();
      if (parts.isNotEmpty) return parts.last;
    }
    return null;
  }

  static String _titleFromUrl(String url) {
    final host = Uri.tryParse(url)?.host ?? '';
    return host.isEmpty ? url : host;
  }
}
