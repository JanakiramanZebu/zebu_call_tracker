import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../domain/call_outcome.dart';
import 'outcome_repository.dart';

/// Outcomes recorded on this phone, keyed by the call's idempotency key.
///
/// Saved on the phone first, then sent. Sending is Dart's job, not the native
/// uploader's: an outcome is something the employee types with the app open,
/// so the engine is alive when it is made. Anything the server has not taken
/// yet — usually because the call itself is still waiting to upload — is sent
/// again by [flushPending], which the shell calls on every catch-up (launch,
/// resume, reconnect) and the Follow-ups tab calls on refresh.
class OutcomesController extends AsyncNotifier<Map<String, OutcomeRecord>> {
  /// SharedPreferences key. Versioned so a future shape change can start clean.
  static const storageKey = 'call_outcomes_v1';

  /// Older records the server already has are dropped past this many.
  static const maxRecords = 400;
  static const keepSentFor = Duration(days: 45);

  Future<void>? _flushing;

  @override
  Future<Map<String, OutcomeRecord>> build() => _load();

  OutcomeApi get _api => ref.read(outcomeApiProvider);

  Future<Map<String, OutcomeRecord>> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(storageKey);
      if (raw == null || raw.isEmpty) return {};
      final decoded = jsonDecode(raw);
      if (decoded is! List) return {};
      final records = <String, OutcomeRecord>{};
      for (final item in decoded) {
        if (item is! Map) continue;
        final r = OutcomeRecord.fromJson(item.cast<String, Object?>());
        if (r != null) records[r.idempotencyKey] = r;
      }
      return records;
    } catch (e) {
      debugPrint('Could not read saved outcomes: $e');
      return {};
    }
  }

  Future<void> _persist(Map<String, OutcomeRecord> records) async {
    final prefs = await SharedPreferences.getInstance();
    final list = prune(records.values, DateTime.now().toUtc())
        .map((r) => r.toJson())
        .toList();
    await prefs.setString(storageKey, jsonEncode(list));
  }

  /// What is kept on the phone: everything not yet sent, and the newest of the
  /// rest. Public for tests.
  @visibleForTesting
  static List<OutcomeRecord> prune(Iterable<OutcomeRecord> records, DateTime now) {
    final sorted = records.toList()..sort((a, b) => b.savedAt.compareTo(a.savedAt));
    final kept = <OutcomeRecord>[];
    for (final r in sorted) {
      final unsent = r.delivery == OutcomeDelivery.pending;
      final fresh = now.difference(r.savedAt) < keepSentFor;
      if (unsent || (fresh && kept.length < maxRecords)) kept.add(r);
    }
    return kept;
  }

  Future<Map<String, OutcomeRecord>> _current() async =>
      state.value ?? await future;

  /// Records an outcome and tries to send it straight away. Returns how the
  /// first attempt went; a [OutcomeSendResult.retryLater] is not a failure.
  Future<OutcomeSendResult> save(OutcomeRecord record) async {
    final pending = record.copyWith(delivery: OutcomeDelivery.pending);
    final records = {...await _current(), pending.idempotencyKey: pending};
    state = AsyncData(records);
    await _persist(records);
    return _sendOne(pending);
  }

  Future<OutcomeSendResult> _sendOne(OutcomeRecord record) async {
    final result = await _api.send(record);
    final delivery = switch (result) {
      OutcomeSendResult.sent => OutcomeDelivery.sent,
      OutcomeSendResult.rejected => OutcomeDelivery.rejected,
      OutcomeSendResult.retryLater => OutcomeDelivery.pending,
    };
    if (delivery != OutcomeDelivery.pending) {
      final records = {...await _current()};
      final latest = records[record.idempotencyKey];
      // Edited again while this send was in flight: the newer one wins and is
      // sent on its own.
      if (latest != null && latest.savedAt == record.savedAt) {
        records[record.idempotencyKey] = latest.copyWith(delivery: delivery);
        state = AsyncData(records);
        await _persist(records);
      }
    }
    return result;
  }

  /// Sends every outcome the server has not taken yet. Single-flight.
  Future<void> flushPending() {
    return _flushing ??= () async {
      try {
        final pending = (await _current())
            .values
            .where((r) => r.delivery == OutcomeDelivery.pending)
            .toList();
        for (final r in pending) {
          await _sendOne(r);
        }
      } catch (e) {
        debugPrint('Outcome flush stopped: $e');
      } finally {
        _flushing = null;
      }
    }();
  }
}

final outcomesProvider =
    AsyncNotifierProvider<OutcomesController, Map<String, OutcomeRecord>>(
  OutcomesController.new,
);

/// One call's outcome, for the call screens.
final outcomeForCallProvider =
    Provider.family<OutcomeRecord?, String>((ref, idempotencyKey) {
  return ref.watch(
    outcomesProvider.select((a) => a.value?[idempotencyKey]),
  );
});
