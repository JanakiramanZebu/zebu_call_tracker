abstract final class ApiEndpoints {
  // Auth
  static const registerMobile = '/mobile/register';
  static const lookupEmployee = '/mobile/lookup';

  // Devices
  static const registerDevice = '/devices/register';
  // `/devices/heartbeat` and `/devices/fcm-token` are called natively; see
  // NativeHeartbeat and PushTokenWorker.

  // Sync
  static const syncStatus = '/sync/status';

  // Calls
  static String callById(String id) => '/calls/$id';

  // Recordings
  static String recordingPlaybackToken(String id) =>
      '/recordings/$id/playback-token';

  // Browser extension (click-to-call). `PLACE_CALL` pushes and their acks are
  // handled natively; see click/ClickToCallHandler.kt.
  static const browserLinkPreview = '/mobile/browser-links/preview';
  static const browserLinkApprove = '/mobile/browser-links/approve';
  static const browserLinks = '/mobile/browser-links';
  static String browserLink(String id) => '/mobile/browser-links/$id';
  static const clickToCallPreferences = '/mobile/preferences';
}

