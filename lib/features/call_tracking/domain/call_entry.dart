import '../../../core/network/call_wire_format.dart';
import '../../../core/platform/native_call_bridge.dart';
import '../../../core/storage/app_database.dart';
import '../../recording/domain/recording_matcher.dart';

/// Where a call record stands with the server.
///
/// Distinct from [RecordingMatchStatus]: a call can be uploaded while its
/// recording is still queued, and re-uploading must never disturb a settled
/// association.
enum UploadState { pending, uploading, uploaded, failed }

/// One call as the UI needs it: the log row, whatever recording was matched to
/// it, and its sync state.
///
/// Deliberately immutable and free of platform types beyond the DTOs, so screens
/// can be built and tested without a device.
class CallEntry {
  const CallEntry({
    required this.row,
    required this.match,
    this.uploadState = UploadState.pending,
    this.contactName,
    this.isWhatsApp = false,
    String? idempotencyKey,
  }) : _idempotencyKey = idempotencyKey;

  final CallLogRow row;
  final String? _idempotencyKey;

  /// The key the server knows this call by (`idempotency_key`). The feed sets
  /// it; for a call-log row without one it is derived the same way the
  /// uploader derives it, so the two always agree.
  String get idempotencyKey =>
      _idempotencyKey ??
      CallWireIdentity.key(
        startedAtMillis: row.dateMillis ?? 0,
        rawNumber: row.number,
      );

  /// A WhatsApp call, captured from WhatsApp's notifications rather than the
  /// call log. [row] is synthesised from the outbox row.
  final bool isWhatsApp;
  final RecordingMatch match;
  final UploadState uploadState;

  /// Resolved from Contacts. Null is normal — permission may be denied, or the
  /// number may simply not be saved.
  final String? contactName;

  /// What to show as the primary line. Falls back through contact name, cached
  /// name from the log, then a description of why there is no name — never an
  /// empty string.
  String get displayTitle {
    final name = contactName ?? row.cachedName;
    if (name != null && name.trim().isNotEmpty) return name;
    return switch (row.presentation) {
      NumberPresentation.restricted => 'Private number',
      NumberPresentation.payphone => 'Payphone',
      NumberPresentation.unknown => 'Unknown number',
      NumberPresentation.allowed => 'Unknown number',
    };
  }

  bool get hasName =>
      (contactName ?? row.cachedName)?.trim().isNotEmpty ?? false;

  int get durationSeconds => row.durationSeconds ?? 0;

  bool get isConnected => durationSeconds > 0;

  DateTime? get startedAtUtc => row.startedAtUtc;

  RecordingCandidate? get recording =>
      match.status == RecordingMatchStatus.matched ? match.candidate : null;

  bool get needsReview => match.status == RecordingMatchStatus.ambiguous;
}

/// Aggregates for the dashboard. Computed over a day's entries in one pass —
/// with thousands of records on device, four separate `.where()` walks would be
/// four times the work for no benefit.
class CallStats {
  const CallStats({
    required this.incoming,
    required this.outgoing,
    required this.missed,
    required this.rejected,
    required this.neverAttended,
    required this.notPickupByClient,
    required this.uniqueCalls,
    required this.answered,
    required this.talkTimeSeconds,
    required this.incomingDurationSeconds,
    required this.outgoingDurationSeconds,
    required this.recordingsMatched,
    required this.callsByHour,
  });

  final int incoming;
  final int outgoing;
  final int missed;
  final int rejected;
  final int neverAttended;
  final int notPickupByClient;
  final int uniqueCalls;
  final int answered;
  final int talkTimeSeconds;
  final int incomingDurationSeconds;
  final int outgoingDurationSeconds;
  final int recordingsMatched;

  /// Connected-call counts indexed by local hour, 0–23. Drives peak-time.
  final List<int> callsByHour;

  int get total => incoming + outgoing + missed + rejected;

  int get averageDurationSeconds =>
      answered == 0 ? 0 : talkTimeSeconds ~/ answered;

  double get answeredRate => total == 0 ? 0 : answered / total * 100;

  /// Share of calls that came in and were never answered — [neverAttended],
  /// the figure the dashboard's Missed tile shows, so the two agree.
  double get missedRate => total == 0 ? 0 : neverAttended / total * 100;

  /// Busiest two-hour band, or null when there is nothing to rank.
  ///
  /// Returned as the start hour of the band in local time. The dashboard used
  /// to print a hardcoded "10 AM – 12 PM" here regardless of the data.
  int? get peakHourStart {
    if (callsByHour.length != 24) return null;
    int? bestHour;
    var bestCount = 0;
    for (var h = 0; h < 24; h++) {
      final count = callsByHour[h] + callsByHour[(h + 1) % 24];
      if (count > bestCount) {
        bestCount = count;
        bestHour = h;
      }
    }
    return bestCount == 0 ? null : bestHour;
  }

  static const empty = CallStats(
    incoming: 0,
    outgoing: 0,
    missed: 0,
    rejected: 0,
    neverAttended: 0,
    notPickupByClient: 0,
    uniqueCalls: 0,
    answered: 0,
    talkTimeSeconds: 0,
    incomingDurationSeconds: 0,
    outgoingDurationSeconds: 0,
    recordingsMatched: 0,
    callsByHour: _noCalls,
  );

