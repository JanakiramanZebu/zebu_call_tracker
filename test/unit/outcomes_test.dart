import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zebu_call_tracker/core/errors/api_exceptions.dart';
import 'package:zebu_call_tracker/features/outcomes/data/follow_ups_controller.dart';
import 'package:zebu_call_tracker/features/outcomes/data/outcome_repository.dart';
import 'package:zebu_call_tracker/features/outcomes/data/outcomes_controller.dart';
import 'package:zebu_call_tracker/features/outcomes/domain/call_outcome.dart';

/// Answers every send with [next]; records what it was sent.
class _FakeApi implements OutcomeApi {
  OutcomeSendResult next = OutcomeSendResult.sent;
  final sent = <OutcomeRecord>[];

  @override
  Future<OutcomeSendResult> send(OutcomeRecord record) async {
    sent.add(record);
    return next;
  }

  @override
  Future<Map<String, Object?>> followUps() async => {};

  @override
  Future<void> markDone(String callId) async {}
}

OutcomeRecord _record(
  String key, {
  CallOutcome outcome = CallOutcome.callBack,
  DateTime? followUpAt,
  DateTime? savedAt,
  OutcomeDelivery delivery = OutcomeDelivery.pending,
}) =>
    OutcomeRecord(
      idempotencyKey: key,
      outcome: outcome,
      note: 'Send the brochure',
      followUpAt: followUpAt,
      savedAt: savedAt ?? DateTime.utc(2026, 12, 2, 10),
      delivery: delivery,
      phoneNumber: '+919876543210',
      contactName: 'Ravi',
      callStartedAt: DateTime.utc(2026, 12, 2, 9, 55),
    );

Map<String, Object?> _serverCall(String key, {String kind = 'scheduled', String? followUp}) => {
      'kind': kind,
      'call': {
        'id': 'call_$key',
        'idempotency_key': key,
        'phone_number': '9876543210',
        'normalized_phone_number': '+919876543210',
        'contact_name': 'Ravi',
        'direction': 'incoming',
        'status': kind == 'missed' ? 'missed' : 'ended',
        'channel': 'cellular',
        'started_at': '2026-12-02T09:00:00Z',
        'duration_seconds': kind == 'missed' ? 0 : 64,
      },
      'outcome': kind == 'missed' ? null : 'call_back',
      'note': null,
      'follow_up_at': followUp,
      'missed_count': kind == 'missed' ? 2 : 1,
    };

