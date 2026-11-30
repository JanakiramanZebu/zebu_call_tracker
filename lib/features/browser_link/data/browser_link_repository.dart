import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/network/api_client.dart';
import '../../../core/network/api_client_provider.dart';
import '../../../core/network/api_endpoints.dart';
import '../../call_tracking/data/call_feed.dart';

// Browser click-to-call, the phone's side of it.
//
// The browser extension shows a code (and a QR code that opens this app on
// the link screen). Approving it here, with this phone's own session, is what
// links that browser to the employee — there is no password involved. Calls
// clicked in the browser then arrive as `PLACE_CALL` pushes, which native code
// handles without the Flutter engine (click/ClickToCallHandler.kt).

/// What the browser said about itself, shown before the employee approves.
class BrowserPairPreview {
  const BrowserPairPreview({required this.label, required this.expiresAt});

  final String? label;
  final DateTime? expiresAt;

  factory BrowserPairPreview.fromJson(Map<String, dynamic> json) =>
      BrowserPairPreview(
        label: json['browser_label'] as String?,
        expiresAt: DateTime.tryParse(json['expires_at'] as String? ?? ''),
      );
}

class LinkedBrowser {
  const LinkedBrowser({
    required this.id,
    required this.label,
    required this.createdAt,
    required this.lastUsedAt,
    required this.dialCount,
  });

  final String id;
  final String label;
  final DateTime? createdAt;
  final DateTime? lastUsedAt;
  final int dialCount;

  factory LinkedBrowser.fromJson(Map<String, dynamic> json) => LinkedBrowser(
        id: json['id'] as String,
        label: (json['label'] as String?)?.trim().isNotEmpty == true
            ? json['label'] as String
            : 'Browser',
        createdAt: DateTime.tryParse(json['created_at'] as String? ?? ''),
        lastUsedAt: DateTime.tryParse(json['last_used_at'] as String? ?? ''),
        dialCount: (json['dial_count'] as num?)?.toInt() ?? 0,
      );
}

/// `auto` starts the call by itself; `dialer` opens the dialer filled in.
enum BrowserCallMode {
  auto('auto'),
  dialer('dialer');

  const BrowserCallMode(this.wire);
  final String wire;

  static BrowserCallMode? parse(Object? value) => switch (value) {
        'auto' => BrowserCallMode.auto,
        'dialer' => BrowserCallMode.dialer,
        _ => null,
      };
}

class ClickToCallPreferences {
  const ClickToCallPreferences({
    required this.enabled,
    required this.mode,
    required this.orgMode,
    required this.myMode,
    required this.canChooseMode,
  });

  final bool enabled;

  /// What a click does now, after the organisation's rules.
  final BrowserCallMode mode;
  final BrowserCallMode orgMode;

  /// The employee's own choice; null follows the organisation.
  final BrowserCallMode? myMode;
  final bool canChooseMode;

  factory ClickToCallPreferences.fromJson(Map<String, dynamic> json) =>
      ClickToCallPreferences(
        enabled: json['enabled'] as bool? ?? false,
        mode: BrowserCallMode.parse(json['mode']) ?? BrowserCallMode.dialer,
        orgMode:
            BrowserCallMode.parse(json['org_mode']) ?? BrowserCallMode.dialer,
        myMode: BrowserCallMode.parse(json['my_mode']),
        canChooseMode: json['can_choose_mode'] as bool? ?? false,
      );
}

/// Strips what people type around a code: spaces, the dash, lower case.
String normaliseBrowserCode(String raw) =>
    raw.toUpperCase().replaceAll(RegExp('[^A-Z0-9]'), '');

final _bareCode = RegExp(r'^[A-Za-z0-9]{4}-?[A-Za-z0-9]{4}$');

/// The linking code in a scanned QR code, or null when the QR code is not one
/// of ours. Accepts the extension's `zebuecho://link-browser?code=K7QM3XPT`
/// link, and a bare `K7QM-3XPT` code. Any other link (a website, a Wi-Fi
/// code, …) is refused rather than guessed at.
String? browserCodeFromQr(String? raw) {
  final text = raw?.trim() ?? '';
  if (text.isEmpty) return null;
  if (_bareCode.hasMatch(text)) return normaliseBrowserCode(text);
  final uri = Uri.tryParse(text);
  if (uri == null || uri.scheme.toLowerCase() != 'zebuecho' || uri.host.toLowerCase() != 'link-browser') {
    return null;
  }
  final code = normaliseBrowserCode(uri.queryParameters['code'] ?? '');
  return code.length == 8 ? code : null;
}

class BrowserLinkRepository {
  BrowserLinkRepository(this._api);

  final ApiClient _api;

  Future<BrowserPairPreview> preview(String code) async {
    final res = await _api.post<Map<String, dynamic>>(
      ApiEndpoints.browserLinkPreview,
      data: {'user_code': normaliseBrowserCode(code)},
    );
    return BrowserPairPreview.fromJson(res.data ?? const {});
  }

  Future<LinkedBrowser> approve(String code) async {
    final res = await _api.post<Map<String, dynamic>>(
      ApiEndpoints.browserLinkApprove,
      data: {'user_code': normaliseBrowserCode(code)},
    );
    return LinkedBrowser.fromJson(res.data ?? const {});
  }

  Future<List<LinkedBrowser>> list() async {
    final res = await _api.get<List<dynamic>>(ApiEndpoints.browserLinks);
    return [
      for (final item in res.data ?? const [])
        LinkedBrowser.fromJson(item as Map<String, dynamic>),
    ];
  }

  Future<void> unlink(String id) async {
    await _api.request<Map<String, dynamic>>(
      ApiEndpoints.browserLink(id),
      method: 'DELETE',
    );
  }

  Future<ClickToCallPreferences> preferences() async {
    final res = await _api.get<Map<String, dynamic>>(
      ApiEndpoints.clickToCallPreferences,
    );
    return ClickToCallPreferences.fromJson(res.data ?? const {});
  }

  /// [mode] null goes back to the organisation default.
  Future<ClickToCallPreferences> setMode(BrowserCallMode? mode) async {
    final res = await _api.patch<Map<String, dynamic>>(
      ApiEndpoints.clickToCallPreferences,
      data: {'click_to_call_mode': mode?.wire},
    );
    return ClickToCallPreferences.fromJson(res.data ?? const {});
  }
}

final browserLinkRepositoryProvider = Provider<BrowserLinkRepository>(
  (ref) => BrowserLinkRepository(ref.watch(apiClientProvider)),
);

final linkedBrowsersProvider =
    FutureProvider.autoDispose<List<LinkedBrowser>>(
  (ref) => ref.watch(browserLinkRepositoryProvider).list(),
);

final clickToCallPreferencesProvider =
    FutureProvider.autoDispose<ClickToCallPreferences>(
  (ref) => ref.watch(browserLinkRepositoryProvider).preferences(),
);

/// Re-read on resume: the employee may have just granted the permission in
/// Android settings.
final canPlaceCallsDirectlyProvider = FutureProvider.autoDispose<bool>(
  (ref) => ref.watch(nativeBridgeProvider).canPlaceCallsDirectly(),
);
