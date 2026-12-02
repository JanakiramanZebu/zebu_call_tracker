import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/notifications/notification_service.dart';
import '../domain/call_outcome.dart';
import 'outcome_repository.dart';
import 'outcomes_controller.dart';

/// The follow-ups list from the server, with the last copy kept on the phone
/// so the tab still shows something offline.
///
/// Every successful load also re-arms the reminder notifications, so the
/// reminders always match what the server says is open — including follow-ups
/// that closed on their own because the client was reached.
class FollowUpsController extends AsyncNotifier<FollowUpList> {
  static const cacheKey = 'follow_ups_cache_v1';

  Future<void>? _refreshing;

  OutcomeApi get _api => ref.read(outcomeApiProvider);

  @override
  Future<FollowUpList> build() async {
    try {
      return await _fetch();
    } catch (e) {
      final cached = await _readCache();
      if (cached != null) return cached;
      rethrow;
    }
  }

  Future<FollowUpList> _fetch() async {
    // Outcomes still on the phone go first, so a follow-up just recorded is
    // on the server's list, not only on this phone's.
    await ref.read(outcomesProvider.notifier).flushPending();
    final data = await _api.followUps();
    final list = FollowUpList.fromJson(data, loadedAt: DateTime.now().toUtc());
    unawaited(_writeCache(data, list.loadedAt));
    unawaited(FollowUpReminders.sync(list.scheduled, ref.read(outcomesProvider).value));
    return list;
  }

  /// Reloads from the server. On failure the current list stays.
  Future<void> refresh() {
    return _refreshing ??= () async {
      try {
        state = AsyncData(await _fetch());
      } catch (e) {
        debugPrint('Follow-ups refresh failed: $e');
        if (!state.hasValue) {
          final cached = await _readCache();
          state = cached != null
              ? AsyncData(cached)
              : AsyncError<FollowUpList>(e, StackTrace.current);
        } else {
          state = AsyncData(_markCached(state.requireValue));
        }
      } finally {
        _refreshing = null;
      }
    }();
  }

  FollowUpList _markCached(FollowUpList l) => FollowUpList(
        scheduled: l.scheduled,
        missed: l.missed,
        missedWindowDays: l.missedWindowDays,
        loadedAt: l.loadedAt,
        fromCache: true,
      );

  /// Closes [item]. Optimistic: it leaves the list at once and comes back if
  /// the server says no.
  Future<void> markDone(FollowUp item) async {
    final before = state.value;
    if (before != null) {
      state = AsyncData(FollowUpList(
        scheduled: before.scheduled.where((f) => !_same(f, item)).toList(),
        missed: before.missed.where((f) => !_same(f, item)).toList(),
        missedWindowDays: before.missedWindowDays,
        loadedAt: before.loadedAt,
        fromCache: before.fromCache,
      ));
    }
    try {
      if (item.localOnly || item.callId.isEmpty) {
        // The server has not got this outcome yet: drop the follow-up from it
        // before it goes out.
        final local = ref.read(outcomesProvider).value?[item.idempotencyKey];
        if (local != null) {
          await ref.read(outcomesProvider.notifier).save(OutcomeRecord(
                idempotencyKey: local.idempotencyKey,
                outcome: local.outcome,
                note: local.note,
                savedAt: DateTime.now().toUtc(),
                phoneNumber: local.phoneNumber,
                contactName: local.contactName,
                callStartedAt: local.callStartedAt,
              ));
        }
      } else {
        await _api.markDone(item.callId);
      }
      await FollowUpReminders.cancelFor(item.idempotencyKey);
    } catch (e) {
      if (before != null) state = AsyncData(before);
      rethrow;
    }
  }

  static bool _same(FollowUp a, FollowUp b) =>
      a.kind == b.kind && a.idempotencyKey == b.idempotencyKey;

  Future<void> _writeCache(Map<String, Object?> data, DateTime loadedAt) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        cacheKey,
        jsonEncode({'loaded_at': loadedAt.toIso8601String(), 'data': data}),
      );
    } catch (_) {}
  }

  Future<FollowUpList?> _readCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(cacheKey);
      if (raw == null) return null;
      final json = jsonDecode(raw) as Map<String, Object?>;
      final loadedAt = DateTime.tryParse(json['loaded_at'] as String? ?? '');
      final data = json['data'];
      if (loadedAt == null || data is! Map) return null;
      return FollowUpList.fromJson(
        data.cast<String, Object?>(),
        loadedAt: loadedAt,
        fromCache: true,
      );
    } catch (_) {
      return null;
    }
  }
}

final followUpsProvider =
    AsyncNotifierProvider<FollowUpsController, FollowUpList>(
  FollowUpsController.new,
);

/// The list as the tab shows it: the server's, corrected by what the employee
/// recorded on this phone since it was loaded.
final followUpViewProvider = Provider<AsyncValue<FollowUpList>>((ref) {
  final server = ref.watch(followUpsProvider);
  final local = ref.watch(outcomesProvider).value ?? const {};
  return server.whenData((list) => mergeLocal(list, local));
});

