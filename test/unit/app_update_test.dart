import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zebu_call_tracker/core/network/api_client.dart';
import 'package:zebu_call_tracker/core/platform/native_call_bridge.dart';
import 'package:zebu_call_tracker/features/app_update/data/app_update_repository.dart';
import 'package:zebu_call_tracker/features/app_update/domain/app_update_info.dart';
import 'package:zebu_call_tracker/features/auth/data/auth_repository.dart';
import 'package:zebu_call_tracker/features/auth/domain/session.dart';

AppUpdateInfo _info({
  bool available = true,
  bool force = false,
  int? versionCode = 6,
  int? minimum,
  String? downloadUrl = '/api/v1/app-updates/download?package_name=pkg',
  String? sha,
  int? size,
}) =>
    AppUpdateInfo(
      packageName: 'pkg',
      installedVersionCode: 5,
      updateAvailable: available,
      forceUpdate: force,
      latestVersion: '1.0.5',
      versionCode: versionCode,
      minimumSupportedVersionCode: minimum,
      downloadUrl: downloadUrl,
      sha256: sha,
      fileSize: size,
    );

void main() {
  group('AppUpdateInfo.fromJson', () {
    test('reads the server shape', () {
      final info = AppUpdateInfo.fromJson({
        'package_name': 'in.mynt.zebu_call_tracker',
        'installed_version_code': 5,
        'update_available': true,
        'force_update': false,
        'latest_version': '1.0.5',
        'version_code': 6,
        'minimum_supported_version_code': 4,
        'release_notes': 'Fixes',
        'download_url': '/api/v1/app-updates/download?package_name=x',
        'sha256': 'ABC',
        'file_size': 1234,
        'published_at': '2026-11-30T10:00:00Z',
      });
      expect(info.updateAvailable, isTrue);
      expect(info.versionCode, 6);
      expect(info.minimumSupportedVersionCode, 4);
      expect(info.fileSize, 1234);
      expect(info.publishedAt, DateTime.utc(2026, 11, 30, 10));
    });

    test('tolerates nulls and blanks', () {
      final info = AppUpdateInfo.fromJson({
        'package_name': 'p',
        'update_available': false,
        'force_update': false,
        'latest_version': null,
        'release_notes': '  ',
        'published_at': null,
      });
      expect(info.versionCode, isNull);
      expect(info.releaseNotes, isNull);
      expect(info.publishedAt, isNull);
    });
  });

  group('decideUpdate', () {
    test('nothing when the server has nothing', () {
      expect(decideUpdate(null, installedVersionCode: 5), UpdateKind.none);
      expect(
        decideUpdate(_info(available: false), installedVersionCode: 5),
        UpdateKind.none,
      );
    });

    test('optional for a newer build', () {
      expect(decideUpdate(_info(), installedVersionCode: 5), UpdateKind.optional);
    });

    test('never offers a build that is not newer (stale answer)', () {
      expect(decideUpdate(_info(), installedVersionCode: 6), UpdateKind.none);
      expect(
        decideUpdate(_info(force: true), installedVersionCode: 7),
        UpdateKind.none,
      );
    });

    test('never offers what cannot be downloaded', () {
      expect(
        decideUpdate(_info(downloadUrl: null, force: true), installedVersionCode: 5),
        UpdateKind.none,
      );
      expect(
        decideUpdate(_info(versionCode: null), installedVersionCode: 5),
        UpdateKind.none,
      );
    });

    test('mandatory when forced or below the minimum supported build', () {
      expect(
        decideUpdate(_info(force: true), installedVersionCode: 5),
        UpdateKind.mandatory,
      );
      expect(
        decideUpdate(_info(minimum: 6), installedVersionCode: 5),
        UpdateKind.mandatory,
      );
      expect(
        decideUpdate(_info(minimum: 5), installedVersionCode: 5),
        UpdateKind.optional,
      );
    });

    test('"Later" hides that version until it expires, never a mandatory one',
        () {
      final now = DateTime(2026, 12, 1, 9);
      final snooze = UpdateSnooze(
        versionCode: 6,
        until: now.add(const Duration(hours: 1)),
      );
      expect(
        decideUpdate(_info(), installedVersionCode: 5, snooze: snooze, now: now),
        UpdateKind.none,
      );
      expect(
        decideUpdate(
          _info(),
          installedVersionCode: 5,
          snooze: snooze,
          now: now.add(const Duration(hours: 2)),
        ),
        UpdateKind.optional,
      );
      expect(
        decideUpdate(_info(versionCode: 7), installedVersionCode: 5, snooze: snooze, now: now),
        UpdateKind.optional,
      );
      expect(
        decideUpdate(_info(force: true), installedVersionCode: 5, snooze: snooze, now: now),
        UpdateKind.mandatory,
      );
    });
  });

  group('shouldCheckNow', () {
    final now = DateTime(2026, 12, 1, 9);
    final recent = now.subtract(const Duration(minutes: 5));

    test('first check and forced checks always go', () {
      expect(shouldCheckNow(now: now), isTrue);
      expect(shouldCheckNow(now: now, lastCheck: recent, force: true), isTrue);
    });

    test('throttles resumes to the interval', () {
      expect(shouldCheckNow(now: now, lastCheck: recent), isFalse);
      expect(
        shouldCheckNow(
          now: now,
          lastCheck: now.subtract(const Duration(minutes: 31)),
        ),
        isTrue,
      );
    });

    test('a push or a mandatory update skips the throttle', () {
      expect(shouldCheckNow(now: now, lastCheck: recent, pushPending: true), isTrue);
      expect(
        shouldCheckNow(now: now, lastCheck: recent, mandatoryShowing: true),
        isTrue,
      );
    });
  });

  group('resolveDownloadUri', () {
    const path = '/api/v1/app-updates/releases/9/download?package_name=in.mynt.x';

    test('resolves against the origin, not appended to the base', () {
      expect(
        resolveDownloadUri('https://calls.mynt.in/api/v1/', path).toString(),
        'https://calls.mynt.in/api/v1/app-updates/releases/9/download?package_name=in.mynt.x',
      );
    });

    test('keeps the port', () {
      expect(
        resolveDownloadUri('http://192.168.1.5:8001/api/v1/', path).toString(),
        'http://192.168.1.5:8001/api/v1/app-updates/releases/9/download?package_name=in.mynt.x',
      );
    });

    test('puts back a path prefix the server left off', () {
      expect(
        resolveDownloadUri('https://host/crm/api/v1/', path).toString(),
        'https://host/crm/api/v1/app-updates/releases/9/download?package_name=in.mynt.x',
      );
      expect(
        resolveDownloadUri('https://host/crm/api/v1/', '/crm$path').toString(),
        'https://host/crm/api/v1/app-updates/releases/9/download?package_name=in.mynt.x',
      );
    });

    test('uses an absolute URL as is', () {
      expect(
        resolveDownloadUri('https://a/api/v1/', 'https://cdn.example/x.apk').toString(),
        'https://cdn.example/x.apk',
      );
    });
  });

  test('totalFromContentRange', () {
    expect(totalFromContentRange('bytes 100-999/1000'), 1000);
    expect(totalFromContentRange('bytes 0-9/*'), isNull);
    expect(totalFromContentRange(null), isNull);
  });

  test('checksumMatches ignores case and whitespace', () {
    expect(checksumMatches('abcdef', ' ABCDEF\n'), isTrue);
    expect(checksumMatches('abcdef', 'abcdee'), isFalse);
  });

  test('sha256OfFile streams the file', () async {
    final dir = await Directory.systemTemp.createTemp('zebu_update_sha');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/a.bin')..writeAsBytesSync(utf8.encode('abc'));
    expect(
      await sha256OfFile(file),
      'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
    );
  });

  group('AppUpdateRepository.download', () {
    late Directory cache;
    late _FakeAdapter adapter;
    late AppUpdateRepository repo;
    final apkBytes = List<int>.generate(5000, (i) => i % 251);
    final apkSha = sha256.convert(apkBytes).toString();

    setUp(() async {
      cache = await Directory.systemTemp.createTemp('zebu_update_dl');
      adapter = _FakeAdapter();
      final dio = Dio(
        BaseOptions(
          baseUrl: 'https://host/api/v1/',
          validateStatus: (s) => s != null && s < 500,
        ),
      )..httpClientAdapter = adapter;
      final api = ApiClient(
        sessionStore: _NoSession(),
        refreshDelegate: (_) async =>
            const TokenRefreshResult.failed(TokenRefreshFailure.transient),
        dio: dio,
      );
      repo = AppUpdateRepository(api, cacheDir: () async => cache);
    });

    tearDown(() => cache.delete(recursive: true));

    test('downloads, verifies, renames and clears older files', () async {
      final folder = Directory('${cache.path}/app_update')..createSync();
      File('${folder.path}/pkg-5.apk').writeAsStringSync('old');
      adapter.handler = (options) => ResponseBody.fromBytes(apkBytes, 200, headers: {
            'content-length': ['${apkBytes.length}'],
          });

      final progress = <int>[];
      final apk = await repo.download(
        _info(sha: apkSha.toUpperCase()),
        onProgress: (r, _) => progress.add(r),
      );

      expect(apk.path, endsWith('pkg-6.apk'));
      expect(apk.readAsBytesSync(), apkBytes);
      expect(progress.last, apkBytes.length);
      expect(File('${folder.path}/pkg-5.apk').existsSync(), isFalse);
      expect(File('${folder.path}/pkg-6.apk.part').existsSync(), isFalse);
      expect(adapter.requests.single.headers.containsKey('Range'), isFalse);
    });

    test('resumes a partial download with Range', () async {
      final folder = Directory('${cache.path}/app_update')..createSync();
      File('${folder.path}/pkg-6.apk.part')
          .writeAsBytesSync(apkBytes.sublist(0, 1200));
      adapter.handler = (options) {
        expect(options.headers['Range'], 'bytes=1200-');
        return ResponseBody.fromBytes(apkBytes.sublist(1200), 206, headers: {
          'content-range': ['bytes 1200-4999/5000'],
          'content-length': ['3800'],
        });
      };

      final apk = await repo.download(_info(sha: apkSha));
      expect(apk.readAsBytesSync(), apkBytes);
    });

    test('a checksum mismatch deletes the file and says so', () async {
      adapter.handler = (options) => ResponseBody.fromBytes(apkBytes, 200);

      await expectLater(
        repo.download(_info(sha: '0' * 64)),
        throwsA(
          isA<AppUpdateDownloadException>()
              .having((e) => e.failure, 'failure', DownloadFailure.checksum),
        ),
      );
      final folder = Directory('${cache.path}/app_update');
      expect(folder.listSync(), isEmpty);
    });

    test('a withdrawn release is reported, not retried', () async {
      adapter.handler = (options) => ResponseBody.fromString(
            jsonEncode({
              'success': false,
              'error': {'code': 'APP_RELEASE_NOT_AVAILABLE', 'message': 'gone'},
            }),
            404,
            headers: {
              'content-type': ['application/json'],
            },
          );

      await expectLater(
        repo.download(_info(sha: apkSha)),
        throwsA(
          isA<AppUpdateDownloadException>()
              .having((e) => e.failure, 'failure', DownloadFailure.withdrawn),
        ),
      );
      expect(adapter.requests, hasLength(1));
    });

    test('reuses an already verified APK without a request', () async {
      final folder = Directory('${cache.path}/app_update')..createSync();
      File('${folder.path}/pkg-6.apk').writeAsBytesSync(apkBytes);
      adapter.handler = (options) => fail('should not download');

      final apk = await repo.download(_info(sha: apkSha));
      expect(apk.readAsBytesSync(), apkBytes);
      expect(adapter.requests, isEmpty);
    });
  });
}

class _NoSession implements SessionStore {
  @override
  Future<Session?> read() async => null;
  @override
  Future<void> write(Session session) async {}
  @override
  Future<void> clear() async {}
}

class _FakeAdapter implements HttpClientAdapter {
  ResponseBody Function(RequestOptions options)? handler;
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return handler!(options);
  }

  @override
  void close({bool force = false}) {}
}
