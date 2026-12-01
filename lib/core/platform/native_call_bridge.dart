import 'package:flutter/services.dart';

import '../../features/recording/domain/recording_matcher.dart';

/// Typed reason a platform call failed, so repositories can branch on a value
/// instead of parsing exception strings.
enum NativeFailureKind { permissionDenied, platformError, unsupportedPlatform }

class NativeFailure implements Exception {
  const NativeFailure(this.kind, this.message);
  final NativeFailureKind kind;
  final String message;
  @override
  String toString() => 'NativeFailure(${kind.name}: $message)';
}

/// The single Dart-side seam onto Android (brief §31).
///
/// No widget or use case ever touches a [MethodChannel]; they depend on this
/// abstraction, which is trivially faked in tests. Method names and channel ids
/// are defined once, here.
abstract interface class NativeCallBridge {
  Future<Map<String, bool>> getPermissionStatus();

  /// Strictly incremental: returns only rows with `date > sinceMillis`, newest
  /// first. The full history is never re-read.
  ///
  /// [beforeMillis] adds an exclusive upper bound so the history list can page
  /// backwards by keyset — "older than the oldest row I hold" — instead of
  /// re-reading every earlier page with a growing limit. Pass 0 for no bound.
  Future<List<CallLogRow>> readCallLog({
    required int sinceMillis,
    int limit = 100,
    int beforeMillis = 0,
  });

  Future<int> getCallLogCount();

  /// Every call with this number, newest first — the history on a call's
  /// detail screen.
  ///
  /// Matched on the last ten digits natively, so the same person logged as
  /// +9197…, 09197… and 97… returns as one history rather than three.
  Future<List<CallLogRow>> readCallLogForNumber(String number, {int limit = 50});

  /// Opens the system dialer with [number] filled in. Returns false when the
  /// device has no dialer to open.
  Future<bool> dialNumber(String number);

  /// The playable `content://` URI for a scanned recording. The file lives in
  /// the dialer's private directory, so this URI — not a path — is the only
  /// way to read it.
  Future<String> getRecordingUri(int mediaStoreId);
  Future<SimInfo> getSimInfo();
  Future<String?> resolveContact(String number);

  /// Resolves a whole page of numbers in one round-trip.
  ///
  /// Keys are the numbers that matched a contact; a number absent from the
  /// result simply has no saved name. Prefer this over looping
  /// [resolveContact]: per-row resolution costs a platform hop and a
  /// PhoneLookup query each, which is what made the first paint of the call
  /// list slow.
  Future<Map<String, String>> resolveContacts(List<String> numbers);
  Future<RecordingCapability> probeRecordingCapability();

  /// Which permission the recording scan needs on this OS version, and whether
  /// it is held. Read-only: never triggers a dialog.
  Future<({String permission, bool granted})> getRecordingAccess();

  /// Discovers recordings the device's own dialer already wrote. Incremental by
  /// MediaStore DATE_ADDED, which is in SECONDS (the call log is milliseconds).
  /// Pass [beforeEpochSeconds] to bound queries within a sliding window.
  Future<List<RecordingCandidate>> scanRecordings({
    required int sinceEpochSeconds,
    int beforeEpochSeconds = 0,
    int limit = 200,
  });

  /// Streaming SHA-256, computed natively so multi-megabyte audio never crosses
  /// the platform channel. Null when the file has since been deleted.
  Future<({String checksum, int bytesRead})?> hashRecording(int mediaStoreId);

  Future<Map<String, Object?>> getDeviceInfo();
  Future<CallStateJournal> readCallStateJournal();


  // --- background execution ------------------------------------------------

  /// Whether background ingest is actually able to run, and what it last did.
  /// Cheap: reads SharedPreferences and one PowerManager flag.
  Future<BackgroundStatus> getBackgroundStatus();

  /// Saves active auth session and device credentials for autonomous native sync.
  ///
  /// [authoritative] must be true for a fresh pairing and false for everything
  /// else, including restoring a stored session at startup.
  ///
  /// The native side owns the refresh token, because it rotates it: the
  /// background coordinator refreshes with no Flutter engine attached, and
  /// `POST /auth/refresh` invalidates whatever it is given. A non-authoritative
  /// call may seed a refresh token when native holds none, but may never
  /// replace one — the copy in this process is stale the moment a background
  /// sync refreshes, and pushing it back down makes the next request replay a
  /// rotated token, which the server answers by revoking the whole session.
  ///
  /// Pair with [getAuthSession] to bring this side back in step.
  Future<void> setAuthSession({
    required String token,
    String? refreshToken,
    required String apiBaseUrl,
    required String deviceUuid,
    bool authoritative = false,
    DateTime? accessTokenExpiresAt,
    DateTime? refreshTokenExpiresAt,
  });

