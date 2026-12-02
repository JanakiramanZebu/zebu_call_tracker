import 'package:flutter/material.dart';

import '../../../core/theme/design_tokens.dart';

/// What came of a call, as the employee records it after hanging up.
///
/// The wire values are the server's `CallOutcome` enum
/// (`PUT /calls/outcome`, docs/MOBILE_API.md §14). Labels match the console's
/// word for word, so a manager and the employee use the same words.
enum CallOutcome {
  interested('interested', 'Interested', Icons.thumb_up_alt_outlined),
  callBack('call_back', 'Call back', Icons.update_rounded),
  notInterested('not_interested', 'Not interested', Icons.do_not_disturb_on_outlined),
  converted('converted', 'Converted', Icons.verified_outlined),
  wrongNumber('wrong_number', 'Wrong number', Icons.phonelink_erase_rounded),
  other('other', 'Other', Icons.more_horiz_rounded);

  const CallOutcome(this.wire, this.label, this.icon);

  final String wire;
  final String label;
  final IconData icon;

  /// Call back is the one outcome that is mostly about a follow-up, so the
  /// sheet opens its time picker for it.
  bool get suggestsFollowUp => this == CallOutcome.callBack;

  Color color(ZColors z) => switch (this) {
        CallOutcome.interested => z.accent,
        CallOutcome.callBack => z.warn,
        CallOutcome.notInterested => z.ink3,
        CallOutcome.converted => z.ok,
        CallOutcome.wrongNumber => z.danger,
        CallOutcome.other => z.ink3,
      };

  static CallOutcome? parse(Object? wire) {
    for (final o in CallOutcome.values) {
      if (o.wire == wire) return o;
    }
    return null;
  }
}

/// Where an outcome stands with the server.
enum OutcomeDelivery {
  /// Saved on this phone, not yet accepted by the server. Usually because the
  /// call itself has not been uploaded yet (the server answers 404 until it
  /// has), or the phone is offline.
  pending,

  /// The server has it.
  sent,

  /// The server refused it for good (422). Kept so the screen can say so;
  /// never sent again.
  rejected,
}

/// One call's outcome as this phone knows it.
///
/// Keyed by the call's idempotency key, which the phone always has, so an
/// outcome can be recorded the moment the call ends — before the call is
/// uploaded and long before the phone learns the server's id for it.
class OutcomeRecord {
  const OutcomeRecord({
    required this.idempotencyKey,
    required this.outcome,
    required this.savedAt,
    this.note,
    this.followUpAt,
    this.delivery = OutcomeDelivery.pending,
    this.phoneNumber,
    this.contactName,
    this.callStartedAt,
  });

  final String idempotencyKey;
  final CallOutcome outcome;
  final String? note;

  /// UTC. Null: no follow-up.
  final DateTime? followUpAt;
  final DateTime savedAt;
  final OutcomeDelivery delivery;

  // Enough about the call to list a follow-up while the server does not know
  // about it yet (offline, or the call not uploaded).
  final String? phoneNumber;
  final String? contactName;
  final DateTime? callStartedAt;

  OutcomeRecord copyWith({OutcomeDelivery? delivery}) => OutcomeRecord(
        idempotencyKey: idempotencyKey,
        outcome: outcome,
        note: note,
        followUpAt: followUpAt,
        savedAt: savedAt,
        delivery: delivery ?? this.delivery,
        phoneNumber: phoneNumber,
        contactName: contactName,
        callStartedAt: callStartedAt,
      );

  /// The request body for `PUT /calls/outcome`.
  Map<String, Object?> toWire() => {
        'idempotency_key': idempotencyKey,
        'outcome': outcome.wire,
        'note': note,
        'follow_up_at': followUpAt?.toUtc().toIso8601String(),
      };

  Map<String, Object?> toJson() => {
        'key': idempotencyKey,
        'outcome': outcome.wire,
        'note': note,
        'follow_up_at': followUpAt?.toUtc().toIso8601String(),
        'saved_at': savedAt.toUtc().toIso8601String(),
        'delivery': delivery.name,
        'number': phoneNumber,
        'name': contactName,
        'started_at': callStartedAt?.toUtc().toIso8601String(),
      };

  /// Null for anything this build cannot read, so one bad entry never takes
  /// the rest of the store down with it.
  static OutcomeRecord? fromJson(Map<String, Object?> json) {
    final key = json['key'];
    final outcome = CallOutcome.parse(json['outcome']);
    final savedAt = DateTime.tryParse(json['saved_at'] as String? ?? '');
    if (key is! String || key.isEmpty || outcome == null || savedAt == null) {
      return null;
    }
    return OutcomeRecord(
      idempotencyKey: key,
      outcome: outcome,
      note: json['note'] as String?,
      followUpAt: DateTime.tryParse(json['follow_up_at'] as String? ?? ''),
      savedAt: savedAt,
      delivery: OutcomeDelivery.values.firstWhere(
        (d) => d.name == json['delivery'],
        orElse: () => OutcomeDelivery.pending,
      ),
      phoneNumber: json['number'] as String?,
      contactName: json['name'] as String?,
      callStartedAt: DateTime.tryParse(json['started_at'] as String? ?? ''),
    );
  }
}

