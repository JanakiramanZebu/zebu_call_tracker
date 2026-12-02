import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../core/theme/design_tokens.dart';
import '../../../shared/widgets/ui_kit.dart';
import '../../call_tracking/domain/call_entry.dart';
import '../data/outcomes_controller.dart';
import '../domain/call_outcome.dart';
import 'outcome_sheet.dart';

/// A call's outcome on its details screen: the outcome, the follow-up and the
/// note, or the button that records one.
class CallOutcomeSection extends ConsumerWidget {
  const CallOutcomeSection({super.key, required this.entry});

  final CallEntry entry;

  static final _dayTime = DateFormat('EEE d MMM, h:mm a');

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final z = context.z;
    final record = ref.watch(outcomeForCallProvider(entry.idempotencyKey));
    void open() => OutcomeSheet.show(context, OutcomeTarget.fromEntry(entry));

    if (record == null) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(AppTokens.gutter, 16, AppTokens.gutter, 0),
        child: ZButton(
          label: 'Add outcome',
          icon: Icons.edit_note_rounded,
          variant: ZButtonVariant.outline,
          onPressed: open,
        ),
      );
    }

    final color = record.outcome.color(z);
    final followUp = record.followUpAt;
    final (String? deliveryText, Color deliveryColor) = switch (record.delivery) {
      OutcomeDelivery.sent => (null, z.ink3),
      OutcomeDelivery.pending => ('Waiting to send. It goes with the call.', z.warn),
      OutcomeDelivery.rejected => ('Zebu CRM did not accept this outcome.', z.danger),
    };

    return Padding(
      padding: const EdgeInsets.fromLTRB(AppTokens.gutter, 16, AppTokens.gutter, 0),
      child: AppCard(
        onTap: open,
        padding: const EdgeInsets.fromLTRB(16, 14, 12, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text('Outcome', style: AppType.labelStrong.copyWith(color: z.ink3)),
                const SizedBox(width: 10),
                StatusPill(label: record.outcome.label, color: color, icon: record.outcome.icon),
                const Spacer(),
                Text('Edit', style: AppType.labelStrong.copyWith(color: z.accent)),
              ],
            ),
            if (followUp != null) ...[
              const SizedBox(height: 10),
              Row(
                children: [
                  Icon(Icons.notifications_active_outlined, size: 16, color: z.ink2),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'Follow up ${_dayTime.format(followUp.toLocal())}',
                      style: AppType.small.copyWith(color: z.ink2),
                    ),
                  ),
                ],
              ),
            ],
            if (record.note != null) ...[
              const SizedBox(height: 10),
              Text(record.note!, style: AppType.body.copyWith(color: z.ink)),
            ],
            if (deliveryText != null) ...[
              const SizedBox(height: 10),
              Text(deliveryText, style: AppType.label.copyWith(color: deliveryColor)),
            ],
          ],
        ),
      ),
    );
  }
}
