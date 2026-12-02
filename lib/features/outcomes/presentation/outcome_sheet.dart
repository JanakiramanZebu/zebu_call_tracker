import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../core/theme/design_tokens.dart';
import '../../../core/utils/formatters.dart';
import '../../../shared/widgets/ui_kit.dart';
import '../../call_tracking/domain/call_entry.dart';
import '../data/follow_ups_controller.dart';
import '../data/outcome_repository.dart';
import '../data/outcomes_controller.dart';
import '../domain/call_outcome.dart';

/// The call an outcome is recorded against.
class OutcomeTarget {
  const OutcomeTarget({
    required this.idempotencyKey,
    required this.title,
    this.phoneNumber,
    this.startedAt,
  });

  factory OutcomeTarget.fromEntry(CallEntry entry) => OutcomeTarget(
        idempotencyKey: entry.idempotencyKey,
        title: entry.displayTitle,
        phoneNumber: entry.row.number,
        startedAt: entry.startedAtUtc,
      );

  factory OutcomeTarget.fromFollowUp(FollowUp f) => OutcomeTarget(
        idempotencyKey: f.idempotencyKey,
        title: (f.contactName?.trim().isNotEmpty ?? false)
            ? f.contactName!.trim()
            : Fmt.prettyNumber(f.phoneNumber),
        phoneNumber: f.phoneNumber,
        startedAt: f.startedAt,
      );

  final String idempotencyKey;
  final String title;
  final String? phoneNumber;
  final DateTime? startedAt;
}

/// The post-call sheet: what came of the call, an optional follow-up time and
/// an optional note.
///
/// Opened from the post-call card's "Add outcome", from a call's details, and
/// from the Follow-ups tab. Saving never waits on the network: the outcome is
/// kept on the phone and sent when the server can take it (see
/// [OutcomesController]).
class OutcomeSheet extends ConsumerStatefulWidget {
  const OutcomeSheet({super.key, required this.target});

  final OutcomeTarget target;

  static Future<void> show(BuildContext context, OutcomeTarget target) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => OutcomeSheet(target: target),
    );
  }

  @override
  ConsumerState<OutcomeSheet> createState() => _OutcomeSheetState();
}

/// The follow-up choices offered as chips.
enum _When { none, inAnHour, thisEvening, tomorrowMorning, inTwoDays, custom }

class _OutcomeSheetState extends ConsumerState<OutcomeSheet> {
  CallOutcome? _outcome;
  _When _when = _When.none;
  DateTime? _custom;
  bool _whenTouched = false;
  bool _saving = false;
  final _note = TextEditingController();

  static final _dayTime = DateFormat('EEE d MMM, h:mm a');
  static final _time = DateFormat('h:mm a');

  @override
  void initState() {
    super.initState();
    final existing = ref.read(outcomeForCallProvider(widget.target.idempotencyKey));
    if (existing != null) {
      _outcome = existing.outcome;
      _note.text = existing.note ?? '';
      if (existing.followUpAt != null) {
        _when = _When.custom;
        _custom = existing.followUpAt!.toLocal();
        _whenTouched = true;
      }
    }
  }

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  /// When "this evening" means 6 PM today, it is offered only until 5 PM.
  bool get _eveningAvailable => DateTime.now().hour < 17;

  DateTime? _resolve(_When w) {
    final now = DateTime.now();
    DateTime at(DateTime day, int hour) => DateTime(day.year, day.month, day.day, hour);
    return switch (w) {
      _When.none => null,
      _When.inAnHour => now.add(const Duration(hours: 1)),
      _When.thisEvening => at(now, 18),
      _When.tomorrowMorning => at(now.add(const Duration(days: 1)), 10),
      _When.inTwoDays => at(now.add(const Duration(days: 2)), 10),
      _When.custom => _custom,
    };
  }

  String _label(_When w) => switch (w) {
        _When.none => 'No follow-up',
        _When.inAnHour => 'In 1 hour',
        _When.thisEvening => 'This evening',
        _When.tomorrowMorning => 'Tomorrow 10 AM',
        _When.inTwoDays => 'In 2 days',
        _When.custom => _custom == null ? 'Pick a time…' : _dayTime.format(_custom!),
      };

  void _pickOutcome(CallOutcome o) {
    HapticFeedback.selectionClick();
    setState(() {
      _outcome = o;
      // Call back is a promise to call: suggest a time unless one was chosen.
      if (o.suggestsFollowUp && !_whenTouched) _when = _When.tomorrowMorning;
      if (!o.suggestsFollowUp && !_whenTouched) _when = _When.none;
    });
  }

