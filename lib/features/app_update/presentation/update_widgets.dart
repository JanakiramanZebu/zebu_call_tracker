import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/config/app_version.dart';
import '../../../core/theme/design_tokens.dart';
import '../../../shared/widgets/ui_kit.dart';
import '../data/app_update_controller.dart';
import '../domain/app_update_info.dart';

/// "Version 1.0.5" or, without a name, "A new version".
String updateVersionLabel(AppUpdateInfo? info) =>
    info?.latestVersion != null ? 'Version ${info!.latestVersion}' : 'A new version';

/// The release notes, scrollable within [maxHeight]. Nothing when empty.
class ReleaseNotes extends StatelessWidget {
  const ReleaseNotes({super.key, required this.notes, this.maxHeight = 220});

  final String? notes;
  final double maxHeight;

  @override
  Widget build(BuildContext context) {
    final text = notes?.trim();
    if (text == null || text.isEmpty) return const SizedBox.shrink();
    final z = context.z;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text("What's new", style: AppType.labelStrong.copyWith(color: z.ink2)),
        const SizedBox(height: 6),
        ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: SingleChildScrollView(
            child: Text(
              text,
              style: AppType.small.copyWith(color: z.ink2, height: 1.5),
            ),
          ),
        ),
      ],
    );
  }
}

/// The optional prompt. Pops `true` for "Update", `false`/null for "Later".
class OptionalUpdateDialog extends StatelessWidget {
  const OptionalUpdateDialog({super.key, required this.info});

  final AppUpdateInfo info;

  @override
  Widget build(BuildContext context) {
    final z = context.z;
    return AlertDialog(
      title: const Text('Update available'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '${updateVersionLabel(info)} of Zebu Echo is ready. '
            'You have ${AppVersion.name}.',
            style: AppType.small.copyWith(color: z.ink2),
          ),
          if (info.fileSize != null) ...[
            const SizedBox(height: 4),
            Text(
              'Download size ${formatBytes(info.fileSize!)}',
              style: AppType.tabular(AppType.caption.copyWith(color: z.ink3)),
            ),
          ],
          const SizedBox(height: 16),
          ReleaseNotes(notes: info.releaseNotes, maxHeight: 200),
        ],
      ),
      actionsPadding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Later'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Update'),
        ),
      ],
    );
  }
}

/// The optional update after "Update": progress, the install-permission
/// step, the hand-off. Back or "Cancel" stops a download (it resumes next
/// time); "Close" leaves whatever is done.
class UpdateProgressDialog extends ConsumerWidget {
  const UpdateProgressDialog({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final phase =
        ref.watch(appUpdateControllerProvider.select((s) => s.phase));
    final downloading = phase == UpdatePhase.downloading;
    void stop() =>
        ref.read(appUpdateControllerProvider.notifier).cancelDownload();

    return PopScope(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop && downloading) stop();
      },
      child: AlertDialog(
        title: const Text('Updating Zebu Echo'),
        content: const UpdateProgressPanel(),
        actionsPadding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
        actions: [
          TextButton(
            onPressed: () {
              if (downloading) stop();
              Navigator.of(context).pop();
            },
            child: Text(downloading ? 'Cancel' : 'Close'),
          ),
        ],
      ),
    );
  }
}

/// Status and the next action for an update in progress. Shared by the
/// optional progress dialog and the mandatory screen.
class UpdateProgressPanel extends ConsumerWidget {
  const UpdateProgressPanel({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(appUpdateControllerProvider);
    final c = ref.read(appUpdateControllerProvider.notifier);
    final z = context.z;

    // Withdrawn while this was open, and the re-check found nothing.
    if (s.info == null) {
      return const InfoBanner(message: 'This update is no longer available.');
    }

    final Widget body = switch (s.phase) {
      UpdatePhase.idle => ZButton(
          label: 'Update now',
          icon: Icons.system_update_alt_rounded,
          size: ZButtonSize.large,
          onPressed: c.startUpdate,
        ),
      UpdatePhase.downloading => _Progress(state: s),
      UpdatePhase.needsPermission => _Step(
          banner: const InfoBanner(
            tone: BannerTone.warning,
            title: 'Allow Zebu Echo to install the update',
            message: 'Android asks for this once. On the next screen turn on '
                '"Allow from this source", then come back here.',
          ),
          button: ZButton(
            label: 'Open settings',
            icon: Icons.settings_outlined,
            size: ZButtonSize.large,
            onPressed: c.openInstallSettings,
          ),
        ),
      UpdatePhase.awaitingInstaller => _Step(
          banner: const InfoBanner(
            title: 'Finish in the installer',
            message: 'Tap "Update" or "Install" in the Android window. '
                'Zebu Echo restarts on the new version.',
          ),
          button: ZButton(
            label: 'Open installer again',
            variant: ZButtonVariant.outline,
            onPressed: c.install,
          ),
        ),
      UpdatePhase.notInstalled => _Step(
          banner: const InfoBanner(
            tone: BannerTone.warning,
            title: 'The update was not installed',
            message: 'The installer was closed before it finished.',
          ),
          button: ZButton(
            label: 'Install again',
            size: ZButtonSize.large,
            onPressed: c.install,
          ),
        ),
      UpdatePhase.failed => _Step(
          banner: InfoBanner(
            tone: BannerTone.danger,
            message: s.error ?? 'The update did not work. Try again.',
          ),
          button: ZButton(
            label: 'Try again',
            size: ZButtonSize.large,
            onPressed: c.startUpdate,
          ),
        ),
    };

    return AnimatedSwitcher(
      duration: AppTokens.fast,
      child: KeyedSubtree(
        key: ValueKey(s.phase),
        child: DefaultTextStyle.merge(
          style: TextStyle(color: z.ink),
          child: body,
        ),
      ),
    );
  }
}

class _Step extends StatelessWidget {
  const _Step({required this.banner, required this.button});

  final Widget banner;
  final Widget button;

  @override
  Widget build(BuildContext context) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [banner, const SizedBox(height: 16), button],
      );
}

class _Progress extends StatelessWidget {
  const _Progress({required this.state});

  final AppUpdateState state;

  @override
  Widget build(BuildContext context) {
    final z = context.z;
    final progress = state.progress;
    final total = state.total;
    final percent = progress == null ? null : (progress * 100).floor();
    final done = progress != null && progress >= 1;

    return Semantics(
      liveRegion: true,
      label: percent == null ? 'Downloading update' : 'Downloading update, $percent percent',
      excludeSemantics: true,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  done ? 'Checking the download…' : 'Downloading…',
                  style: AppType.smallStrong,
                ),
              ),
              if (percent != null)
                Text('$percent%', style: AppType.tabular(AppType.smallStrong)),
            ],
          ),
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: done ? null : progress,
              minHeight: 4,
              color: z.accent,
              backgroundColor: z.line,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            total != null
                ? '${formatBytes(state.received)} of ${formatBytes(total)}'
                : formatBytes(state.received),
            style: AppType.tabular(AppType.caption.copyWith(color: z.ink3)),
          ),
        ],
      ),
    );
  }
}
