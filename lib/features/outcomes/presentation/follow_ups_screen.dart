import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../core/theme/design_tokens.dart';
import '../../../core/utils/formatters.dart';
import '../../../shared/widgets/loaders.dart';
import '../../../shared/widgets/ui_kit.dart';
import '../../call_tracking/data/call_feed.dart';
import '../data/follow_ups_controller.dart';
import '../domain/call_outcome.dart';
import 'outcome_sheet.dart';

/// The Follow-ups tab: calls the employee said they would return, and incoming
/// calls nobody has returned yet.
///
/// Both kinds leave the list on their own once anyone has a connected call
/// with the client, so the usual way to clear an item is simply to call back.
class FollowUpsScreen extends ConsumerWidget {
  const FollowUpsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final z = context.z;
    final view = ref.watch(followUpViewProvider);

    Future<void> refresh() => ref.read(followUpsProvider.notifier).refresh();

    return Scaffold(
      backgroundColor: z.canvas,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            const PageHeader(
              title: 'Follow-ups',
              subtitle: 'Calls to return. They clear when you get through.',
            ),
            Expanded(
              child: RefreshIndicator(
                color: z.accent,
                backgroundColor: z.raised,
                onRefresh: refresh,
                child: view.when(
                  loading: () => const SkeletonList(),
                  error: (e, _) => _Scrollable(
                    child: ErrorStateView(
                      error: e,
                      logContext: 'FOLLOW_UPS',
                      fallbackTitle: 'Could not load your follow-ups',
                      onRetry: refresh,
                    ),
                  ),
                  data: (list) => _FollowUpList(list: list),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Lets pull-to-refresh work on a screen that does not scroll by itself.
class _Scrollable extends StatelessWidget {
  const _Scrollable({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, box) => SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          child: SizedBox(height: box.maxHeight, child: child),
        ),
      );
}

class _FollowUpList extends StatelessWidget {
  const _FollowUpList({required this.list});

  final FollowUpList list;

  static final _clock = DateFormat('h:mm a');

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now().toUtc();
    final due = list.scheduled.where((f) => f.isDue(now)).toList();
    final upcoming = list.scheduled.where((f) => !f.isDue(now)).toList();
    final missed = list.missed;

    if (due.isEmpty && upcoming.isEmpty && missed.isEmpty) {
      return _Scrollable(
        child: EmptyState(
          icon: Icons.task_alt_rounded,
          title: 'Nothing to follow up',
          message: 'Set a follow-up time when you record a call\'s outcome. '
              'Missed calls you have not returned show here too.',
        ),
      );
    }

    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: EdgeInsets.only(bottom: context.safeBottom + 24),
      children: [
        if (list.fromCache)
          Padding(
            padding: const EdgeInsets.fromLTRB(AppTokens.gutter, 4, AppTokens.gutter, 4),
            child: InfoBanner(
              tone: BannerTone.warning,
              icon: Icons.cloud_off_rounded,
              message: 'Offline. Showing the list from '
                  '${_clock.format(list.loadedAt.toLocal())}.',
            ),
          ),
        if (due.isNotEmpty) ...[
          SectionLabel('Due now · ${due.length}'),
          ListGroup(children: [for (final f in due) _FollowUpTile(item: f, now: now)]),
        ],
        if (missed.isNotEmpty) ...[
          SectionLabel('Missed calls to return · ${missed.length}'),
          ListGroup(children: [for (final f in missed) _FollowUpTile(item: f, now: now)]),
          Padding(
            padding: const EdgeInsets.fromLTRB(AppTokens.gutter, 8, AppTokens.gutter, 0),
            child: Text(
              'Incoming calls from the last ${list.missedWindowDays} days that '
              'nobody has called back.',
              style: AppType.caption.copyWith(color: context.z.ink3),
            ),
          ),
        ],
        if (upcoming.isNotEmpty) ...[
          SectionLabel('Upcoming · ${upcoming.length}'),
          ListGroup(children: [for (final f in upcoming) _FollowUpTile(item: f, now: now)]),
        ],
      ],
    );
  }
}

class _FollowUpTile extends ConsumerWidget {
  const _FollowUpTile({required this.item, required this.now});

  final FollowUp item;
  final DateTime now;

  static final _clock = DateFormat('h:mm a');
  static final _day = DateFormat('EEE d MMM');

  /// "Today 4:00 PM", "Tomorrow 10:00 AM", "Wed 3 Dec 10:00 AM".
  static String when(DateTime utc, DateTime nowUtc) {
    final local = utc.toLocal();
    final today = nowUtc.toLocal();
    final dayDiff = DateTime(local.year, local.month, local.day)
        .difference(DateTime(today.year, today.month, today.day))
        .inDays;
    final day = switch (dayDiff) {
      0 => 'Today',
      1 => 'Tomorrow',
      -1 => 'Yesterday',
      _ => _day.format(local),
    };
    return '$day ${_clock.format(local)}';
  }

  String get _title => (item.contactName?.trim().isNotEmpty ?? false)
      ? item.contactName!.trim()
      : Fmt.prettyNumber(item.canDial ? item.dialNumber : null);

  String _subtitle() {
    final parts = <String>[];
    if (item.kind == FollowUpKind.missed) {
      parts.add(item.missedCount > 1
          ? 'Missed ${item.missedCount} times · last ${when(item.startedAt, now)}'
          : 'Missed ${when(item.startedAt, now)}');
    } else {
      final at = item.followUpAt;
      if (at != null) {
        parts.add(item.isDue(now) ? 'Was due ${when(at, now)}' : when(at, now));
      }
      if (item.outcome != null) parts.add(item.outcome!.label);
    }
    final note = item.note?.trim();
    if (note != null && note.isNotEmpty) parts.add(note);
    return parts.join(' · ');
  }

  Future<void> _call(BuildContext context, WidgetRef ref) async {
    HapticFeedback.lightImpact();
    final ok = await ref.read(nativeBridgeProvider).dialNumber(item.dialNumber);
    if (!ok && context.mounted) showToast(context, 'No phone dialer app available');
  }

  Future<void> _done(BuildContext context, WidgetRef ref) async {
    HapticFeedback.selectionClick();
    final missed = item.kind == FollowUpKind.missed;
    try {
      await ref.read(followUpsProvider.notifier).markDone(item);
      if (context.mounted) {
        showToast(context, missed ? 'Missed call dismissed' : 'Follow-up done');
      }
    } catch (_) {
      if (context.mounted) {
        showToast(context, 'Could not update it. Check the connection and try again.');
      }
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final z = context.z;
    final missed = item.kind == FollowUpKind.missed;
    final overdue = item.isDue(now);
    final accent = missed ? z.missed : (overdue ? z.danger : (item.outcome?.color(z) ?? z.accent));

    return InkWell(
      onTap: missed
          ? null
          : () => OutcomeSheet.show(context, OutcomeTarget.fromFollowUp(item)),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(AppTokens.gutter, 12, 8, 12),
        child: Row(
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: accent.withValues(alpha: 0.13),
                shape: BoxShape.circle,
              ),
              child: Icon(
                missed
                    ? Icons.phone_missed_rounded
                    : (item.outcome?.icon ?? Icons.update_rounded),
                size: 18,
                color: accent,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          _title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppType.bodyStrong.copyWith(color: z.ink),
                        ),
                      ),
                      if (item.isWhatsApp) ...[
                        const SizedBox(width: 6),
                        const WhatsAppTag(),
                      ],
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    _subtitle(),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: AppType.small.copyWith(color: overdue ? z.danger : z.ink3),
                  ),
                  if (item.localOnly)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        'Saved on this phone, not sent yet',
                        style: AppType.caption.copyWith(color: z.warn),
                      ),
                    ),
                ],
              ),
            ),
            if (item.canDial && !item.isWhatsApp)
              TapIcon(
                icon: Icons.call_rounded,
                tooltip: 'Call $_title',
                color: z.callGreen,
                onTap: () => _call(context, ref),
              ),
            TapIcon(
              icon: missed ? Icons.close_rounded : Icons.check_rounded,
              tooltip: missed ? 'Dismiss' : 'Mark done',
              color: z.ink3,
              onTap: () => _done(context, ref),
            ),
          ],
        ),
      ),
    );
  }
}
