import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// The in-app updater's seam onto Android (`update/AppUpdateChannel.kt`).
///
/// A separate channel from `NativeCallBridge`'s on purpose: it is
/// foreground-only, needs the activity to start the installer and Settings
/// from, and has nothing to do with call capture. Like that bridge, nothing
/// outside this file touches the [MethodChannel].
abstract interface class AppUpdateBridge {
  /// Whether Android lets this app hand an APK to the installer. Always true
  /// below Android 8, where the installer asks about "Unknown sources" itself.
  Future<bool> canRequestPackageInstalls();

  /// Opens "Install unknown apps" for this app.
  Future<void> openInstallPermissionSettings();

  /// Hands the APK at [path] to the Android package installer. The employee
  /// confirms in the system dialog; this never installs anything by itself.
  Future<void> installApk(String path);

  /// True once after an `APP_UPDATE` push arrived; reading clears it.
  Future<bool> consumeUpdatePushFlag();
}

class MethodChannelAppUpdateBridge implements AppUpdateBridge {
  static const _channel = MethodChannel('in.mynt.zebu_call_tracker/app_update');

  @override
  Future<bool> canRequestPackageInstalls() async =>
      await _channel.invokeMethod<bool>('canRequestPackageInstalls') ?? false;

  @override
  Future<void> openInstallPermissionSettings() =>
      _channel.invokeMethod<bool>('openInstallPermissionSettings');

  @override
  Future<void> installApk(String path) =>
      _channel.invokeMethod<bool>('installApk', {'path': path});

  @override
  Future<bool> consumeUpdatePushFlag() async {
    try {
      return await _channel.invokeMethod<bool>('consumeUpdatePushFlag') ??
          false;
    } on MissingPluginException {
      return false; // not Android / no activity attached
    } on PlatformException {
      return false;
    }
  }
}

final appUpdateBridgeProvider = Provider<AppUpdateBridge>(
  (ref) => MethodChannelAppUpdateBridge(),
);