void main() {
  group('OutcomeRecord', () {
    test('survives a round trip through the phone store', () {
      final r = _record('k1', followUpAt: DateTime.utc(2026, 12, 3, 4, 30));
      final back = OutcomeRecord.fromJson(r.toJson())!;
      expect(back.idempotencyKey, 'k1');
      expect(back.outcome, CallOutcome.callBack);
      expect(back.note, 'Send the brochure');
      expect(back.followUpAt, DateTime.utc(2026, 12, 3, 4, 30));
      expect(back.delivery, OutcomeDelivery.pending);
      expect(back.contactName, 'Ravi');
    });

    test('sends the server wire shape', () {
      final wire = _record('k1', followUpAt: DateTime.utc(2026, 12, 3, 4, 30)).toWire();
      expect(wire, {
        'idempotency_key': 'k1',
        'outcome': 'call_back',
        'note': 'Send the brochure',
        'follow_up_at': '2026-12-03T04:30:00.000Z',
      });
    });

    test('an unreadable entry is skipped, not fatal', () {
      expect(OutcomeRecord.fromJson({'key': 'k1', 'outcome': 'maybe', 'saved_at': '2026-12-02'}), isNull);
      expect(OutcomeRecord.fromJson({'outcome': 'interested'}), isNull);
    });

    test('every outcome maps to the server enum', () {
      expect(CallOutcome.values.map((o) => o.wire), [
        'interested',
        'call_back',
        'not_interested',
        'converted',
        'wrong_number',
        'other',
      ]);
      for (final o in CallOutcome.values) {
        expect(CallOutcome.parse(o.wire), o);
      }
    });
  });

  group('OutcomeRepository.classify', () {
    ApiException err(int? status, [String code = 'X']) =>
        ApiException(code: code, message: '', statusCode: status);

    test('the call not being uploaded yet is retried', () {
      expect(OutcomeRepository.classify(err(404, 'CALL_NOT_FOUND')), OutcomeSendResult.retryLater);
    });

    test('no network, rate limits and server errors are retried', () {
      expect(OutcomeRepository.classify(err(null, 'NETWORK_ERROR')), OutcomeSendResult.retryLater);
      expect(OutcomeRepository.classify(err(429)), OutcomeSendResult.retryLater);
      expect(OutcomeRepository.classify(err(503)), OutcomeSendResult.retryLater);
    });

    test('a refusal is final', () {
      expect(OutcomeRepository.classify(err(422)), OutcomeSendResult.rejected);
      expect(OutcomeRepository.classify(err(403)), OutcomeSendResult.rejected);
    });
  });

  group('OutcomesController', () {
    late _FakeApi api;
    late ProviderContainer container;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      api = _FakeApi();
      container = ProviderContainer(
        overrides: [outcomeApiProvider.overrideWithValue(api)],
      );
    });

    tearDown(() => container.dispose());

    test('a sent outcome is marked sent and kept on the phone', () async {
      await container.read(outcomesProvider.future);
      final result = await container.read(outcomesProvider.notifier).save(_record('k1'));

      expect(result, OutcomeSendResult.sent);
      expect(container.read(outcomesProvider).value!['k1']!.delivery, OutcomeDelivery.sent);

      // A fresh start reads it back from storage.
      final again = ProviderContainer(overrides: [outcomeApiProvider.overrideWithValue(api)]);
      addTearDown(again.dispose);
      final stored = await again.read(outcomesProvider.future);
      expect(stored['k1']!.outcome, CallOutcome.callBack);
      expect(stored['k1']!.delivery, OutcomeDelivery.sent);
    });

    test('an outcome for a call not yet uploaded waits, then goes on flush', () async {
      await container.read(outcomesProvider.future);
      api.next = OutcomeSendResult.retryLater;
      await container.read(outcomesProvider.notifier).save(_record('k1'));
      expect(container.read(outcomesProvider).value!['k1']!.delivery, OutcomeDelivery.pending);

      api.next = OutcomeSendResult.sent;
      await container.read(outcomesProvider.notifier).flushPending();

      expect(api.sent.length, 2);
      expect(container.read(outcomesProvider).value!['k1']!.delivery, OutcomeDelivery.sent);
    });

    test('a refused outcome is not sent again', () async {
      await container.read(outcomesProvider.future);
      api.next = OutcomeSendResult.rejected;
      await container.read(outcomesProvider.notifier).save(_record('k1'));
      await container.read(outcomesProvider.notifier).flushPending();

      expect(api.sent.length, 1);
      expect(container.read(outcomesProvider).value!['k1']!.delivery, OutcomeDelivery.rejected);
    });

    test('prune keeps everything unsent and drops old sent records', () {
      final now = DateTime.utc(2026, 12, 2);
      final kept = OutcomesController.prune([
        _record('old-pending', savedAt: now.subtract(const Duration(days: 90))),
        _record('old-sent',
            savedAt: now.subtract(const Duration(days: 90)), delivery: OutcomeDelivery.sent),
        _record('new-sent', savedAt: now, delivery: OutcomeDelivery.sent),
      ], now);
      expect(kept.map((r) => r.idempotencyKey), containsAll(['old-pending', 'new-sent']));
      expect(kept.map((r) => r.idempotencyKey), isNot(contains('old-sent')));
    });
  });

  group('FollowUpList', () {
    test('parses the server list and counts what needs doing', () {
      final list = FollowUpList.fromJson({
        'scheduled': [
          _serverCall('due', followUp: '2026-12-02T08:00:00Z'),
          _serverCall('later', followUp: '2026-12-05T08:00:00Z'),
        ],
        'missed': [_serverCall('m1', kind: 'missed')],
        'missed_window_days': 7,
      }, loadedAt: DateTime.utc(2026, 12, 2, 10));

      expect(list.scheduled.length, 2);
      expect(list.missed.single.missedCount, 2);
      expect(list.missed.single.kind, FollowUpKind.missed);
      expect(list.scheduled.first.dialNumber, '+919876543210');
      // One due follow-up and one missed call; the later one is not due yet.
      expect(list.actionableCount(DateTime.utc(2026, 12, 2, 10)), 2);
    });

    test('skips malformed rows', () {
      final list = FollowUpList.fromJson({
        'scheduled': [
          {'kind': 'scheduled', 'call': {'id': 'x'}},
          'nonsense',
        ],
        'missed': null,
      }, loadedAt: DateTime.utc(2026));
      expect(list.scheduled, isEmpty);
      expect(list.missed, isEmpty);
    });
  });

  group('mergeScheduled', () {
    final loadedAt = DateTime.utc(2026, 12, 2, 10);
    final server = FollowUpList.fromJson({
      'scheduled': [_serverCall('k1', followUp: '2026-12-03T04:30:00Z')],
      'missed': [],
    }, loadedAt: loadedAt).scheduled;

    test('a follow-up recorded on the phone shows before the server has it', () {
      final merged = mergeScheduled(server, {
        'k2': _record('k2', followUpAt: DateTime.utc(2026, 12, 2, 12)),
      }, loadedAt);
      expect(merged.map((f) => f.idempotencyKey), ['k2', 'k1']);
      expect(merged.first.localOnly, isTrue);
    });

    test('a follow-up cleared on the phone leaves at once', () {
      final merged = mergeScheduled(server, {
        'k1': _record('k1',
            outcome: CallOutcome.converted, savedAt: loadedAt.add(const Duration(minutes: 1))),
      }, loadedAt);
      expect(merged, isEmpty);
    });

    test('an older local copy does not override the server', () {
      final merged = mergeScheduled(server, {
        'k1': _record('k1',
            savedAt: loadedAt.subtract(const Duration(hours: 1)), delivery: OutcomeDelivery.sent),
      }, loadedAt);
      expect(merged.single.followUpAt, DateTime.utc(2026, 12, 3, 4, 30));
      expect(merged.single.localOnly, isFalse);
    });

    test('a refused outcome is not listed', () {
      final merged = mergeScheduled(const [], {
        'k3': _record('k3',
            followUpAt: DateTime.utc(2026, 12, 2, 12), delivery: OutcomeDelivery.rejected,
            savedAt: loadedAt.add(const Duration(minutes: 1))),
      }, loadedAt);
      expect(merged, isEmpty);
    });
  });

  group('FollowUpReminders.idFor', () {
    test('is stable and clear of the app\'s other notification ids', () {
      final a = FollowUpReminders.idFor('6f1c2b3a-0000-5000-8000-000000000001');
      expect(FollowUpReminders.idFor('6f1c2b3a-0000-5000-8000-000000000001'), a);
      expect(a, inInclusiveRange(2000000, 2999999));
      expect(FollowUpReminders.idFor('another-key'), isNot(a));
    });
  });
}
