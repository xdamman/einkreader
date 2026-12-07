import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:open_filex/open_filex.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../db/app_database.dart';
import '../services/app_log.dart';
import '../services/archive_store.dart';
import '../services/backup_service.dart';
import '../services/build_config.dart';
import '../services/opml_service.dart';
import '../services/sync_service.dart';
import '../services/update_service.dart';
import '../services/errors.dart';
import '../services/plugin_service.dart';
import '../services/profile_service.dart';
import '../widgets/notice.dart';
import '../widgets/profile_switcher.dart';
import '../widgets/reading_settings_panel.dart';
import '../widgets/relay_settings.dart';
import 'sources_screen.dart';

/// App settings: source management entry point, storage location, backup /
/// restore and developer tools. Accounts (Twitter, Nostr) are connected from
/// the Add source screen.
/// The settings areas, each its own screen one level down (Android-style):
/// the hub stays a calm list, and every section gets room to breathe.
enum SettingsSection {
  reading('Reading', 'Text size, font, margins, page turns',
      Icons.chrome_reader_mode_outlined),
  sources('Sources', 'Feeds and folders', Icons.rss_feed),
  plugins('Plugins', 'Twitter & Email', Icons.extension_outlined),
  profiles('Profiles', 'Nostr identities and switching',
      Icons.person_outline),
  relays('Nostr relays', 'Where shares are published', Icons.dns_outlined),
  storage('Storage', 'Where your library lives', Icons.folder_open),
  backup('Import & Export', 'Back up, restore and move subscriptions',
      Icons.import_export),
  developer('Developer', 'Debug tools and updates', Icons.code),
  advanced('Advanced', 'Relays, storage, developer', Icons.tune),
  about('About & contact', 'Email us, website, privacy, changelog',
      Icons.info_outline);

  final String title;
  final String subtitle;
  final IconData icon;
  const SettingsSection(this.title, this.subtitle, this.icon);
}

class SettingsScreen extends StatefulWidget {
  /// Injectable for tests; defaults to the real GitHub-backed checker.
  final UpdateService? updateService;

  /// Null shows the hub; a section shows that section's own screen.
  final SettingsSection? section;

  const SettingsScreen({super.key, this.updateService, this.section});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  bool _developerMode = false;
  bool _twitterPluginOn = false;
  bool _emailPluginOn = false;

  late final _updates = widget.updateService ?? UpdateService();
  UpdateInfo? _update;
  bool _checkingUpdate = false;

  /// Download progress as a whole percent while installing an update; null when
  /// not downloading. Updated in 5% steps so e-ink repaints stay discrete.
  int? _downloadPct;

  final _backupService = BackupService();
  final _opmlService = OpmlService();

  /// Separate flags so backing up only relabels its own button; both buttons
  /// are still disabled while either operation runs.
  bool _backingUp = false;
  bool _restoring = false;
  bool get _backupBusy => _backingUp || _restoring;

  /// OPML is small and local, so it has its own busy state away from backups.
  bool _exportingOpml = false;
  bool _importingOpml = false;
  bool get _opmlBusy => _exportingOpml || _importingOpml;

  /// 0..1 while backing up or restoring (zipping runs in the background).
  double? _backupProgress;
  LastBackup? _lastBackup;

