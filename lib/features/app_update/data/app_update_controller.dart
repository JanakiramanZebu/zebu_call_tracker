import 'dart:io';
import 'dart:ui' show AppLifecycleState;

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/config/app_version.dart';
import '../../../core/platform/app_update_bridge.dart';
import '../domain/app_update_info.dart';
import 'app_update_repository.dart';

/// Where an update the employee started has got to.
enum UpdatePhase {
  /// Offered, not started (or cancelled).
  idle,
  downloading,

  /// Android 8+ needs "Install unknown apps" for this app first.
  needsPermission,

  /// The system installer was opened; waiting for the employee.
  awaitingInstaller,

  /// Back from the installer and still on the old version.
  notInstalled,
  failed,
}

/// What a "Check for updates" tap found.
enum ManualCheckResult {
  /// An update is on screen: the optional prompt or the mandatory screen.
  updateShown,
  upToDate,

  /// The server has no release for this app, or asked us to slow down.
  unavailable,
  failed,

  /// A check or a download is already running.
  busy,
}

@immutable
class AppUpdateState {
  const AppUpdateState({
    this.info,
    this.kind = UpdateKind.none,
    this.phase = UpdatePhase.idle,
    this.received = 0,
    this.total,
    this.error,
    this.promptRequest = 0,
  });

  final AppUpdateInfo? info;
  final UpdateKind kind;
  final UpdatePhase phase;
  final int received;
  final int? total;

  /// What to tell the employee when [phase] is [UpdatePhase.failed].
  final String? error;

  /// Bumped by [AppUpdateController.checkNow]: the gate shows the optional
  /// prompt again even if it was already shown, or put off, in this run.
  final int promptRequest;

  /// 0–1, or null while the size is unknown.
  double? get progress {
    final t = total;
    if (t == null || t <= 0) return null;
    return (received / t).clamp(0.0, 1.0);
  }

  AppUpdateState copyWith({
    AppUpdateInfo? info,
    UpdateKind? kind,
    UpdatePhase? phase,
    int? received,
    int? total,
    String? error,
    int? promptRequest,
  }) => AppUpdateState(
    info: info ?? this.info,
    kind: kind ?? this.kind,
    phase: phase ?? this.phase,
    received: received ?? this.received,
    total: total ?? this.total,
    error: error,
    promptRequest: promptRequest ?? this.promptRequest,
  );
}

/// Checks for, downloads and hands over app updates.
///
/// Runs only while the signed-in home is mounted (`AppUpdateGate`), so it
/// never calls the API without a session. Checks at that start and on each
/// resume, at most every [updateCheckInterval] — sooner after an
/// `APP_UPDATE` push or while a mandatory update is on screen. Every failure
/// of the check itself is silent: an update prompt is never worth an error
/// on an app employees barely open.
class AppUpdateController extends Notifier<AppUpdateState> {
  static const _snoozeVersionKey = 'app_update.snooze_version_code';
  static const _snoozeUntilKey = 'app_update.snooze_until_ms';

  DateTime? _lastCheck;
  bool _checking = false;
  String? _packageName;
  CancelToken? _cancel;
  File? _apk;
  int _lastProgressStep = -1;
  int? _mandatoryShownFor;

  /// Set when the app left the foreground after the installer was opened, so
  /// the next resume means "came back from it".
  bool _leftForInstaller = false;

  @override
  AppUpdateState build() => const AppUpdateState();

  AppUpdateRepository get _repo => ref.read(appUpdateRepositoryProvider);
  AppUpdateBridge get _bridge => ref.read(appUpdateBridgeProvider);

  int? get _installedCode => int.tryParse(AppVersion.buildNumber);

  Future<String?> _package() async {
    if (_packageName != null) return _packageName;
    try {
      final name = (await PackageInfo.fromPlatform()).packageName;
      if (name.isNotEmpty) _packageName = name;
    } catch (e) {
      debugPrint('[UPDATE] No package info: $e');
    }
    return _packageName;
  }

  /// Asks the server, unless the throttle says not yet. [force] for startup.
  Future<void> check({bool force = false}) async {
    if (_checking || state.phase == UpdatePhase.downloading) return;
    final installed = _installedCode;
    if (installed == null) return; // version unknown: nothing to compare

    _checking = true;
    try {
      final pushPending = await _bridge.consumeUpdatePushFlag();
      if (!shouldCheckNow(
        now: DateTime.now(),
        lastCheck: _lastCheck,
        force: force,
        pushPending: pushPending,
        mandatoryShowing: state.kind == UpdateKind.mandatory,
      )) {
        return;
      }
      final pkg = await _package();
      if (pkg == null) return;

      final info = await _repo.check(
        packageName: pkg,
        versionCode: installed,
        versionName: AppVersion.name,
      );
      _lastCheck = DateTime.now();
      // Null is "not registered" or "rate limited": say nothing, change
      // nothing.
      if (info == null) return;

      final kind = decideUpdate(
        info,
        installedVersionCode: installed,
        snooze: await _readSnooze(),
      );
      _apply(info, kind);
    } catch (e) {
      debugPrint('[UPDATE] Check failed: $e');
    } finally {
      _checking = false;
    }
  }