  /// The token pair the native store currently holds.
  ///
  /// Null when the platform channel is unavailable. Read on startup so a pair
  /// rotated by a background sync is mirrored back into secure storage instead
  /// of being silently overwritten by an older one.
  Future<NativeAuthSession?> getAuthSession();

  /// Clears native auth credentials once the server has refused the session.
  Future<void> clearAuthSession();

  /// Exchanges the stored refresh token for a new pair.
  ///
  /// Dart does not call `POST /auth/refresh` itself on Android. The native
  /// coordinator has to be able to refresh with no Flutter engine attached, so
  /// it owns the exchange; routing Dart's refreshes through the same gate is
  /// what stops the two from racing.
  ///
  /// [staleToken] is the access token the caller held when it received a 401.
  /// When another caller has already refreshed past it, the current token comes
  /// straight back and no request is made.
  Future<TokenRefreshResult> refreshAuthTokens({
    String? staleToken,
    String? apiBaseUrl,
  });

  /// Hands the server's published limits to the native coordinator.
  ///
  /// §5.1 says to read `policy` at runtime rather than hardcode it: an
  /// administrator can change the batch size, the recording ceiling and the
  /// allowed formats. Dart does the fetching; the coordinator does the work,
  /// so the values have to cross the channel.
  Future<bool> setSyncPolicy(String policyJson);

  /// Hands administrator recording requests (`requested: true` items from
  /// `GET /sync/status`, JSON-encoded as a list) to the native worker that
  /// uploads or answers them. Returns how many were queued.
  Future<int> enqueueRecordingRequests(String itemsJson);

  /// Reads last native sync attempt status and timestamps.
  Future<Map<String, Object?>> getNativeSyncStatus();

  /// Queues `PUT /devices/fcm-token` (Mobile API Guide §3.3).
  ///
  /// [force] after a registration: a device row the server has just created
  /// carries no token, even if this install's token has not changed. Without
  /// it, the token goes up only when it differs from the one last accepted.
  Future<void> syncPushToken({bool force = false});

  /// `DELETE /devices/fcm-token`, then FCM's own deleteToken (§3.3).
  ///
  /// Only when resetting a dead session, and BEFORE [clearAuthSession]: the
  /// request needs whatever access token is still held.
  Future<void> unregisterPushToken();

  /// `POST /devices/heartbeat` with the outbox counts (§3.2).
  ///
  /// Sent natively so the foreground, background and push heartbeats share one
  /// once-a-minute limit. True when one went out and the server took it; false
  /// when the limit held it back or the request failed.
  Future<bool> sendHeartbeat();

  /// Enqueues immediate native background sync worker.
  /// Queues an upload run; WorkManager starts it once there is a network.
  ///
  /// [reviveFailed] gives calls that failed for good another chance — for a
  /// deliberate "Send now", not for the automatic triggers.
  Future<void> triggerNativeSync({bool reviveFailed = false});

  /// Arms the periodic sweep and runs one capture now. Idempotent.
  Future<void> startBackgroundTracking({String reason = 'app-start'});

  /// Opens the Doze exemption prompt. Returns false when no screen resolved.
  Future<bool> requestBatteryExemption();

  /// Opens the maker's Auto-start screen (App info where there is none).
  /// False when nothing opened.
  Future<bool> openAutostartSettings();

  /// The user has seen the "app was force-stopped" alert.
  Future<void> acknowledgeForceStop();

  /// Opens Android's date & time settings, falling back to Settings.
  Future<bool> openDateSettings();

  // --- post-call overlay ---------------------------------------------------

  /// Returns true when [SYSTEM_ALERT_WINDOW] is held.
  ///
  /// This is polled on Settings screen resume, not broadcast, because Android
  /// has no "overlay permission changed" callback.
  Future<bool> checkOverlayPermission();

  /// Opens the "Display over other apps" settings page for this package.
  ///
  /// Returns true if the intent resolved (settings page opened); false on
  /// exotic OEM builds that lack the screen. The actual grant state must be
  /// checked via [checkOverlayPermission] after the user returns.
  Future<bool> requestOverlayPermission();

  /// Opens Android's "Notification access" screen for the WhatsApp call
  /// listener. Returns true if a settings screen opened; the grant itself is
  /// re-read from [getPermissionStatus] (`whatsappCalls`) on resume.
  Future<bool> requestNotificationListenerAccess();

  /// The code from a `zebuecho://link-browser?code=…` link (the browser
  /// extension's QR code) that opened the app, once; null otherwise.
  Future<String?> takeBrowserLinkCode();

