// In-app updates: what the server says, and the pure decisions made from it.
//
// Everything in this file is free of I/O so it can be unit tested
// (test/unit/app_update_logic_test.dart).

/// `GET /app-updates/check` → `data`.
class AppUpdateInfo {
  const AppUpdateInfo({
    required this.packageName,
    required this.installedVersionCode,
    required this.updateAvailable,
    required this.forceUpdate,
    this.latestVersion,
    this.versionCode,
    this.minimumSupportedVersionCode,
    this.releaseNotes,
    this.downloadUrl,
    this.sha256,
    this.fileSize,
    this.publishedAt,
  });

  final String packageName;
  final int? installedVersionCode;
  final bool updateAvailable;
  final bool forceUpdate;

  /// The new version's name, e.g. `1.0.5`.
  final String? latestVersion;

  /// The new version's `versionCode`.
  final int? versionCode;
  final int? minimumSupportedVersionCode;
  final String? releaseNotes;

  /// Host-relative (`/api/v1/...`); see [resolveDownloadUri].
  final String? downloadUrl;
  final String? sha256;
  final int? fileSize;
  final DateTime? publishedAt;

  factory AppUpdateInfo.fromJson(Map<String, dynamic> json) => AppUpdateInfo(
        packageName: json['package_name'] as String? ?? '',
        installedVersionCode: _int(json['installed_version_code']),
        updateAvailable: json['update_available'] as bool? ?? false,
        forceUpdate: json['force_update'] as bool? ?? false,
        latestVersion: _text(json['latest_version']),
        versionCode: _int(json['version_code']),
        minimumSupportedVersionCode:
            _int(json['minimum_supported_version_code']),
        releaseNotes: _text(json['release_notes']),
        downloadUrl: _text(json['download_url']),
        sha256: _text(json['sha256']),
        fileSize: _int(json['file_size']),
        publishedAt: DateTime.tryParse(json['published_at'] as String? ?? ''),
      );

  static int? _int(Object? v) => switch (v) {
        final int i => i,
        final num n => n.toInt(),
        final String s => int.tryParse(s),
        _ => null,
      };

  static String? _text(Object? v) =>
      v is String && v.trim().isNotEmpty ? v : null;
}

/// What the app should do about an [AppUpdateInfo].
enum UpdateKind {
  /// Nothing to offer (or nothing we could download).
  none,

  /// A dismissible prompt.
  optional,

  /// The blocking screen: this version may no longer be used.
  mandatory,
}

/// A "Later" tap: the version it was for, and until when it holds.
class UpdateSnooze {
  const UpdateSnooze({required this.versionCode, required this.until});

  final int versionCode;
  final DateTime until;

  bool covers(int? versionCode, DateTime now) =>
      versionCode != null &&
      versionCode == this.versionCode &&
      now.isBefore(until);
}

/// How long "Later" keeps an optional update from being offered again.
const updateSnoozeDuration = Duration(hours: 24);

/// How often a resume may check, when nothing asks for sooner.
const updateCheckInterval = Duration(minutes: 30);

/// Decides between no prompt, an optional prompt and the blocking screen.
///
/// Never offers what it cannot deliver: no download URL, or a "new" version
/// that is not newer than [installedVersionCode] (a stale answer), is [none].
/// Mandatory when the server forces it or the installed build is below the
/// minimum it still supports; "Later" cannot snooze that.
UpdateKind decideUpdate(
  AppUpdateInfo? info, {
  required int installedVersionCode,
  UpdateSnooze? snooze,
  DateTime? now,
}) {
  if (info == null || !info.updateAvailable) return UpdateKind.none;
  final target = info.versionCode;
  if (target == null || target <= installedVersionCode) return UpdateKind.none;
  if (info.downloadUrl == null) return UpdateKind.none;

  final min = info.minimumSupportedVersionCode;
  if (info.forceUpdate || (min != null && installedVersionCode < min)) {
    return UpdateKind.mandatory;
  }
  if (snooze != null && snooze.covers(target, now ?? DateTime.now())) {
    return UpdateKind.none;
  }
  return UpdateKind.optional;
}

/// Whether a check should go to the server now.
///
/// Startup ([force]), a pending `APP_UPDATE` push and a mandatory update on
/// screen always check; anything else waits out [updateCheckInterval].
bool shouldCheckNow({
  required DateTime now,
  DateTime? lastCheck,
  bool force = false,
  bool pushPending = false,
  bool mandatoryShowing = false,
  Duration interval = updateCheckInterval,
}) {
  if (force || pushPending || mandatoryShowing || lastCheck == null) {
    return true;
  }
  return now.difference(lastCheck) >= interval;
}

/// Turns the check's `download_url` into the URL to fetch.
///
/// The server sends a host-relative path (`/api/v1/app-updates/...`). It is
/// resolved against the API's origin, not appended to [apiBaseUrl]. When the
/// API is served under a path prefix (`https://host/crm/api/v1/`) and the
/// server left that prefix off, the prefix is put back, so the download goes
/// to the same place every other request does. An absolute URL is used as is.
Uri resolveDownloadUri(String apiBaseUrl, String downloadUrl) {
  final target = Uri.parse(downloadUrl.trim());
  if (target.hasScheme) return target;

  final base = Uri.parse(apiBaseUrl);
  var path = target.path;
  if (path.startsWith('/')) {
    final basePath = base.path;
    final apiAt = basePath.lastIndexOf('/api/');
    final prefix = apiAt > 0 ? basePath.substring(0, apiAt) : '';
    if (prefix.isNotEmpty &&
        path.startsWith('/api/') &&
        !path.startsWith('$prefix/')) {
      path = '$prefix$path';
    }
  }
  return base.resolveUri(
    Uri(path: path, query: target.hasQuery ? target.query : null),
  );
}

/// The total size from a `Content-Range: bytes 100-999/1000` header, or null
/// when it is absent or the total is `*`.
int? totalFromContentRange(String? header) {
  if (header == null) return null;
  final slash = header.lastIndexOf('/');
  if (slash < 0) return null;
  return int.tryParse(header.substring(slash + 1).trim());
}

/// Case- and whitespace-insensitive SHA-256 comparison.
bool checksumMatches(String actual, String expected) =>
    actual.trim().toLowerCase() == expected.trim().toLowerCase();

/// `12.4 MB` for a progress line.
String formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}