/// One entry on the follow-ups list (`GET /calls/follow-ups`).
class FollowUp {
  const FollowUp({
    required this.kind,
    required this.callId,
    required this.idempotencyKey,
    required this.phoneNumber,
    required this.startedAt,
    this.normalizedNumber,
    this.contactName,
    this.isWhatsApp = false,
    this.outcome,
    this.note,
    this.followUpAt,
    this.missedCount = 1,
    this.localOnly = false,
  });

  final FollowUpKind kind;

  /// Server call id. Empty for a follow-up only this phone knows about yet.
  final String callId;
  final String idempotencyKey;
  final String phoneNumber;
  final String? normalizedNumber;
  final String? contactName;
  final bool isWhatsApp;
  final DateTime startedAt;
  final CallOutcome? outcome;
  final String? note;

  /// UTC. Scheduled follow-ups only.
  final DateTime? followUpAt;
  final int missedCount;

  /// Recorded on this phone and not on the server yet, so it cannot be
  /// closed through the server.
  final bool localOnly;

  /// The number to dial: the normalised one when the server has it.
  String get dialNumber => normalizedNumber ?? phoneNumber;

  /// A withheld or "Unknown" WhatsApp caller has nothing to dial.
  bool get canDial {
    final n = dialNumber.trim();
    return n.isNotEmpty && n.toLowerCase() != 'unknown';
  }

  bool isDue(DateTime now) =>
      kind == FollowUpKind.scheduled &&
      followUpAt != null &&
      !followUpAt!.isAfter(now);

  static FollowUp? fromJson(Map<String, Object?> json) {
    final call = json['call'];
    if (call is! Map) return null;
    final startedAt = DateTime.tryParse(call['started_at'] as String? ?? '');
    final id = call['id'];
    final key = call['idempotency_key'];
    if (startedAt == null || id is! String || key is! String) return null;
    return FollowUp(
      kind: json['kind'] == 'missed' ? FollowUpKind.missed : FollowUpKind.scheduled,
      callId: id,
      idempotencyKey: key,
      phoneNumber: call['phone_number'] as String? ?? '',
      normalizedNumber: call['normalized_phone_number'] as String?,
      contactName: call['contact_name'] as String?,
      isWhatsApp: (call['channel'] as String? ?? 'cellular') != 'cellular',
      startedAt: startedAt,
      outcome: CallOutcome.parse(json['outcome']),
      note: json['note'] as String?,
      followUpAt: DateTime.tryParse(json['follow_up_at'] as String? ?? ''),
      missedCount: (json['missed_count'] as num?)?.toInt() ?? 1,
    );
  }

  /// A follow-up the employee just recorded that the server has not accepted
  /// yet. Shown so the list never loses something they asked to be reminded of.
  static FollowUp fromLocal(OutcomeRecord r) => FollowUp(
        kind: FollowUpKind.scheduled,
        callId: '',
        idempotencyKey: r.idempotencyKey,
        phoneNumber: r.phoneNumber ?? '',
        contactName: r.contactName,
        startedAt: r.callStartedAt ?? r.savedAt,
        outcome: r.outcome,
        note: r.note,
        followUpAt: r.followUpAt,
        localOnly: true,
      );
}

enum FollowUpKind { scheduled, missed }

/// `GET /calls/follow-ups`, as last loaded.
class FollowUpList {
  const FollowUpList({
    required this.scheduled,
    required this.missed,
    required this.missedWindowDays,
    required this.loadedAt,
    this.fromCache = false,
  });

  static final empty = FollowUpList(
    scheduled: const [],
    missed: const [],
    missedWindowDays: 7,
    loadedAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
  );

  final List<FollowUp> scheduled;
  final List<FollowUp> missed;
  final int missedWindowDays;
  final DateTime loadedAt;

  /// Shown from the last copy saved on the phone; the server was unreachable.
  final bool fromCache;

  /// What the tab badge counts: follow-ups that are due, plus missed calls.
  int actionableCount(DateTime now) =>
      scheduled.where((f) => f.isDue(now)).length + missed.length;

  static FollowUpList fromJson(
    Map<String, Object?> json, {
    required DateTime loadedAt,
    bool fromCache = false,
  }) {
    List<FollowUp> parse(Object? list) => [
          for (final item in (list as List?) ?? const [])
            if (item is Map) FollowUp.fromJson(item.cast<String, Object?>()),
        ].whereType<FollowUp>().toList();

    return FollowUpList(
      scheduled: parse(json['scheduled']),
      missed: parse(json['missed']),
      missedWindowDays: (json['missed_window_days'] as num?)?.toInt() ?? 7,
      loadedAt: loadedAt,
      fromCache: fromCache,
    );
  }
}
