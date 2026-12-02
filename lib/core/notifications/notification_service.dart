import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/timezone.dart' as tz;

abstract final class _Ch {
  static const syncReminder = 'sync_reminder';

  /// Posted to by the native workers; created here too so its name and
  /// description match whichever side runs first. Keep the text in step with
  /// the Kotlin side.
  static const syncProgress = 'sync_progress';

  /// Follow-up reminders the employee set on the post-call sheet.
  static const followUps = 'follow_ups';
}

/// Payload on a follow-up reminder; a tap on one opens the Follow-ups tab.
const followUpNotificationPayload = 'follow_ups';

abstract final class _Id {
  static const reminder = 1001;
}

class NotificationService {
  NotificationService._();
  static final NotificationService instance = NotificationService._();

  final _plugin = FlutterLocalNotificationsPlugin();
  final _taps = StreamController<String>.broadcast();
  bool _ready = false;

  /// Payloads of notifications tapped while the app is running.
  Stream<String> get taps => _taps.stream;
  Future<void>? _initializing;

  /// Safe to call more than once: later calls wait on the first.
  Future<void> initialize() => _initializing ??= _initialize();

  Future<void> _initialize() async {
    const android = AndroidInitializationSettings('@mipmap/ic_launcher');
    const ios = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    );
    const settings = InitializationSettings(android: android, iOS: ios);
    await _plugin.initialize(
      settings,
      onDidReceiveNotificationResponse: (response) =>
          _taps.add(response.payload ?? ''),
    );
    await _ensureChannels();
    _ready = true;
  }

  Future<void> _ensureChannels() async {
    final platform = _plugin
        .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>();
    if (platform == null) return;
    await platform.createNotificationChannel(
      const AndroidNotificationChannel(
        _Ch.syncReminder,
        'Unsent calls',
        description: 'Tells you when calls are waiting for a connection.',
        importance: Importance.low,
        playSound: false,
        enableVibration: false,
      ),
    );
    await platform.createNotificationChannel(
      const AndroidNotificationChannel(
        _Ch.followUps,
        'Follow-up reminders',
        description: 'Reminds you of calls you said you would return.',
        importance: Importance.high,
      ),
    );
    await platform.createNotificationChannel(
      const AndroidNotificationChannel(
        _Ch.syncProgress,
        'Sending progress',
        description: 'Shows while calls are being sent.',
        importance: Importance.low,
        playSound: false,
        enableVibration: false,
      ),
    );
  }

  /// The payload of the notification that launched the app, once.
  Future<String?> takeLaunchPayload() async {
    if (!_ready) return null;
    try {
      final details = await _plugin.getNotificationAppLaunchDetails();
      if (details?.didNotificationLaunchApp != true) return null;
      return details?.notificationResponse?.payload;
    } catch (_) {
      return null;
    }
  }

  /// Schedules a follow-up reminder at [at] (any zone; it is an instant).
  ///
  /// Inexact on purpose: exact alarms need SCHEDULE_EXACT_ALARM, which
  /// Android 14 denies by default, and a reminder a few minutes late is fine.
  /// The plugin keeps it across reboots (ScheduledNotificationBootReceiver).
  Future<void> scheduleFollowUp({
    required int id,
    required String title,
    required String body,
    required DateTime at,
  }) async {
    if (!_ready) return;
    await _plugin.zonedSchedule(
      id,
      title,
      body,
      tz.TZDateTime.from(at.toUtc(), tz.UTC),
      NotificationDetails(
        android: AndroidNotificationDetails(
          _Ch.followUps,
          'Follow-up reminders',
          channelDescription: 'Reminds you of calls you said you would return.',
          importance: Importance.high,
          priority: Priority.high,
          category: AndroidNotificationCategory.reminder,
          visibility: NotificationVisibility.private,
          icon: '@mipmap/ic_launcher',
          color: const Color(0xFF0037B7),
        ),
      ),
      androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
      uiLocalNotificationDateInterpretation:
          UILocalNotificationDateInterpretation.absoluteTime,
      payload: followUpNotificationPayload,
    );
  }

  Future<void> cancel(int id) async {
    if (!_ready) return;
    await _plugin.cancel(id);
  }

  Future<void> showSyncReminder(int pendingCount) async {
    if (!_ready) return;
    await _plugin.show(
      _Id.reminder,
      'Waiting for internet',
      '$pendingCount ${pendingCount == 1 ? 'call' : 'calls'} not sent yet – '
          "they'll send when you're back online.",
      NotificationDetails(
        android: AndroidNotificationDetails(
          _Ch.syncReminder,
          'Unsent calls',
          channelDescription:
              'Tells you when calls are waiting for a connection.',
          importance: Importance.low,
          priority: Priority.low,
          onlyAlertOnce: true,
          icon: '@mipmap/ic_launcher',
          color: const Color(0xFF6750A4),
        ),
        iOS: const DarwinNotificationDetails(
          presentAlert: true,
          presentBadge: false,
          presentSound: false,
        ),
      ),
    );
  }
}