  /// Where the offline archive currently lives, and whether that is a
  /// user-chosen folder (as opposed to the default app directory).
  String? _archiveDir;
  bool _customArchiveDir = false;
  bool _movingArchive = false;
  bool _tidying = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    final developerMode = await AppLogService.instance.isDeveloperModeEnabled();
    final archiveDir = await ArchiveStore.instance.baseDir();
    final twitterOn = await PluginService.instance.twitterOn;
    final emailOn = await PluginService.instance.emailOn;
    final lastBackup = await _backupService.lastBackup();
    if (!mounted) return;
    setState(() {
      _lastBackup = lastBackup;
      _developerMode = developerMode;
      _archiveDir = archiveDir;
      _customArchiveDir = prefs.getString(ArchiveStore.dirPrefKey) != null;
      _twitterPluginOn = twitterOn;
      _emailPluginOn = emailOn;
    });
    if (developerMode && _update == null) _checkForUpdate();
  }

  Future<void> _checkForUpdate() async {
    if (_checkingUpdate) return;
    setState(() => _checkingUpdate = true);
    try {
      final update = await _updates.check();
      if (!mounted) return;
      setState(() => _update = update);
    } catch (e) {
      if (mounted) _toast(friendlyError(e, doing: 'checking for updates'));
    } finally {
      if (mounted) setState(() => _checkingUpdate = false);
    }
  }

  /// Opens the release/APK URL in the browser (fallback when in-app install
  /// isn't available, e.g. no apk asset).
  Future<void> _openInBrowser() async {
    final url = _update?.apkUrl ?? _update?.releaseUrl;
    if (url == null) return;
    await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
  }

  /// Sideload-only: download the APK (with discrete progress) and hand it to the
  /// system installer, which prompts the user to confirm the update.
  Future<void> _downloadAndInstall() async {
    final update = _update;
    if (update == null || _downloadPct != null) return;
    setState(() => _downloadPct = 0);
    try {
      final path = await _updates.downloadApk(update, onProgress: (p) {
        final pct = (p * 100).floor();
        // Only repaint on a new 5% step — keeps e-ink refreshes discrete.
        if (_downloadPct == null || pct >= _downloadPct! + 5 || pct == 100) {
          setState(() => _downloadPct = pct);
        }
      });
      final result = await OpenFilex.open(path);
      if (result.type != ResultType.done && mounted) {
        _toast('Could not open installer: ${result.message}');
      }
    } catch (e) {
      if (mounted) _toast(friendlyError(e, doing: 'downloading the update'));
    } finally {
      if (mounted) setState(() => _downloadPct = null);
    }
  }

  Future<void> _backup() async {
    if (_opmlBusy) return;
    setState(() {
      _backingUp = true;
      _backupProgress = 0;
    });
    try {
      final file = await _backupService.createBackup(
          nowMs: DateTime.now().millisecondsSinceEpoch,
          onProgress: _onBackupProgress);
      if (!mounted) return;
      setState(() => _backupProgress = 1);
      final result = await Share.shareXFiles([XFile(file.path)],
          subject: 'einkreader backup', text: 'einkreader library backup');
      // Only a share the user backed out of doesn't count as a backup.
      if (result.status != ShareResultStatus.dismissed) {
        await _backupService.recordBackup(file);
        final last = await _backupService.lastBackup();
        if (mounted) setState(() => _lastBackup = last);
      }
    } catch (e) {
      if (mounted) _toast(friendlyError(e, doing: 'creating the backup'));
    } finally {
      if (mounted) {
        setState(() {
          _backingUp = false;
          _backupProgress = null;
        });
      }
    }
  }

  Future<void> _restore() async {
    if (_opmlBusy) return;
    final picked = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['zip'],
    );
    final path = picked?.files.single.path;
    if (path == null) return;

    if (!mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        shape: const RoundedRectangleBorder(side: BorderSide(width: 1.5)),
        title: const Text('Restore backup?'),
        content: const Text(
            'This replaces your current library — feeds, articles, highlights '
            'and downloaded content — with the backup. This cannot be undone.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel')),
          TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Restore')),
        ],
      ),
    );
    if (confirmed != true) return;

    setState(() {
      _restoring = true;
      _backupProgress = 0;
    });
    try {
      await _backupService.restoreBackup(File(path),
          onProgress: _onBackupProgress);
      if (!mounted) return;
      await _load();
      _toast('Backup restored');
    } catch (e) {
      if (mounted) _toast(friendlyError(e, doing: 'restoring the backup'));
    } finally {
      if (mounted) {
        setState(() {
          _restoring = false;
          _backupProgress = null;
        });
      }
    }
  }

  Future<void> _exportOpml() async {
    setState(() => _exportingOpml = true);
    try {
      final file = await _opmlService.createExport();
      if (!mounted) return;
      if (file == null) {
        _toast('No RSS feeds to export.');
        return;
      }
      await Share.shareXFiles([XFile(file.path)],
          subject: 'einkreader subscriptions',
          text: 'einkreader RSS subscriptions');
    } catch (e) {
      if (mounted) _toast(friendlyError(e, doing: 'exporting subscriptions'));
    } finally {
      if (mounted) setState(() => _exportingOpml = false);
    }
  }

  Future<void> _importOpml() async {
    // Stay busy while the system picker is open too, so a backup or restore
    // cannot run underneath a pending import.
    setState(() => _importingOpml = true);
    try {
      // Android's MimeTypeMap has no entry for .opml, so a custom filter
      // greys those files out (they look like "BIN"). Show everything and
      // check the extension here instead.
      final picked = await FilePicker.platform.pickFiles(type: FileType.any);
      if (!mounted) return;
      final path = picked?.files.single.path;
      if (path == null) return;
      final lowerPath = path.toLowerCase();
      if (!lowerPath.endsWith('.opml') && !lowerPath.endsWith('.xml')) {
        _toast('Choose an .opml or .xml file.');
        return;
      }
      final xml = await File(path).readAsString();
      final result = await _opmlService.importXml(xml);
      if (!mounted) return;
      if (result.added.isEmpty && result.skipped == 0) {
        _toast('No RSS feeds found in that file.');
      } else {
        final n = result.added.length;
        _toast('Added $n feed${n == 1 ? '' : 's'}, '
            'skipped ${result.skipped} already subscribed.');
      }
      unawaited(SyncService.instance.syncSources(result.added));
    } on FormatException {
      if (mounted) {
        _toast("That file doesn't look like an OPML subscription list.");
      }
    } catch (e) {
      if (mounted) _toast(friendlyError(e, doing: 'importing subscriptions'));
    } finally {
      if (mounted) setState(() => _importingOpml = false);
    }
  }

  /// Progress arrives in whole-percent steps; repaint only every 5% so the
  /// e-ink screen doesn't flash constantly.
  void _onBackupProgress(double value) {
    if (!mounted) return;
    final pct = (value * 100).round();
    final shown = ((_backupProgress ?? 0) * 100).round();
    if (pct == 100 || pct - shown >= 5) {
      setState(() => _backupProgress = value);
    }
  }

  /// Best-effort storage permission: Android 11+ needs "All files access" for
  /// raw paths outside the app; older versions use the legacy permission. The
  /// real authority is the write probe in [ArchiveStore.moveTo] — if writing
  /// works without any grant (e.g. an app-specific external dir), fine.
  Future<void> _requestStoragePermission() async {
    if (!Platform.isAndroid) return;
    var status = await Permission.manageExternalStorage.status;
    if (status.isGranted) return;
    status = await Permission.manageExternalStorage.request();
    if (status.isGranted) return;
    await Permission.storage.request();
  }

  Future<void> _moveArchive(String? path) async {
    if (SyncService.instance.isSyncing) {
      _toast('Wait for the current sync to finish first');
      return;
    }
    setState(() => _movingArchive = true);
    try {
      await ArchiveStore.instance.moveTo(path);
      await _load();
      _toast(path == null
          ? 'Library moved back to app storage'
          : 'Library moved');
    } catch (e) {
      _toast(friendlyError(e, doing: 'moving the library'));
    } finally {
      if (mounted) setState(() => _movingArchive = false);
    }
  }

  Future<void> _tidyArchive() async {
    if (SyncService.instance.isSyncing) {
      _toast('Wait for the current sync to finish first');
      return;
    }
    setState(() => _tidying = true);
    try {
      final moved = await ArchiveStore.instance.tidyArchive();
      final rewritten =
          await AppDatabase.instance.stripMonthFromImageRefs();
      _toast(moved == 0
          ? 'Archive already tidy'
          : 'Tidied: moved $moved files'
              '${rewritten > 0 ? ', updated $rewritten articles' : ''}');
    } catch (e) {
      _toast(friendlyError(e, doing: 'tidying the archive'));
    } finally {
      if (mounted) setState(() => _tidying = false);
    }
  }

  Future<void> _chooseArchiveDir() async {
    final path = await FilePicker.platform.getDirectoryPath(
      dialogTitle: 'Choose the library folder',
    );
    if (path == null) return;
    await _requestStoragePermission();
    await _moveArchive(path);
  }

  Widget _buildUpdateTile() {
    if (_checkingUpdate) {
      return const Text('Checking for updates…',
          style: TextStyle(fontSize: 14));
    }
    final update = _update;
    if (update == null) {
      return Align(
        alignment: Alignment.centerLeft,
        child: OutlinedButton(
          onPressed: _checkForUpdate,
          child: const Text('Check for updates'),
        ),
      );
    }
    if (!update.updateAvailable) {
      return Row(
        children: [
          Expanded(
            child: Text('Up to date (v${update.currentVersion})',
                style: const TextStyle(fontSize: 14)),
          ),
          TextButton(
              onPressed: _checkForUpdate, child: const Text('Check again')),
        ],
      );
    }

    final header = Text(
      'Update available: v${update.latestVersion}  '
      '(installed v${update.currentVersion})',
      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
    );

    // Play Store build: the store handles updates; don't offer a sideload path.
    if (!kSelfUpdateSupported) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          header,
          const SizedBox(height: 4),
          const Text('Update through the Play Store.',
              style: TextStyle(fontSize: 12, fontStyle: FontStyle.italic)),
        ],
      );
    }

    if (_downloadPct != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          header,
          const SizedBox(height: 8),
          Text('Downloading… $_downloadPct%',
              style: const TextStyle(fontSize: 14)),
        ],
      );
    }

    final canInstall = update.apkUrl != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        header,
        const SizedBox(height: 8),
        OutlinedButton.icon(
          icon: const Icon(Icons.download),
          label: Text(canInstall ? 'Download & install' : 'Open release page'),
          onPressed: canInstall ? _downloadAndInstall : _openInBrowser,
        ),
        const SizedBox(height: 4),
        Text(
          canInstall
              ? 'Downloads and launches the installer; you confirm the update.'
              : 'Opens the release page in the browser.',
          style: const TextStyle(fontSize: 12, fontStyle: FontStyle.italic),
        ),
      ],
    );
  }

  void _toast(String message) {
    if (!mounted) return;
    showNotice(context, message);
  }

  @override
  Widget build(BuildContext context) {
    final section = widget.section;
    if (section == null) return _hub(context);
    return Scaffold(
      appBar: AppBar(title: Text(section.title)),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: switch (section) {
            SettingsSection.reading => [const ReadingSettingsPanel()],
            SettingsSection.sources => _sourcesSection(),
            SettingsSection.plugins => _pluginsSection(),
            SettingsSection.profiles => _profilesSection(),
            SettingsSection.relays => _relaysSection(),
            SettingsSection.storage => _storageSection(),
            SettingsSection.backup => _backupSection(),
            SettingsSection.developer => _developerSection(),
            SettingsSection.about => _aboutSection(),
            SettingsSection.advanced => [
                for (final sub in _advancedSections)
                  ListTile(
                    contentPadding:
                        const EdgeInsets.symmetric(vertical: 4),
                    leading: Icon(sub.icon, size: 24),
                    title: Text(sub.title,
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w600)),
                    subtitle: Text(sub.subtitle,
                        style: const TextStyle(fontSize: 13)),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () async {
                      await Navigator.of(context).push(MaterialPageRoute(
                          builder: (_) => SettingsScreen(section: sub)));
                      _load();
                    },
                  ),
              ],
          },
        ),
      ),
    );
  }

  /// Everyday sections up front; relays, storage and developer live one
  /// level deeper under Advanced — most readers never need them.
  static const _mainSections = [
    SettingsSection.reading,
    SettingsSection.sources,
    SettingsSection.plugins,
    SettingsSection.profiles,
    SettingsSection.backup,
    SettingsSection.advanced,
    SettingsSection.about,
  ];

  List<SettingsSection> get _advancedSections => [
        SettingsSection.relays,
        if (kCustomStorageSupported) SettingsSection.storage,
        SettingsSection.developer,
      ];

  Widget _hub(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        children: [
          for (final section in _mainSections)
            ListTile(
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 20, vertical: 6),
              leading: Icon(section.icon, size: 26),
              title: Text(section.title,
                  style: const TextStyle(
                      fontSize: 17, fontWeight: FontWeight.w600)),
              subtitle: Text(section.subtitle,
                  style: const TextStyle(fontSize: 13)),
              trailing: const Icon(Icons.chevron_right),
              onTap: () async {
                // Sources IS its own manager screen — no in-between stop.
                await Navigator.of(context).push(MaterialPageRoute(
                    builder: (_) => section == SettingsSection.sources
                        ? const SourcesScreen()
                        : SettingsScreen(section: section)));
                _load();
              },
            ),
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 24, 20, 24),
            child: Text(
              'einkreader — a minimal offline reader for e-ink devices.\n'
              'All content is stored on this device.',
              style: TextStyle(fontSize: 13, fontStyle: FontStyle.italic),
            ),
          ),
        ],
      ),
    );
  }

  /// Who makes the app and how to reach them (Play requires an in-app
  /// contact with an email address).
  static const contactEmail = 'einkreader@collective.email';

  List<Widget> _aboutSection() {
    Widget link(IconData icon, String label, String url) => ListTile(
          contentPadding: EdgeInsets.zero,
          leading: Icon(icon),
          title: Text(label, style: const TextStyle(fontSize: 16)),
          onTap: () => launchUrl(Uri.parse(url),
              mode: LaunchMode.externalApplication),
        );
    return [
      const Text(
        'einkreader is a calm reader for e-ink devices: the articles, '
        'newsletters and bookmarks you choose, downloaded for offline '
        'reading. Made by Xavier Damman.',
        style: TextStyle(fontSize: 14),
      ),
      const SizedBox(height: 12),
      link(Icons.mail_outline, 'Contact: $contactEmail',
          'mailto:$contactEmail?subject=einkreader'),
      link(Icons.public, 'einkreader.app', 'https://einkreader.app'),
      link(Icons.history, 'Changelog', 'https://einkreader.app/changelog'),
      link(Icons.lock_outline, 'Privacy policy',
          'https://einkreader.app/privacy'),
      const SizedBox(height: 12),
      FutureBuilder<PackageInfo>(
        future: PackageInfo.fromPlatform(),
        builder: (context, snapshot) => Text(
          snapshot.hasData ? 'Version ${snapshot.data!.version}' : '',
          style: const TextStyle(fontSize: 13),
        ),
      ),
    ];
  }

  List<Widget> _sourcesSection() => [
        const Text(
          'Manage your feeds and organize them into folders.',
          style: TextStyle(fontSize: 14),
        ),
        const SizedBox(height: 12),
        OutlinedButton.icon(
          icon: const Icon(Icons.rss_feed),
          label: const Text('Manage sources'),
          onPressed: () => Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => const SourcesScreen())),
        ),
      ];

  List<Widget> _pluginsSection() => [
        const Text(
          'Plugins let you add sources or channels to share content. '
          'They run on our servers.',
          style: TextStyle(fontSize: 14),
        ),
        const SizedBox(height: 12),
        _PluginCard(
          title: '@ Twitter',
          description: 'Sync your bookmarks as a source · share '
              'highlights as tweets & quote-tweets',
          enabled: true,
          on: _twitterPluginOn,
          onChanged: (v) async {
            await PluginService.instance.setTwitterOn(v);
            _load();
          },
        ),
        const SizedBox(height: 10),
        _PluginCard(
          title: '✉ Email',
          description: 'Send anything to your @einkreader.app address '
              'to read it · one-tap shares from your address',
          enabled: true,
          on: _emailPluginOn,
          onChanged: (v) async {
            await PluginService.instance.setEmailOn(v);
            _load();
          },
        ),
      ];

  List<Widget> _profilesSection() => [
        const Text(
          'Reading and sharing happen as the active profile. Long-press '
          'the profile icon on the home screen to switch quickly.',
          style: TextStyle(fontSize: 14),
        ),
        const SizedBox(height: 8),
        FutureBuilder(
          future: ProfileService.instance.profileSummaries(),
          builder: (context, snapshot) {
            final summaries = snapshot.data ?? const <ProfileSummary>[];
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final summary in summaries)
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(summary.active
                        ? Icons.radio_button_checked
                        : Icons.radio_button_unchecked),
                    title: Text(summary.name.isNotEmpty
                        ? summary.name
                        : (summary.hasIdentity
                            ? 'Unnamed profile'
                            : 'Empty profile')),
                    onTap: summary.active
                        ? null
                        : () async {
                            await ProfileService.instance
                                .switchTo(summary.id);
                            _load();
                            setState(() {});
                          },
                  ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.person_add_outlined),
                  label: const Text('Add profile'),
                  onPressed: () async {
                    await showAddProfileDialog(context);
                    setState(() {});
                  },
                ),
              ],
            );
          },
        ),
      ];

  List<Widget> _relaysSection() => const [RelaySettings()];

  List<Widget> _storageSection() => [
        const Text(
          'Where your offline library (article files and images) is '
          'stored. Choose a folder outside the app — for example one '
          'synced by Syncthing — to mirror it to your other devices. '
          'The reading database itself stays in app storage.',
          style: TextStyle(fontSize: 14),
        ),
        const SizedBox(height: 8),
        const Text(
          'Everything is stored as plain Markdown files in a clear '
          'directory structure — a folder per year, then per source '
          '(so archiving a year is moving one folder), a favorites '
          'copy, and a single highlights.md — easy to back up, '
          'restore and browse with any application. highlights.md '
          'works both ways: highlights added to it with any editor '
          'are imported into the app on the next sync.',
          style: TextStyle(fontSize: 14),
        ),
        const SizedBox(height: 12),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Text(
                _archiveDir == null
                    ? 'Current folder: …'
                    : 'Current folder: $_archiveDir'
                        '${_customArchiveDir ? '' : ' (app storage)'}',
                style:
                    const TextStyle(fontSize: 13, fontFamily: 'monospace'),
              ),
            ),
            IconButton(
              tooltip: 'Open folder',
              icon: const Icon(Icons.open_in_new),
              onPressed: _archiveDir == null
                  ? null
                  : () => OpenFilex.open(_archiveDir!),
            ),
          ],
        ),
        const SizedBox(height: 12),
        OutlinedButton.icon(
          icon: const Icon(Icons.folder_open),
          label: Text(_movingArchive ? 'Moving…' : 'Choose folder'),
          onPressed: _movingArchive ? null : _chooseArchiveDir,
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          icon: const Icon(Icons.cleaning_services_outlined),
          label: Text(_tidying ? 'Tidying…' : 'Tidy archive'),
          onPressed: _tidying ? null : _tidyArchive,
        ),
        const SizedBox(height: 4),
        const Text(
          'Folds older year/month folders into the year/source '
          'layout and collects stray year folders left next to the '
          'archive by earlier versions.',
          style: TextStyle(fontSize: 12, fontStyle: FontStyle.italic),
        ),
        if (_customArchiveDir) ...[
          const SizedBox(height: 8),
          OutlinedButton.icon(
            icon: const Icon(Icons.undo),
            label: const Text('Move back to app storage'),
            onPressed: _movingArchive ? null : () => _moveArchive(null),
          ),
        ],
      ];

  List<Widget> _backupSection() => [
        const Text(
          'Save your whole library (feeds, articles, highlights and '
          'downloaded content) to a file you can keep in Google Drive, then '
          'restore it after reinstalling.',
          style: TextStyle(fontSize: 14),
        ),
        const SizedBox(height: 8),
        Text(SettingsScreenLabels.lastBackup(_lastBackup),
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
        const SizedBox(height: 12),
        OutlinedButton.icon(
          icon: const Icon(Icons.backup_outlined),
          label: Text(_backingUp ? 'Backing up…' : 'Back up now'),
          onPressed: _backupBusy || _opmlBusy ? null : _backup,
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          icon: const Icon(Icons.restore),
          label: Text(_restoring ? 'Restoring…' : 'Restore from backup'),
          onPressed: _backupBusy || _opmlBusy ? null : _restore,
        ),
        if (_backupProgress != null) ...[
          const SizedBox(height: 16),
          LinearProgressIndicator(
            value: _backupProgress,
            minHeight: 8,
            color: Colors.black,
            backgroundColor: Colors.black12,
          ),
          const SizedBox(height: 6),
          Text(
            _backupProgress! >= 1 && _backingUp
                ? 'Backup ready, choose where to save it.'
                : '${_backingUp ? 'Backing up' : 'Restoring'}… '
                    '${(_backupProgress! * 100).round()}%',
            style: const TextStyle(fontSize: 14),
          ),
        ],
        const SizedBox(height: 24),
        const Divider(),
        const SizedBox(height: 12),
        const Text('Subscriptions (OPML)',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
        const SizedBox(height: 6),
        const Text(
            "Move your RSS feeds to and from other reader apps. Folders are "
            "kept; X and Nostr sources aren't included.",
            style: TextStyle(fontSize: 14)),
        const SizedBox(height: 12),
        OutlinedButton.icon(
          icon: const Icon(Icons.upload_file),
          label: Text(_exportingOpml ? 'Exporting…' : 'Export subscriptions'),
          onPressed: _backupBusy || _opmlBusy ? null : _exportOpml,
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          icon: const Icon(Icons.file_open),
          label: Text(_importingOpml ? 'Importing…' : 'Import subscriptions'),
          onPressed: _backupBusy || _opmlBusy ? null : _importOpml,
        ),
      ];

  List<Widget> _developerSection() => [
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Developer mode'),
          subtitle: const Text('Show the Debug tab on the reader screen.'),
          value: _developerMode,
          onChanged: (value) async {
            setState(() => _developerMode = value);
            await AppLogService.instance.setDeveloperModeEnabled(value);
            if (value) _checkForUpdate();
          },
        ),
        if (_developerMode) ...[
          const SizedBox(height: 8),
          _buildUpdateTile(),
        ],
      ];
}