  /// Whether CALL_PHONE is granted, i.e. browser click-to-call in "auto"
  /// mode can start the call without a tap.
  Future<bool> canPlaceCallsDirectly();

  /// Emits an event when the user taps "View Details" on the post-call overlay.
  ///
  /// Each event is a `Map<String, Object?>` with `startedAtMillis` (int) —
  /// use this to find the matching call entry in the local DB and push
  /// [CallDetailScreen].
  Stream<Map<String, Object?>> overlayEventStream();

  /// Fires when native code stored a call the call log will never mention —
  /// today, a WhatsApp call rebuilt from its notifications. The feed reloads
  /// on it; nothing else about the call travels with the event.
  Stream<void> callsChangedStream();
}

class MethodChannelNativeCallBridge implements NativeCallBridge {
  static const _method = MethodChannel('in.mynt.zebu_call_tracker/native');

  Future<T> _invoke<T>(String name, [Map<String, Object?>? args]) async {
    try {
      return await _method.invokeMethod<T>(name, args) as T;
    } on PlatformException catch (e) {
      throw NativeFailure(
        e.code == 'PERMISSION_DENIED'
            ? NativeFailureKind.permissionDenied
            : NativeFailureKind.platformError,
        e.message ?? e.code,
      );
    } on MissingPluginException {
      throw const NativeFailure(
        NativeFailureKind.unsupportedPlatform,
        'Call tracking is only implemented on Android.',
      );
    }
  }

  @override
  Future<Map<String, bool>> getPermissionStatus() async {
    final raw = await _invoke<Map<Object?, Object?>>('getPermissionStatus');
    return raw.map((k, v) => MapEntry(k! as String, v! as bool));
  }

  @override
  Future<List<CallLogRow>> readCallLog({
    required int sinceMillis,
    int limit = 100,
    int beforeMillis = 0,
  }) async {
    final raw = await _invoke<List<Object?>>('readCallLog', {
      'sinceMillis': sinceMillis,
      'beforeMillis': beforeMillis,
      'limit': limit,
    });
    return raw
        .cast<Map<Object?, Object?>>()
        .map(CallLogRow.fromPlatform)
        .toList(growable: false);
  }

  @override
  Future<int> getCallLogCount() => _invoke<int>('getCallLogCount');

  @override
  Future<List<CallLogRow>> readCallLogForNumber(
    String number, {
    int limit = 50,
  }) async {
    final raw = await _invoke<List<Object?>>('readCallLogForNumber', {
      'number': number,
      'limit': limit,
    });
    return raw
        .cast<Map<Object?, Object?>>()
        .map(CallLogRow.fromPlatform)
        .toList(growable: false);
  }

  @override
  Future<bool> dialNumber(String number) =>
      _invoke<bool>('dialNumber', {'number': number});

  @override
  Future<String> getRecordingUri(int mediaStoreId) =>
      _invoke<String>('getRecordingUri', {'mediaStoreId': mediaStoreId});

  @override
  Future<SimInfo> getSimInfo() async =>
      SimInfo.fromPlatform(await _invoke<Map<Object?, Object?>>('getSimInfo'));

  @override
  Future<String?> resolveContact(String number) async {
    try {
      return await _method.invokeMethod<String>('resolveContact', {
        'number': number,
      });
    } on PlatformException {
      // Contact resolution is decorative: never fail a call record over it.
      return null;
    }
  }

  @override
  Future<Map<String, String>> resolveContacts(List<String> numbers) async {
    if (numbers.isEmpty) return const {};
    try {
      final raw = await _method.invokeMethod<Map<Object?, Object?>>(
        'resolveContacts',
        {'numbers': numbers},
      );
      return (raw ?? const {}).map(
        (k, v) => MapEntry(k! as String, v! as String),
      );
    } on PlatformException {
      // Contact resolution is decorative: never fail a page of calls over it.
      return const {};
    }
  }

  @override
  Future<RecordingCapability> probeRecordingCapability() async =>
      RecordingCapability.fromPlatform(
        await _invoke<Map<Object?, Object?>>('probeRecordingCapability'),
      );

  @override
  Future<({String permission, bool granted})> getRecordingAccess() async {
    final raw = await _invoke<Map<Object?, Object?>>('getRecordingAccess');
    return (
      permission: raw['permission']! as String,
      granted: raw['granted']! as bool,
    );
  }

