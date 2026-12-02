import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/errors/api_exceptions.dart';
import '../../../core/network/api_client.dart';
import '../../../core/network/api_client_provider.dart';
import '../../../core/network/api_endpoints.dart';
import '../domain/call_outcome.dart';

/// How the server answered an outcome.
enum OutcomeSendResult {
  /// Stored.
  sent,

  /// The call itself is not on the server yet (404 CALL_NOT_FOUND), or the
  /// phone could not reach it. Send again later.
  retryLater,

  /// Refused for good (422, or 403). Do not send again.
  rejected,
}

/// The server side of outcomes and follow-ups. An interface so the
/// controllers can be tested without a network.
abstract interface class OutcomeApi {
  Future<OutcomeSendResult> send(OutcomeRecord record);

  /// The raw `data` of `GET /calls/follow-ups`. Throws [ApiException].
  Future<Map<String, Object?>> followUps();

  /// Throws [ApiException].
  Future<void> markDone(String callId);
}

class OutcomeRepository implements OutcomeApi {
  OutcomeRepository(this._api);

  final ApiClient _api;

  @override
  Future<OutcomeSendResult> send(OutcomeRecord record) async {
    try {
      await _api.put<Object?>(ApiEndpoints.callOutcome, data: record.toWire());
      return OutcomeSendResult.sent;
    } on ApiException catch (e) {
      return classify(e);
    }
  }

  /// Pulled out so the rule is testable: only a definite "no" stops retries.
  static OutcomeSendResult classify(ApiException e) {
    final status = e.statusCode;
    if (status == 422 || status == 403 || status == 400) {
      return OutcomeSendResult.rejected;
    }
    // 404 CALL_NOT_FOUND is the normal state until the call has synced;
    // 401 (session), 409, 429, 5xx and no network all clear up on their own.
    return OutcomeSendResult.retryLater;
  }

  @override
  Future<Map<String, Object?>> followUps() async {
    final res = await _api.get<Map<String, dynamic>>(
      ApiEndpoints.followUps,
      decoder: (d) => (d as Map).cast<String, dynamic>(),
    );
    return (res.data ?? const <String, dynamic>{}).cast<String, Object?>();
  }

  @override
  Future<void> markDone(String callId) async {
    await _api.post<Object?>(ApiEndpoints.followUpDone(callId));
  }
}

final outcomeApiProvider = Provider<OutcomeApi>(
  (ref) => OutcomeRepository(ref.watch(apiClientProvider)),
);