  Future<void> _pickCustom() async {
    final now = DateTime.now();
    final initial = _custom ?? now.add(const Duration(days: 1));
    final date = await showDatePicker(
      context: context,
      initialDate: initial.isBefore(now) ? now : initial,
      firstDate: DateTime(now.year, now.month, now.day),
      lastDate: now.add(const Duration(days: 365)),
    );
    if (date == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_custom ?? DateTime(0, 1, 1, 10)),
    );
    if (time == null || !mounted) return;
    setState(() {
      _custom = DateTime(date.year, date.month, date.day, time.hour, time.minute);
      _when = _When.custom;
      _whenTouched = true;
    });
  }

  Future<void> _save() async {
    final outcome = _outcome;
    if (outcome == null || _saving) return;
    setState(() => _saving = true);

    final note = _note.text.trim();
    final record = OutcomeRecord(
      idempotencyKey: widget.target.idempotencyKey,
      outcome: outcome,
      note: note.isEmpty ? null : note,
      followUpAt: _resolve(_when)?.toUtc(),
      savedAt: DateTime.now().toUtc(),
      phoneNumber: widget.target.phoneNumber,
      contactName: widget.target.title,
      callStartedAt: widget.target.startedAt,
    );

    final messenger = ScaffoldMessenger.maybeOf(context);
    final result = await ref.read(outcomesProvider.notifier).save(record);
    unawaited(FollowUpReminders.armOne(record));
    // The list reloads behind the sheet; offline it keeps the last copy and
    // shows the new follow-up from the phone's own record.
    unawaited(ref.read(followUpsProvider.notifier).refresh());

    if (!mounted) return;
    Navigator.of(context).pop();
    final message = switch (result) {
      OutcomeSendResult.sent => 'Outcome saved',
      OutcomeSendResult.retryLater =>
        'Saved on this phone. It goes to Zebu CRM with the call.',
      OutcomeSendResult.rejected => 'Zebu CRM did not accept this outcome.',
    };
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final z = context.z;
    final t = widget.target;
    final started = t.startedAt;
    final subtitle = [
      if (t.phoneNumber != null && t.phoneNumber!.isNotEmpty && t.title != t.phoneNumber)
        Fmt.prettyNumber(t.phoneNumber),
      if (started != null) _time.format(started.toLocal()),
    ].join(' · ');

    final whenChoices = [
      _When.none,
      _When.inAnHour,
      if (_eveningAvailable) _When.thisEvening,
      _When.tomorrowMorning,
      _When.inTwoDays,
    ];
    final resolved = _resolve(_when);

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          AppTokens.gutter,
          8,
          AppTokens.gutter,
          16 + context.safeBottom,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Semantics(
              header: true,
              child: Text('How did the call go?', style: AppType.heading),
            ),
            const SizedBox(height: 4),
            Text(
              subtitle.isEmpty ? t.title : '${t.title} · $subtitle',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppType.small.copyWith(color: z.ink3),
            ),
            const SizedBox(height: 16),
            GridView.count(
              crossAxisCount: 2,
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              mainAxisSpacing: 8,
              crossAxisSpacing: 8,
              childAspectRatio: 3.3,
              children: [
                for (final o in CallOutcome.values)
                  _OutcomeTile(
                    outcome: o,
                    selected: _outcome == o,
                    onTap: () => _pickOutcome(o),
                  ),
              ],
            ),
            const SizedBox(height: 20),
            Text('Follow up', style: AppType.labelStrong.copyWith(color: z.ink3)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final w in whenChoices)
                  ChoiceChip(
                    label: Text(_label(w)),
                    selected: _when == w,
                    onSelected: (_) => setState(() {
                      _when = w;
                      _whenTouched = true;
                    }),
                  ),
                ChoiceChip(
                  avatar: const Icon(Icons.event_outlined, size: 16),
                  label: Text(_when == _When.custom ? _label(_When.custom) : 'Pick a time…'),
                  selected: _when == _When.custom,
                  onSelected: (_) => _pickCustom(),
                ),
              ],
            ),
            if (resolved != null) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  Icon(Icons.notifications_active_outlined, size: 16, color: z.ink3),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'Reminder ${_dayTime.format(resolved)}',
                      style: AppType.label.copyWith(color: z.ink3),
                    ),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 20),
            TextField(
              controller: _note,
              minLines: 2,
              maxLines: 5,
              maxLength: 1000,
              textCapitalization: TextCapitalization.sentences,
              decoration: const InputDecoration(
                labelText: 'Note (optional)',
                hintText: 'What was discussed, what to send next…',
                alignLabelWithHint: true,
              ),
            ),
            const SizedBox(height: 8),
            ZButton(
              label: 'Save',
              icon: Icons.check_rounded,
              loading: _saving,
              onPressed: _outcome == null ? null : _save,
            ),
          ],
        ),
      ),
    );
  }
}

class _OutcomeTile extends StatelessWidget {
  const _OutcomeTile({
    required this.outcome,
    required this.selected,
    required this.onTap,
  });

  final CallOutcome outcome;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final z = context.z;
    final color = outcome.color(z);
    final shape = BorderRadius.circular(AppTokens.r10);
    return Semantics(
      button: true,
      selected: selected,
      label: outcome.label,
      excludeSemantics: true,
      child: Material(
        color: selected
            ? Color.alphaBlend(color.withValues(alpha: 0.12), z.raised)
            : z.raised,
        shape: RoundedRectangleBorder(
          borderRadius: shape,
          side: BorderSide(
            color: selected ? color : z.line,
            width: selected ? 1.5 : 1,
          ),
        ),
        child: InkWell(
          onTap: onTap,
          borderRadius: shape,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                Icon(outcome.icon, size: 18, color: selected ? color : z.ink2),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    outcome.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppType.smallStrong.copyWith(
                      color: selected ? z.ink : z.ink2,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