  /// "Check for updates", tapped by the employee.
  ///
  /// Unlike [check], it skips the throttle and the "Later" snooze (they asked,
  /// in person) and says what it found, so the screen can confirm it.
  Future<ManualCheckResult> checkNow() async {
    if (_checking || state.phase == UpdatePhase.downloading) {
      return ManualCheckResult.busy;
    }
    final installed = _installedCode;
    if (installed == null) return ManualCheckResult.failed;

    _checking = true;
    try {
      final pkg = await _package();
      if (pkg == null) return ManualCheckResult.failed;
      final info = await _repo.check(
        packageName: pkg,
        versionCode: installed,
        versionName: AppVersion.name,
      );
      _lastCheck = DateTime.now();
      if (info == null) return ManualCheckResult.unavailable;

      final kind = decideUpdate(info, installedVersionCode: installed);
      _apply(info, kind);
      if (kind == UpdateKind.none) return ManualCheckResult.upToDate;
      if (kind == UpdateKind.optional) {
        state = state.copyWith(
          error: state.error,
          promptRequest: state.promptRequest + 1,
        );
      }
      return ManualCheckResult.updateShown;
    } catch (e) {
      debugPrint('[UPDATE] Manual check failed: $e');
      return ManualCheckResult.failed;
    } finally {
      _checking = false;
    }
  }

  void _apply(AppUpdateInfo info, UpdateKind kind) {
    if (kind == UpdateKind.none) {
      // Nothing to offer, or what was offered was withdrawn or installed.
      if (state.kind != UpdateKind.none) state = const AppUpdateState();
      return;
    }
    final sameRelease =
        state.kind != UpdateKind.none &&
        state.info?.versionCode == info.versionCode;
    state = sameRelease
        ? state.copyWith(info: info, kind: kind, error: state.error)
        : AppUpdateState(info: info, kind: kind);
    if (!sameRelease) _apk = null;

    if (kind == UpdateKind.mandatory &&
        _mandatoryShownFor != info.versionCode) {
      _mandatoryShownFor = info.versionCode;
      _report(AppUpdateEvent.promptShown, detail: 'mandatory');
    }
  }

  /// The optional prompt was put on screen.
  void promptShown() => _report(AppUpdateEvent.promptShown, detail: 'optional');

