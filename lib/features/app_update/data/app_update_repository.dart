import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../../core/config/app_config.dart';
import '../../../core/errors/api_exceptions.dart';
import '../../../core/network/api_client.dart';
import '../../../core/network/api_client_provider.dart';
import '../../../core/network/api_endpoints.dart';
import '../domain/app_update_info.dart';

/// Events the server records about an update (`POST /app-updates/events`).
enum AppUpdateEvent {
  promptShown('prompt_shown'),
  promptDismissed('prompt_dismissed'),
  downloadCompleted('download_completed'),
  downloadFailed('download_failed'),
  checksumFailed('checksum_failed'),
  installStarted('install_started'),
  installFailed('install_failed');

  const AppUpdateEvent(this.wire);
  final String wire;
}

/// Why a download did not produce an installable APK.
enum DownloadFailure {
  /// The server withdrew the release (`APP_RELEASE_NOT_AVAILABLE`): check
  /// again rather than retry.
  withdrawn,

  /// 410: the file is gone from the server.
  missing,

  /// The bytes did not match the published SHA-256.
  checksum,

  /// Network, storage or anything else; worth another try.
  other,
}

class AppUpdateDownloadException implements Exception {
  const AppUpdateDownloadException(this.failure, this.message);

  final DownloadFailure failure;
  final String message;

  @override
  String toString() => 'AppUpdateDownloadException(${failure.name}: $message)';
}

/// Talks to `/app-updates/*` through the app's one [ApiClient] and keeps the
/// downloaded APK in `<cache>/app_update/`.
class AppUpdateRepository {
  AppUpdateRepository(this._api, {Future<Directory> Function()? cacheDir})
    : _cacheDir = cacheDir ?? getApplicationCacheDirectory;

  final ApiClient _api;
  final Future<Directory> Function() _cacheDir;

  static const _maxAttempts = 3;

  /// Asks the server what is published. Calling it also records the
  /// installed version server-side, which is how an install is confirmed.
  ///
  /// Null when there is nothing to say: the app is not registered on the
  /// server yet (`APP_NOT_FOUND`) or the check is rate-limited. Both are
  /// normal and stay silent. Anything else throws.
  Future<AppUpdateInfo?> check({
    required String packageName,
    required int versionCode,
    required String versionName,
  }) async {
    try {
      final res = await _api.get<Map<String, dynamic>>(
        ApiEndpoints.appUpdateCheck,
        queryParameters: {
          'package_name': packageName,
          'version_code': versionCode,
          'version_name': versionName,
        },
      );
      final data = res.data;
      return data == null ? null : AppUpdateInfo.fromJson(data);
    } on ApiException catch (e) {
      if (e.code == 'APP_NOT_FOUND' ||
          e.statusCode == 404 ||
          e.statusCode == 429) {
        return null;
      }
      rethrow;
    }
  }

  /// Fire-and-forget. A lost event is not worth a single frame of the UI.
  void report(
    AppUpdateEvent event, {
    required String packageName,
    required int? versionCode,
    required int installedVersionCode,
    String? detail,
  }) {
    unawaited(
      _api
          .post<Object?>(
            ApiEndpoints.appUpdateEvents,
            data: {
              'package_name': packageName,
              'event': event.wire,
              'version_code': versionCode,
              'installed_version_code': installedVersionCode,
              'detail': detail,
            },
          )
          .then<void>((_) {})
          .catchError((Object e) {
            debugPrint('[UPDATE] Could not report ${event.wire}: $e');
          }),
    );
  }

