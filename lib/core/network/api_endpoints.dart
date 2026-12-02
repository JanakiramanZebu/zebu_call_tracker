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

  // Outcomes and follow-ups (docs/MOBILE_API.md §14 in the server repo).
  static const callOutcome = '/calls/outcome';
  static const followUps = '/calls/follow-ups';
  static String followUpDone(String callId) => '/calls/$callId/follow-up/done';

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

  // In-app updates. The APK itself is fetched from the `download_url` the
  // check returns (see features/app_update/), not from a fixed path here.
  static const appUpdateCheck = '/app-updates/check';
  static const appUpdateEvents = '/app-updates/events';
}