/// Public for tests. A local record newer than the list wins for its call:
/// a follow-up set on the phone appears at once, and one cleared on the phone
/// disappears at once, without waiting for the next server load.
List<FollowUp> mergeScheduled(
  List<FollowUp> server,
  Map<String, OutcomeRecord> local,
  DateTime loadedAt,
) {
  final newer = {
    for (final r in local.values)
      if (r.savedAt.isAfter(loadedAt) || r.delivery == OutcomeDelivery.pending)
        r.idempotencyKey: r,
  };
  final result = <FollowUp>[
    for (final f in server)
      if (!newer.containsKey(f.idempotencyKey)) f,
  ];
  for (final r in newer.values) {
    if (r.followUpAt == null || r.delivery == OutcomeDelivery.rejected) continue;
    final onServer =
        server.where((f) => f.idempotencyKey == r.idempotencyKey).firstOrNull;
    result.add(onServer == null
        ? FollowUp.fromLocal(r)
        : FollowUp(
            kind: FollowUpKind.scheduled,
            callId: onServer.callId,
            idempotencyKey: r.idempotencyKey,
            phoneNumber: onServer.phoneNumber,
            normalizedNumber: onServer.normalizedNumber,
            contactName: onServer.contactName,
            isWhatsApp: onServer.isWhatsApp,
            startedAt: onServer.startedAt,
            outcome: r.outcome,
            note: r.note,
            followUpAt: r.followUpAt,
          ));
  }
  result.sort((a, b) => (a.followUpAt ?? a.startedAt)
      .compareTo(b.followUpAt ?? b.startedAt));
  return result;
}

@visibleForTesting
FollowUpList mergeLocal(FollowUpList list, Map<String, OutcomeRecord> local) {
  if (local.isEmpty) return list;
  return FollowUpList(
    scheduled: mergeScheduled(list.scheduled, local, list.loadedAt),
    missed: list.missed,
    missedWindowDays: list.missedWindowDays,
    loadedAt: list.loadedAt,
    fromCache: list.fromCache,
  );
}

/// What the Follow-ups tab badge counts.
final followUpBadgeProvider = Provider<int>((ref) {
  final list = ref.watch(followUpViewProvider).value;
  return list?.actionableCount(DateTime.now().toUtc()) ?? 0;
});

/// The reminder notifications for scheduled follow-ups.
abstract final class FollowUpReminders {
  static const _idsKey = 'follow_up_reminder_ids_v1';

  /// The soonest this many are armed; the rest wait for the next load.
  static const maxArmed = 40;

  /// Stable per call, clear of the ids the app's other notifications use
  /// (1001-1007 and the native workers').
  static int idFor(String idempotencyKey) {
    var hash = 0x811c9dc5;
    for (final unit in idempotencyKey.codeUnits) {
      hash = ((hash ^ unit) * 0x01000193) & 0x7fffffff;
    }
    return 2000000 + hash % 1000000;
  }

  /// Arms one reminder per future follow-up and cancels any that are no
  /// longer open.
  static Future<void> sync(
    List<FollowUp> serverScheduled,
    Map<String, OutcomeRecord>? local,
  ) async {
    try {
      final now = DateTime.now().toUtc();
      final loadedAt = now.subtract(const Duration(seconds: 1));
      final all = mergeScheduled(serverScheduled, local ?? const {}, loadedAt);
      final upcoming = all
          .where((f) => f.followUpAt != null && f.followUpAt!.isAfter(now))
          .take(maxArmed)
          .toList();

      final prefs = await SharedPreferences.getInstance();
      final previous = (prefs.getStringList(_idsKey) ?? const [])
          .map(int.tryParse)
          .whereType<int>()
          .toSet();
      final next = <int>{};
      for (final f in upcoming) {
        final id = idFor(f.idempotencyKey);
        next.add(id);
        final who = (f.contactName?.trim().isNotEmpty ?? false)
            ? f.contactName!.trim()
            : (f.canDial ? f.dialNumber : 'your client');
        final note = f.note?.trim();
        await NotificationService.instance.scheduleFollowUp(
          id: id,
          title: 'Follow up with $who',
          body: (note != null && note.isNotEmpty)
              ? note
              : '${f.outcome?.label ?? 'Follow-up'} · tap to open your follow-ups',
          at: f.followUpAt!,
        );
      }
      for (final id in previous.difference(next)) {
        await NotificationService.instance.cancel(id);
      }
      await prefs.setStringList(_idsKey, [for (final id in next) '$id']);
    } catch (e) {
      debugPrint('Could not arm follow-up reminders: $e');
    }
  }

  static Future<void> cancelFor(String idempotencyKey) =>
      NotificationService.instance.cancel(idFor(idempotencyKey));

  /// Arms (or, with no future follow-up, cancels) the reminder for the one
  /// outcome just saved — so it works offline, before the list can reload.
  static Future<void> armOne(OutcomeRecord r) async {
    try {
      final id = idFor(r.idempotencyKey);
      final prefs = await SharedPreferences.getInstance();
      final ids = (prefs.getStringList(_idsKey) ?? const []).toSet();
      final at = r.followUpAt;
      if (at == null || !at.isAfter(DateTime.now().toUtc())) {
        await NotificationService.instance.cancel(id);
        ids.remove('$id');
      } else {
        final who = (r.contactName?.trim().isNotEmpty ?? false)
            ? r.contactName!.trim()
            : ((r.phoneNumber?.isNotEmpty ?? false) ? r.phoneNumber! : 'your client');
        final note = r.note?.trim();
        await NotificationService.instance.scheduleFollowUp(
          id: id,
          title: 'Follow up with $who',
          body: (note != null && note.isNotEmpty)
              ? note
              : '${r.outcome.label} · tap to open your follow-ups',
          at: at,
        );
        ids.add('$id');
      }
      await prefs.setStringList(_idsKey, ids.toList());
    } catch (e) {
      debugPrint('Could not arm the follow-up reminder: $e');
    }
  }
}