  /// Downloads [info]'s APK, verifies it and returns the file to install.
  ///
  /// Writes to `<pkg>-<versionCode>.apk.part`, resuming with `Range` when a
  /// partial file is there, retrying up to three times with backoff. Only a
  /// file whose SHA-256 matches is renamed to `.apk`; a mismatch deletes it
  /// and throws [DownloadFailure.checksum]. Other versions' files in the
  /// folder are removed first. An already verified `.apk` is reused.
  Future<File> download(
    AppUpdateInfo info, {
    void Function(int received, int? total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    final versionCode = info.versionCode;
    final downloadUrl = info.downloadUrl;
    if (versionCode == null || downloadUrl == null) {
      throw const AppUpdateDownloadException(
        DownloadFailure.withdrawn,
        'No download for this release.',
      );
    }

    final dir = Directory(p.join((await _cacheDir()).path, 'app_update'));
    await dir.create(recursive: true);
    final name = '${info.packageName}-$versionCode';
    final apk = File(p.join(dir.path, '$name.apk'));
    final part = File(p.join(dir.path, '$name.apk.part'));
    await _removeOthers(dir, keep: {apk.path, part.path});

    // Verified on an earlier run (the app may have been restarted by the
    // install-permission switch). Checked again: the cache is writable.
    if (await apk.exists()) {
      if (await _verified(apk, info.sha256, null)) {
        onProgress?.call(await apk.length(), await apk.length());
        return apk;
      }
      await apk.delete();
    }

    final url = resolveDownloadUri(AppConfig.apiBaseUrl, downloadUrl);
    String? headerChecksum;

    for (var attempt = 1; ; attempt++) {
      try {
        headerChecksum = await _fetch(
          url.toString(),
          part,
          info,
          onProgress: onProgress,
          cancelToken: cancelToken,
        );
        break;
      } on AppUpdateDownloadException catch (e) {
        if (e.failure != DownloadFailure.other || attempt >= _maxAttempts) {
          rethrow;
        }
      } on DioException catch (e) {
        if (CancelToken.isCancel(e)) rethrow;
        if (attempt >= _maxAttempts) {
          throw AppUpdateDownloadException(
            DownloadFailure.other,
            e.message ?? 'Network error.',
          );
        }
      } on IOException catch (e) {
        // A dropped socket mid-stream, or a storage error writing the part.
        if (attempt >= _maxAttempts) {
          throw AppUpdateDownloadException(DownloadFailure.other, '$e');
        }
      }
      debugPrint('[UPDATE] Download attempt $attempt failed; retrying.');
      await Future<void>.delayed(Duration(seconds: 2 << (attempt - 1)));
    }

    if (!await _verified(part, info.sha256, headerChecksum)) {
      await _deleteQuietly(part);
      throw const AppUpdateDownloadException(
        DownloadFailure.checksum,
        'The download was damaged.',
      );
    }
    return part.rename(apk.path);
  }

  /// One request. Returns the `X-Checksum-SHA256` header, if any.
  Future<String?> _fetch(
    String url,
    File part,
    AppUpdateInfo info, {
    void Function(int received, int? total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    var offset = await part.exists() ? await part.length() : 0;
    final res = await _api.getStream(
      url,
      headers: offset > 0 ? {'Range': 'bytes=$offset-'} : null,
      cancelToken: cancelToken,
      receiveTimeout: const Duration(seconds: 60),
    );
    final body = res.data;
    final status = res.statusCode ?? 0;

    if (status == 416) {
      // Our partial file is not a prefix of what the server holds now.
      await _drain(body);
      await _deleteQuietly(part);
      throw const AppUpdateDownloadException(
        DownloadFailure.other,
        'Restarting the download.',
      );
    }
    if (status != 200 && status != 206) {
      final code = await _errorCode(body);
      if (status == 404 || code == 'APP_RELEASE_NOT_AVAILABLE') {
        throw AppUpdateDownloadException(
          DownloadFailure.withdrawn,
          code ?? 'Not found.',
        );
      }
      if (status == 410) {
        throw const AppUpdateDownloadException(
          DownloadFailure.missing,
          'The update file is no longer on the server.',
        );
      }
      throw AppUpdateDownloadException(
        DownloadFailure.other,
        'Server answered $status${code == null ? '' : ' ($code)'}.',
      );
    }
    if (body == null) {
      throw const AppUpdateDownloadException(
        DownloadFailure.other,
        'Empty response.',
      );
    }

    if (status == 200) offset = 0; // the server ignored Range: start over
    final length = int.tryParse(res.headers.value('content-length') ?? '');
    final total =
        totalFromContentRange(res.headers.value('content-range')) ??
        (length != null ? offset + length : info.fileSize);

    final sink = part.openWrite(
      mode: offset > 0 ? FileMode.writeOnlyAppend : FileMode.writeOnly,
    );
    var received = offset;
    onProgress?.call(received, total);
    try {
      await for (final chunk in body.stream) {
        sink.add(chunk);
        received += chunk.length;
        onProgress?.call(received, total);
      }
    } finally {
      await sink.flush();
      await sink.close();
    }
    if (total != null && received < total) {
      throw const AppUpdateDownloadException(
        DownloadFailure.other,
        'The download stopped early.',
      );
    }
    return res.headers.value('x-checksum-sha256');
  }

  /// The published checksum wins; the response header is the fallback. With
  /// neither, the file is refused: the server always publishes one, so its
  /// absence means something between here and the server is wrong.
  Future<bool> _verified(File file, String? published, String? header) async {
    final expected = published ?? header;
    if (expected == null || expected.isEmpty) return false;
    return checksumMatches(await sha256OfFile(file), expected);
  }

  static Future<void> _removeOthers(
    Directory dir, {
    required Set<String> keep,
  }) async {
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is File && !keep.contains(entity.path)) {
          await _deleteQuietly(entity);
        }
      }
    } on FileSystemException {
      // Cleanup is best effort.
    }
  }

  static Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      // Best effort.
    }
  }

  static Future<void> _drain(ResponseBody? body) async {
    if (body == null) return;
    try {
      await body.stream.drain<void>();
    } catch (_) {}
  }

  /// `error.code` from an envelope delivered as a stream. Reads at most
  /// 64 KB: an error body is small, and a mislabelled APK is not.
  static Future<String?> _errorCode(ResponseBody? body) async {
    if (body == null) return null;
    try {
      final bytes = <int>[];
      await for (final chunk in body.stream) {
        bytes.addAll(chunk);
        if (bytes.length > 64 * 1024) break;
      }
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is Map<String, dynamic>) {
        final error = decoded['error'];
        if (error is Map<String, dynamic>) return error['code'] as String?;
      }
    } catch (_) {
      // Not an envelope.
    }
    return null;
  }
}

/// Lower-case hex SHA-256 of [file], streamed so a large APK is never held in
/// memory.
Future<String> sha256OfFile(File file) async =>
    (await sha256.bind(file.openRead()).first).toString();

final appUpdateRepositoryProvider = Provider<AppUpdateRepository>(
  (ref) => AppUpdateRepository(ref.watch(apiClientProvider)),
);