  @override
  Future<List<RecordingCandidate>> scanRecordings({
    required int sinceEpochSeconds,
    int beforeEpochSeconds = 0,
    int limit = 200,
  }) async {
    final raw = await _invoke<List<Object?>>('scanRecordings', {
      'sinceEpochSeconds': sinceEpochSeconds,
      'beforeEpochSeconds': beforeEpochSeconds,
      'limit': limit,
    });
    return raw
        .cast<Map<Object?, Object?>>()
        .map(_candidateFromPlatform)
        .toList(growable: false);
  }

  @override
  Future<({String checksum, int bytesRead})?> hashRecording(
    int mediaStoreId,
  ) async {
    final raw = await _method.invokeMethod<Map<Object?, Object?>>(
      'hashRecording',
      {'mediaStoreId': mediaStoreId},
    );
    if (raw == null) return null;
    return (
      checksum: raw['checksum']! as String,
      bytesRead: (raw['bytesRead']! as num).toInt(),
    );
  }

  @override
  Future<Map<String, Object?>> getDeviceInfo() async {
    final raw = await _invoke<Map<Object?, Object?>>('getDeviceInfo');
    return raw.map((k, v) => MapEntry(k! as String, v));
  }

  @override
  Future<CallStateJournal> readCallStateJournal() async =>
      CallStateJournal.fromPlatform(
        await _invoke<Map<Object?, Object?>>('readCallStateJournal'),
      );

  @override
  Future<BackgroundStatus> getBackgroundStatus() async =>
      BackgroundStatus.fromPlatform(
        await _invoke<Map<Object?, Object?>>('getBackgroundStatus'),
      );

  @override
  Future<void> setAuthSession({
    required String token,
    String? refreshToken,
    required String apiBaseUrl,
    required String deviceUuid,
    bool authoritative = false,
    DateTime? accessTokenExpiresAt,
    DateTime? refreshTokenExpiresAt,
  }) async {
    await _invoke<void>('setAuthSession', {
      'token': token,
      'refreshToken': ?refreshToken,
      'apiBaseUrl': apiBaseUrl,
      'deviceUuid': deviceUuid,
      'authoritative': authoritative,
      'accessTokenExpiresAt': ?accessTokenExpiresAt?.toUtc().toIso8601String(),
      'refreshTokenExpiresAt': ?refreshTokenExpiresAt?.toUtc().toIso8601String(),
    });
  }