  /// "Later": hide this version for [updateSnoozeDuration].
  Future<void> later() async {
    final code = state.info?.versionCode;
    _report(AppUpdateEvent.promptDismissed);
    if (state.kind == UpdateKind.optional) state = const AppUpdateState();
    if (code == null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_snoozeVersionKey, code);
      await prefs.setInt(
        _snoozeUntilKey,
        DateTime.now().add(updateSnoozeDuration).millisecondsSinceEpoch,
      );
    } catch (e) {
      debugPrint('[UPDATE] Could not save "Later": $e');
    }
  }

  Future<UpdateSnooze?> _readSnooze() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final code = prefs.getInt(_snoozeVersionKey);
      final until = prefs.getInt(_snoozeUntilKey);
      if (code == null || until == null) return null;
      return UpdateSnooze(
        versionCode: code,
        until: DateTime.fromMillisecondsSinceEpoch(until),
      );
    } catch (_) {
      return null;
    }
  }

  /// "Update": download (or reuse a verified download), then install.
  Future<void> startUpdate() async {
    final info = state.info;
    if (info == null || state.phase == UpdatePhase.downloading) return;

    final cancel = _cancel = CancelToken();
    _lastProgressStep = -1;
    state = state.copyWith(
      phase: UpdatePhase.downloading,
      received: 0,
      total: info.fileSize,
    );

    try {
      final apk = await _repo.download(
        info,
        cancelToken: cancel,
        onProgress: _onProgress,
      );
      _apk = apk;
      _report(AppUpdateEvent.downloadCompleted);
      await install();
    } on AppUpdateDownloadException catch (e) {
      switch (e.failure) {
        case DownloadFailure.checksum:
          _report(AppUpdateEvent.checksumFailed, detail: e.message);
          _fail('The download was damaged and has been deleted. Try again.');
        case DownloadFailure.withdrawn:
          _report(AppUpdateEvent.downloadFailed, detail: 'withdrawn');
          _fail('This update is no longer available.');
          // Ask again: there may be a different release now, or none.
          await check(force: true);
        case DownloadFailure.missing:
          _report(AppUpdateEvent.downloadFailed, detail: 'file_missing');
          _fail(
            'The update file is missing on the server. Try again later '
            'or ask IT.',
          );
        case DownloadFailure.other:
          _report(AppUpdateEvent.downloadFailed, detail: e.message);
          _fail(
            'Could not download the update. Check the connection and '
            'try again.',
          );
      }
    } on DioException catch (e) {
      if (CancelToken.isCancel(e)) {
        state = state.copyWith(phase: UpdatePhase.idle, received: 0);
        return;
      }
      _report(AppUpdateEvent.downloadFailed, detail: e.type.name);
      _fail(
        'Could not download the update. Check the connection and try '
        'again.',
      );
    } catch (e) {
      // Not runtimeType: release builds are obfuscated, so class names would
      // reach the console as gibberish.
      _report(
        AppUpdateEvent.downloadFailed,
        detail: e is FileSystemException
            ? 'file_system: ${e.message}'
            : 'unexpected_error',
      );
      _fail('Could not download the update. Try again.');
    } finally {
      if (identical(_cancel, cancel)) _cancel = null;
    }
  }

  /// Stops a download in progress. The partial file stays, so the next try
  /// resumes where this one stopped.
  void cancelDownload() => _cancel?.cancel('cancelled by user');

  void _onProgress(int received, int? total) {
    // One state change per percent (or per 256 KB when the size is unknown),
    // not one per network chunk.
    final step = total != null && total > 0
        ? received * 100 ~/ total
        : received ~/ (256 * 1024);
    if (step == _lastProgressStep) return;
    _lastProgressStep = step;
    state = state.copyWith(
      phase: UpdatePhase.downloading,
      received: received,
      total: total,
    );
  }

  void _fail(String message) {
    if (state.kind == UpdateKind.none) return; // withdrawn and cleared
    state = state.copyWith(phase: UpdatePhase.failed, error: message);
  }

  /// Hands the verified APK to the Android installer, asking for the
  /// install permission first when Android wants it.
  Future<void> install() async {
    final apk = _apk;
    if (apk == null || !await apk.exists()) {
      _apk = null;
      await startUpdate();
      return;
    }

    // On a channel error, let the installer itself say no.
    if (!await _installAllowed(orElse: true)) {
      state = state.copyWith(phase: UpdatePhase.needsPermission);
      return;
    }

    _report(AppUpdateEvent.installStarted);
    // Set before the hand-off: the lifecycle change it causes can arrive
    // before installApk returns.
    _leftForInstaller = false;
    state = state.copyWith(phase: UpdatePhase.awaitingInstaller);
    try {
      await _bridge.installApk(apk.path);
    } catch (e) {
      _report(AppUpdateEvent.installFailed, detail: 'launch: $e');
      _fail('Could not open the Android installer. Try again.');
    }
  }

  Future<bool> _installAllowed({required bool orElse}) async {
    try {
      return await _bridge.canRequestPackageInstalls();
    } catch (_) {
      return orElse;
    }
  }

  /// Opens "Install unknown apps"; [onLifecycle] continues on the way back.
  Future<void> openInstallSettings() async {
    try {
      await _bridge.openInstallPermissionSettings();
    } catch (e) {
      debugPrint('[UPDATE] Could not open install settings: $e');
      _fail(
        'Could not open Settings. Open Settings → Apps → Zebu Echo → '
        'Install unknown apps, and allow it.',
      );
    }
  }

  /// Fed by `AppUpdateGate`'s lifecycle observer.
  Future<void> onLifecycle(AppLifecycleState lifecycle) async {
    if (lifecycle != AppLifecycleState.resumed) {
      if (state.phase == UpdatePhase.awaitingInstaller) {
        _leftForInstaller = true;
      }
      return;
    }

    switch (state.phase) {
      case UpdatePhase.needsPermission:
        if (await _installAllowed(orElse: false)) {
          await install();
          return;
        }
      case UpdatePhase.awaitingInstaller:
        if (_leftForInstaller) {
          // A successful install replaces this process, so being resumed
          // here means it did not happen (cancelled, or it failed).
          _leftForInstaller = false;
          _report(AppUpdateEvent.installFailed, detail: 'not_installed');
          state = state.copyWith(phase: UpdatePhase.notInstalled);
        }
      case UpdatePhase.idle:
      case UpdatePhase.downloading:
      case UpdatePhase.notInstalled:
      case UpdatePhase.failed:
        break;
    }
    await check();
  }

  void _report(AppUpdateEvent event, {String? detail}) {
    final pkg = _packageName;
    final installed = _installedCode;
    if (pkg == null || installed == null) return;
    _repo.report(
      event,
      packageName: pkg,
      versionCode: state.info?.versionCode,
      installedVersionCode: installed,
      detail: detail,
    );
  }
}

final appUpdateControllerProvider =
    NotifierProvider<AppUpdateController, AppUpdateState>(
      AppUpdateController.new,
    );