/// A plugin card: capabilities in plain words and an on/off toggle.
class _PluginCard extends StatelessWidget {
  final String title;
  final String description;
  final bool enabled;
  final bool on;
  final ValueChanged<bool> onChanged;

  const _PluginCard({
    required this.title,
    required this.description,
    required this.enabled,
    required this.on,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        border: Border.all(width: 1.5),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: const TextStyle(
                        fontSize: 15, fontWeight: FontWeight.w700)),
                const SizedBox(height: 4),
                Text(description, style: const TextStyle(fontSize: 12.5)),
              ],
            ),
          ),
          Switch(
            value: on && enabled,
            onChanged: enabled ? onChanged : null,
          ),
        ],
      ),
    );
  }
}

/// Text helpers for the settings screen, public so they can be tested.
class SettingsScreenLabels {
  static String _size(int bytes) {
    if (bytes < 1024 * 1024) return '${(bytes / 1024).ceil()} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  /// "Last backup: today at 14:05 (12.3 MB)".
  static String lastBackup(LastBackup? last, {DateTime? now}) {
    if (last == null) return 'No backup yet.';
    now ??= DateTime.now();
    final at = last.at;
    final time = DateFormat.Hm().format(at);
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(at.year, at.month, at.day);
    final daysAgo = today.difference(day).inDays;
    final when = switch (daysAgo) {
      0 => 'today at $time',
      1 => 'yesterday at $time',
      _ => '${DateFormat('d MMM yyyy').format(at)} at $time',
    };
    final size = last.bytes > 0 ? ' (${_size(last.bytes)})' : '';
    return 'Last backup: $when$size';
  }
}