  @override
  Future<NativeAuthSession?> getAuthSession() async {
    try {
      final raw = await _method
          .invokeMapMethod<Object?, Object?>('getAuthSession');
      if (raw == null) return null;
      return NativeAuthSession.fromPlatform(raw);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  @override
  Future<void> clearAuthSession() async {
    await _method.invokeMethod<void>('clearAuthSession');
  }

  @override
  Future<TokenRefreshResult> refreshAuthTokens({
    String? staleToken,
    String? apiBaseUrl,
  }) async {
    final raw = await _invoke<Map<Object?, Object?>>('refreshAuthTokens', {
      'staleToken': ?staleToken,
      'apiBaseUrl': ?apiBaseUrl,
    });
    return TokenRefreshResult.fromPlatform(raw);
  }

  @override
  Future<bool> setSyncPolicy(String policyJson) async {
    return await _invoke<bool>('setSyncPolicy', {'policyJson': policyJson});
  }

  @override
  Future<int> enqueueRecordingRequests(String itemsJson) async {
    return await _invoke<int>(
      'enqueueRecordingRequests',
      {'itemsJson': itemsJson},
    );
  }

  @override
  Future<Map<String, Object?>> getNativeSyncStatus() async {
    final raw = await _invoke<Map<Object?, Object?>>('getNativeSyncStatus');
    return raw.map((k, v) => MapEntry(k! as String, v));
  }

  @override
  Future<void> syncPushToken({bool force = false}) async {
    await _invoke<void>('syncPushToken', {'force': force});
  }

  @override
  Future<void> unregisterPushToken() async {
    await _invoke<void>('unregisterPushToken');
  }

  @override
  Future<bool> sendHeartbeat() async =>
      await _invoke<bool?>('sendHeartbeat') ?? false;

  @override
  Future<void> triggerNativeSync({bool reviveFailed = false}) async {
    await _method.invokeMethod<void>(
      'triggerNativeSync',
      {'reviveFailed': reviveFailed},
    );
  }

  @override
  Future<void> startBackgroundTracking({String reason = 'app-start'}) async {
    await _invoke<void>('startBackgroundTracking', {'reason': reason});
  }

  @override
  Future<bool> requestBatteryExemption() =>
      _invoke<bool>('requestBatteryExemption');

  @override
  Future<bool> openAutostartSettings() =>
      _invoke<bool>('openAutostartSettings');

  @override
  Future<void> acknowledgeForceStop() => _invoke<void>('acknowledgeForceStop');

  @override
  Future<bool> openDateSettings() => _invoke<bool>('openDateSettings');

  @override
  Future<bool> checkOverlayPermission() =>
      _invoke<bool>('checkOverlayPermission');

  @override
  Future<bool> requestOverlayPermission() =>
      _invoke<bool>('requestOverlayPermission');

  @override
  Future<bool> requestNotificationListenerAccess() =>
      _invoke<bool>('requestNotificationListenerAccess');

  @override
  Future<String?> takeBrowserLinkCode() =>
      _invoke<String?>('takeBrowserLinkCode');

  @override
  Future<bool> canPlaceCallsDirectly() async =>
      await _invoke<bool?>('canPlaceCallsDirectly') ?? false;

  static const _overlayEvents =
      EventChannel('in.mynt.zebu_call_tracker/overlay_events');

  @override
  Stream<Map<String, Object?>> overlayEventStream() =>
      _overlayEvents
          .receiveBroadcastStream()
          .map((e) => (e as Map<Object?, Object?>).map(
                (k, v) => MapEntry(k! as String, v),
              ));

  static const _callEvents =
      EventChannel('in.mynt.zebu_call_tracker/call_events');

  @override
  Stream<void> callsChangedStream() =>
      _callEvents.receiveBroadcastStream().map((_) {});
}

RecordingCandidate _candidateFromPlatform(Map<Object?, Object?> m) =>
    RecordingCandidate(
      mediaStoreId: (m['mediaStoreId']! as num).toInt(),
      displayName: m['displayName'] as String?,
      durationMillis: (m['durationMillis'] as num?)?.toInt() ?? 0,
      sizeBytes: (m['sizeBytes'] as num?)?.toInt() ?? 0,
      dateAddedEpochSeconds: (m['dateAddedEpochSeconds'] as num?)?.toInt() ?? 0,
      dateModifiedEpochSeconds:
          (m['dateModifiedEpochSeconds'] as num?)?.toInt() ?? 0,
      mimeType: m['mimeType'] as String?,
      relativePath: m['relativePath'] as String?,
      source: m['source'] as String? ?? 'UNKNOWN',
    );

// ---------------------------------------------------------------------------
// Platform DTOs. Deliberately dumb: normalisation, E.164 formatting and the
// idempotency key all belong to the domain layer, not here.
// ---------------------------------------------------------------------------

/// Why a token refresh produced nothing.
///
/// The distinction between [transient] and [invalid] is the whole point of the
/// type. Treating a timeout as proof the session is dead is what used to sign
/// users out whenever they walked through a tunnel.
enum TokenRefreshFailure {
  /// The server refused the refresh token. Terminal — sign in again.
  invalid,

  /// Timeout, 5xx, no connectivity. Keep the session; try again later.
  transient,

  /// Nothing to refresh with: signed out, or never signed in.
  noSession,

  /// The platform channel is unavailable — not Android, or no engine.
  unsupported,
}

/// The auth session as the native store holds it.
///
/// Read at startup so this process can mirror a pair rotated by a background
/// sync. Without it the two stores diverge on the first background refresh and
/// never reconverge — the stale Dart copy gets pushed back down and the next
/// request replays a token the server has already retired.
class NativeAuthSession {
  const NativeAuthSession({
    this.token,
    this.refreshToken,
    this.apiBaseUrl,
    this.deviceUuid,
    this.accessTokenExpiresAt,
    this.refreshTokenExpiresAt,
    this.revokedAt,
  });

  final String? token;
  final String? refreshToken;
  final String? apiBaseUrl;
  final String? deviceUuid;

  /// Expiries belonging to [token] and [refreshToken], as the server stated
  /// them. Null when it did not say — which is not the same as "expired", so
  /// callers must not substitute a previous token's expiry here.
  final DateTime? accessTokenExpiresAt;
  final DateTime? refreshTokenExpiresAt;

  /// When the server last refused this session outright, if it has.
  ///
  /// A background refresh that comes back 401 clears the native credential
  /// with no engine running to tell. This is the note it leaves behind.
  final DateTime? revokedAt;

  bool get hasTokens =>
      (token?.isNotEmpty ?? false) && (refreshToken?.isNotEmpty ?? false);

  bool get wasRevoked => revokedAt != null;

  static DateTime? _parseUtc(String? raw) =>
      raw == null ? null : DateTime.tryParse(raw)?.toUtc();

  factory NativeAuthSession.fromPlatform(Map<Object?, Object?> m) {
    final revokedMillis = (m['sessionRevokedAtMillis'] as num?)?.toInt() ?? 0;
    return NativeAuthSession(
      token: (m['token'] as String?)?.trimOrNull(),
      refreshToken: (m['refreshToken'] as String?)?.trimOrNull(),
      apiBaseUrl: (m['apiBaseUrl'] as String?)?.trimOrNull(),
      deviceUuid: (m['deviceUuid'] as String?)?.trimOrNull(),
      accessTokenExpiresAt: _parseUtc(m['accessTokenExpiresAt'] as String?),
      refreshTokenExpiresAt: _parseUtc(m['refreshTokenExpiresAt'] as String?),
      revokedAt: revokedMillis > 0
          ? DateTime.fromMillisecondsSinceEpoch(revokedMillis, isUtc: true)
          : null,
    );
  }
}

extension _BlankAsNull on String {
  String? trimOrNull() {
    final trimmed = trim();
    return trimmed.isEmpty ? null : trimmed;
  }
}

/// Outcome of [NativeCallBridge.refreshAuthTokens].
class TokenRefreshResult {
  const TokenRefreshResult({
    this.accessToken,
    this.refreshToken,
    this.accessTokenExpiresAt,
    this.refreshTokenExpiresAt,
    this.failure,
  });

  final String? accessToken;

  /// Null when the server returned no replacement, in which case the stored
  /// one is still current.
  final String? refreshToken;

  /// Carried through so the Dart session does not keep an expiry belonging to
  /// the token it just replaced.
  final DateTime? accessTokenExpiresAt;
  final DateTime? refreshTokenExpiresAt;

  final TokenRefreshFailure? failure;

  bool get isSuccess => accessToken != null && accessToken!.isNotEmpty;

  /// True only when the session is genuinely unusable. A [failure] of
  /// [TokenRefreshFailure.transient] must NOT clear the session.
  bool get isTerminal =>
      failure == TokenRefreshFailure.invalid ||
      failure == TokenRefreshFailure.noSession;

  const TokenRefreshResult.failed(TokenRefreshFailure reason)
      : accessToken = null,
        refreshToken = null,
        accessTokenExpiresAt = null,
        refreshTokenExpiresAt = null,
        failure = reason;

  factory TokenRefreshResult.fromPlatform(Map<Object?, Object?> m) {
    final ok = m['ok'] as bool? ?? false;
    if (ok) {
      return TokenRefreshResult(
        accessToken: m['accessToken'] as String?,
        refreshToken: m['refreshToken'] as String?,
        accessTokenExpiresAt: _parseUtc(m['accessTokenExpiresAt'] as String?),
        refreshTokenExpiresAt: _parseUtc(m['refreshTokenExpiresAt'] as String?),
      );
    }
    return TokenRefreshResult(
      failure: switch (m['failure'] as String?) {
        'INVALID' => TokenRefreshFailure.invalid,
        'NO_SESSION' => TokenRefreshFailure.noSession,
        _ => TokenRefreshFailure.transient,
      },
    );
  }

  static DateTime? _parseUtc(String? raw) =>
      raw == null ? null : DateTime.tryParse(raw)?.toUtc();
}

enum CallDirection {
  incoming,
  outgoing,
  missed,
  voicemail,
  rejected,
  blocked,
  unknown,
}

/// Why a number may be absent. A withheld number is a legitimate call, not an
/// error — the record is still created with a null [CallLogRow.number].
enum NumberPresentation { allowed, restricted, payphone, unknown }

class CallLogRow {
  const CallLogRow({
    required this.systemId,
    required this.number,
    required this.presentation,
    required this.cachedName,
    required this.direction,
    required this.dateMillis,
    required this.durationSeconds,
    required this.phoneAccountId,
    this.phoneAccountComponent,
    this.simSlot,
    this.geocodedLocation,
    this.countryIso,
    this.features = const [],
    this.dataUsageBytes,
    this.viaNumber,
    this.postDialDigits,
    this.blockReason,
    this.numberLabel,
  });

  final int? systemId;
  final String? number;
  final NumberPresentation presentation;
  final String? cachedName;
  final CallDirection direction;
  final int? dateMillis;
  final int? durationSeconds;
  final String? phoneAccountId;

  /// Disambiguates [phoneAccountId], which is often an opaque ICCID or null.
  final String? phoneAccountComponent;

  /// The 1-based SIM slot, resolved natively from the two fields above (via
  /// Telecom on Android 11+, which also handles ICCID-form ids). Null from an
  /// older native build or a read that does not resolve it.
  final int? simSlot;

  final String? geocodedLocation;
  final String? countryIso;

  /// Decoded `CallLog.Calls.FEATURES` bits — `video`, `hd`, `wifi`, `volte`…
  /// Empty for a plain voice call.
  final List<String> features;

  final int? dataUsageBytes;
  final String? viaNumber;
  final String? postDialDigits;

  /// Why the platform blocked this call. Null when it did not.
  final String? blockReason;

  /// The contact's label for this number — "mobile", "work", or a custom one.
  final String? numberLabel;

  /// The shape [CallEnrichment] reads. Kept as the raw platform vocabulary so
  /// the Dart metadata bag and the Kotlin one are keyed identically — the
  /// server must not be able to tell which ingester wrote a record.
  Map<String, Object?> toMetadataRow() => {
    'systemId': systemId,
    'presentation': presentation.name,
    'phoneAccountId': phoneAccountId,
    'phoneAccountComponent': phoneAccountComponent,
    'geocodedLocation': geocodedLocation,
    'countryIso': countryIso,
    'features': features,
    'dataUsageBytes': dataUsageBytes,
    'viaNumber': viaNumber,
    'postDialDigits': postDialDigits,
    'blockReason': blockReason,
    'numberLabel': numberLabel,
  };

  factory CallLogRow.fromPlatform(Map<Object?, Object?> m) => CallLogRow(
    systemId: (m['systemId'] as num?)?.toInt(),
    number: m['number'] as String?,
    presentation: NumberPresentation.values.firstWhere(
      (e) => e.name == m['presentation'],
      orElse: () => NumberPresentation.unknown,
    ),
    cachedName: m['cachedName'] as String?,
    direction: CallDirection.values.firstWhere(
      (e) => e.name == m['type'],
      orElse: () => CallDirection.unknown,
    ),
    dateMillis: (m['dateMillis'] as num?)?.toInt(),
    durationSeconds: (m['durationSeconds'] as num?)?.toInt(),
    phoneAccountId: m['phoneAccountId'] as String?,
    phoneAccountComponent: m['phoneAccountComponent'] as String?,
    simSlot: (m['simSlot'] as num?)?.toInt(),
    geocodedLocation: m['geocodedLocation'] as String?,
    countryIso: m['countryIso'] as String?,
    features:
        (m['features'] as List<Object?>? ?? const <Object?>[])
            .whereType<String>()
            .toList(growable: false),
    dataUsageBytes: (m['dataUsageBytes'] as num?)?.toInt(),
    viaNumber: m['viaNumber'] as String?,
    postDialDigits: m['postDialDigits'] as String?,
    blockReason: m['blockReason'] as String?,
    numberLabel: m['numberLabel'] as String?,
  );

  /// Stored in UTC internally; converted to local only for display (brief §5).
  DateTime? get startedAtUtc => dateMillis == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(dateMillis!).toUtc();
}

class SimInfo {
  const SimInfo({required this.simCount, required this.subscriptions});
  final int simCount;
  final List<SimSubscription> subscriptions;

  factory SimInfo.fromPlatform(Map<Object?, Object?> m) => SimInfo(
    simCount: (m['simCount'] as num?)?.toInt() ?? 0,
    subscriptions: (m['subscriptions'] as List<Object?>? ?? const <Object?>[])
        .cast<Map<Object?, Object?>>()
        .map(SimSubscription.fromPlatform)
        .toList(growable: false),
  );
}

class SimSubscription {
  const SimSubscription({
    required this.subscriptionId,
    required this.simSlotIndex,
    required this.carrierName,
    required this.displayName,
    required this.countryIso,
  });

  final int? subscriptionId;
  final int? simSlotIndex;
  final String? carrierName;
  final String? displayName;
  final String? countryIso;

  factory SimSubscription.fromPlatform(Map<Object?, Object?> m) =>
      SimSubscription(
        subscriptionId: (m['subscriptionId'] as num?)?.toInt(),
        simSlotIndex: (m['simSlotIndex'] as num?)?.toInt(),
        carrierName: m['carrierName'] as String?,
        displayName: m['displayName'] as String?,
        countryIso: m['countryIso'] as String?,
      );
}

enum RecordingVerdict {
  supported,
  permissionRequired,
  osRestricted,
  deviceUnsupported,
}

class RecordingCapability {
  const RecordingCapability({
    required this.verdict,
    required this.reason,
    required this.sdkInt,
    required this.oemRecordingDirs,
  });

  final RecordingVerdict verdict;
  final String reason;
  final int sdkInt;
  final List<Map<String, Object?>> oemRecordingDirs;

  factory RecordingCapability.fromPlatform(Map<Object?, Object?> m) {
    const names = <String, RecordingVerdict>{
      'SUPPORTED': RecordingVerdict.supported,
      'PERMISSION_REQUIRED': RecordingVerdict.permissionRequired,
      'OS_RESTRICTED': RecordingVerdict.osRestricted,
      'DEVICE_UNSUPPORTED': RecordingVerdict.deviceUnsupported,
    };
    return RecordingCapability(
      verdict: names[m['verdict']] ?? RecordingVerdict.deviceUnsupported,
      reason: m['reason'] as String? ?? '',
      sdkInt: (m['sdkInt'] as num?)?.toInt() ?? 0,
      oemRecordingDirs:
          (m['oemRecordingDirs'] as List<Object?>? ?? const <Object?>[])
              .cast<Map<Object?, Object?>>()
              .map((e) => e.map((k, v) => MapEntry(k! as String, v)))
              .toList(growable: false),
    );
  }
}

/// How the last background run went, and whether the next one can happen.
class BackgroundStatus {
  const BackgroundStatus({
    required this.ignoringBatteryOptimizations,
    required this.lastRunAtUtc,
    required this.lastRunStatus,
    required this.lastRunReason,
    required this.runCount,
    required this.capturedCalls,
    required this.overflowed,
    this.autostartRelevant = false,
    this.autostartOpened = false,
    this.forceStoppedAt,
  });

  /// False means the OS may defer scheduled ingest for hours. Not fatal — the
  /// call log is durable — but a dialer recording can be rotated away first.
  final bool ignoringBatteryOptimizations;

  /// Null until the worker has run at least once.
  final DateTime? lastRunAtUtc;

  /// `ok`, `blocked` (a permission is missing) or `failed`.
  final String? lastRunStatus;

  /// Why the run was scheduled: `call-ended`, `periodic`, `boot`, ...
  final String? lastRunReason;

  final int runCount;
  final int capturedCalls;

  /// True when the capture store hit its cap and dropped its oldest batches —
  /// the app has been closed for a very long time.
  final bool overflowed;

  /// The maker has its own Auto-start switch (Xiaomi, Oppo, Vivo, ...).
  final bool autostartRelevant;

  /// The user has been taken to that screen at least once. Android reports
  /// nothing about the switch itself, so this is the most the app can know.
  final bool autostartOpened;

  /// The last exit was a force-stop the user has not been told about.
  final DateTime? forceStoppedAt;

  bool get hasRun => lastRunAtUtc != null;
  bool get isHealthy => lastRunStatus == 'ok' || !hasRun;

  factory BackgroundStatus.fromPlatform(Map<Object?, Object?> m) {
    final at = (m['lastRunAtMillis'] as num?)?.toInt() ?? 0;
    return BackgroundStatus(
      ignoringBatteryOptimizations:
          m['ignoringBatteryOptimizations'] as bool? ?? false,
      lastRunAtUtc: at == 0
          ? null
          : DateTime.fromMillisecondsSinceEpoch(at).toUtc(),
      lastRunStatus: m['lastRunStatus'] as String?,
      lastRunReason: m['lastRunReason'] as String?,
      runCount: (m['runCount'] as num?)?.toInt() ?? 0,
      capturedCalls: (m['capturedCalls'] as num?)?.toInt() ?? 0,
      overflowed: m['overflowed'] as bool? ?? false,
      autostartRelevant: m['autostartRelevant'] as bool? ?? false,
      autostartOpened: m['autostartOpened'] as bool? ?? false,
      forceStoppedAt: switch ((m['forceStoppedAtMillis'] as num?)?.toInt()) {
        final ms? when ms > 0 => DateTime.fromMillisecondsSinceEpoch(ms).toUtc(),
        _ => null,
      },
    );
  }
}

class CallStateEvent {
  const CallStateEvent({required this.state, required this.atMillis});
  final String state;
  final int atMillis;

  factory CallStateEvent.fromPlatform(Map<Object?, Object?> m) =>
      CallStateEvent(
        state: m['state'] as String? ?? 'unknown',
        atMillis: (m['atMillis'] as num?)?.toInt() ?? 0,
      );
}

class CallStateJournal {
  const CallStateJournal({
    required this.entries,
    required this.overflowed,
    required this.reconcilePending,
  });

  final List<CallStateEvent> entries;
  final bool overflowed;
  final bool reconcilePending;

  factory CallStateJournal.fromPlatform(Map<Object?, Object?> m) =>
      CallStateJournal(
        entries: (m['entries'] as List<Object?>? ?? const <Object?>[])
            .cast<Map<Object?, Object?>>()
            .map(CallStateEvent.fromPlatform)
            .toList(growable: false),
        overflowed: m['overflowed'] as bool? ?? false,
        reconcilePending: m['reconcilePending'] as bool? ?? false,
      );
}