  static const _noCalls = <int>[
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
  ];

  factory CallStats.from(Iterable<CallEntry> entries) {
    var incoming = 0,
        outgoing = 0,
        missed = 0,
        rejected = 0,
        neverAttended = 0,
        notPickupByClient = 0,
        answered = 0,
        talk = 0,
        incomingTalk = 0,
        outgoingTalk = 0,
        matched = 0;

    final uniqueNumbers = <String>{};
    final byHour = List<int>.filled(24, 0);

    for (final e in entries) {
      final key = personKey(e.row.number);
      if (key != null) uniqueNumbers.add(key);

      final startedAt = e.row.startedAtUtc?.toLocal();
      if (startedAt != null && e.isConnected) byHour[startedAt.hour]++;

      switch (e.row.direction) {
        case CallDirection.incoming:
          incoming++;
          if (e.isConnected) {
            incomingTalk += e.durationSeconds;
          } else {
            neverAttended++;
          }
        case CallDirection.outgoing:
          outgoing++;
          if (e.isConnected) {
            outgoingTalk += e.durationSeconds;
          } else {
            notPickupByClient++;
          }
        case CallDirection.missed:
          missed++;
          neverAttended++;
        case CallDirection.rejected:
        case CallDirection.blocked:
          rejected++;
        case CallDirection.voicemail:
        case CallDirection.unknown:
          break;
      }

      if (e.isConnected) {
        answered++;
        talk += e.durationSeconds;
      }

      if (e.recording != null) matched++;
    }

    return CallStats(
      incoming: incoming,
      outgoing: outgoing,
      missed: missed,
      rejected: rejected,
      neverAttended: neverAttended,
      notPickupByClient: notPickupByClient,
      uniqueCalls: uniqueNumbers.length,
      answered: answered,
      talkTimeSeconds: talk,
      incomingDurationSeconds: incomingTalk,
      outgoingDurationSeconds: outgoingTalk,
      recordingsMatched: matched,
      callsByHour: byHour,
    );
  }

  /// Normalises a number down to what makes two records the same client.
  ///
  /// Unique-contact counts used the raw string, so `+919876543210`,
  /// `09876543210` and `98765 43210` — one client — counted as three. Compares
  /// on the last 10 digits, which is the national significant number in the
  /// only market this ships to and is stable across the formats OEM dialers
  /// write into the call log.
  static String? personKey(String? raw) {
    if (raw == null) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed == 'Unknown' || trimmed == 'withheld') {
      return null;
    }
    final digits = trimmed.replaceAll(_nonDigits, '');
    if (digits.isEmpty) return trimmed.toLowerCase(); // short codes, SIP ids
    return digits.length <= 10
        ? digits
        : digits.substring(digits.length - 10);
  }

  static final _nonDigits = RegExp(r'[^0-9]');

  factory CallStats.fromLocalCalls(Iterable<LocalCall> calls) {
    var incoming = 0,
        outgoing = 0,
        missed = 0,
        rejected = 0,
        neverAttended = 0,
        notPickupByClient = 0,
        answered = 0,
        talk = 0,
        incomingTalk = 0,
        outgoingTalk = 0,
        matched = 0;

    final uniqueNumbers = <String>{};
    final byHour = List<int>.filled(24, 0);

    for (final c in calls) {
      // Prefer the normalised column the ingest pipeline already computed;
      // fall back to normalising the raw value the same way the feed does, so
      // both factories agree on what "unique" means.
      final key = personKey(c.normalizedPhoneNumber ?? c.phoneNumber);
      if (key != null) uniqueNumbers.add(key);

      final dir = c.direction.toLowerCase();
      final status = c.status.toLowerCase();
      final isConnected = c.durationSeconds > 0;

      final isMissed = dir == 'missed' || status == 'missed';
      final isRejected = dir == 'rejected' || status == 'rejected';

      if (isMissed) {
        missed++;
        neverAttended++;
      } else if (isRejected) {
        rejected++;
      } else if (dir == 'incoming') {
        incoming++;
        if (isConnected) {
          incomingTalk += c.durationSeconds;
        } else {
          neverAttended++;
        }
      } else if (dir == 'outgoing') {
        outgoing++;
        if (isConnected) {
          outgoingTalk += c.durationSeconds;
        } else {
          notPickupByClient++;
        }
      }

      if (isConnected) {
        answered++;
        talk += c.durationSeconds;
        byHour[c.startedAt.toLocal().hour]++;
      }

      if (c.hasRecording) matched++;
    }

    return CallStats(
      incoming: incoming,
      outgoing: outgoing,
      missed: missed,
      rejected: rejected,
      neverAttended: neverAttended,
      notPickupByClient: notPickupByClient,
      uniqueCalls: uniqueNumbers.length,
      answered: answered,
      talkTimeSeconds: talk,
      incomingDurationSeconds: incomingTalk,
      outgoingDurationSeconds: outgoingTalk,
      recordingsMatched: matched,
      callsByHour: byHour,
    );
  }
}
