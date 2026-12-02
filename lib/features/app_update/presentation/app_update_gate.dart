import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/app_update_controller.dart';
import '../domain/app_update_info.dart';
import 'mandatory_update_screen.dart';
import 'update_widgets.dart';

/// Wraps the signed-in home with the in-app updater.
///
/// Mounted by `AppGate` only once the employee is signed in and past
/// onboarding, so every check has a session. It checks on mount and on each
/// resume (the controller throttles), offers an optional update once per
/// version per app run, and swaps [child] for [MandatoryUpdateScreen] while
/// an update is mandatory.
class AppUpdateGate extends ConsumerStatefulWidget {
  const AppUpdateGate({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<AppUpdateGate> createState() => _AppUpdateGateState();
}

class _AppUpdateGateState extends ConsumerState<AppUpdateGate>
    with WidgetsBindingObserver {
  /// The version the optional prompt was last shown for in this run.
  int? _prompted;
  bool _prompting = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref.read(appUpdateControllerProvider.notifier).check(force: true);
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    ref.read(appUpdateControllerProvider.notifier).onLifecycle(state);
  }

  void _onChange(AppUpdateState? previous, AppUpdateState next) {
    if (next.kind == UpdateKind.mandatory &&
        previous?.kind != UpdateKind.mandatory) {
      // Nothing may sit on top of the blocking screen: close the optional
      // prompt, Settings, a call's details — whatever is pushed.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Navigator.of(context).popUntil((r) => r.isFirst);
      });
      return;
    }
    final info = next.info;
    // "Check for updates" asks again even for a version already offered.
    final askedAgain =
        previous != null && next.promptRequest != previous.promptRequest;
    if (next.kind == UpdateKind.optional &&
        info != null &&
        (info.versionCode != _prompted || askedAgain) &&
        !_prompting) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _offer(info));
    }
  }

  Future<void> _offer(AppUpdateInfo info) async {
    if (!mounted || _prompting) return;
    _prompted = info.versionCode;
    _prompting = true;
    final controller = ref.read(appUpdateControllerProvider.notifier);
    try {
      controller.promptShown();
      final update = await showDialog<bool>(
        context: context,
        builder: (_) => OptionalUpdateDialog(info: info),
      );
      if (!mounted) return;
      // The release may have turned mandatory while the dialog was up.
      if (ref.read(appUpdateControllerProvider).kind != UpdateKind.optional) {
        return;
      }
      if (update != true) {
        await controller.later();
        return;
      }
      controller.startUpdate();
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => const UpdateProgressDialog(),
      );
    } finally {
      _prompting = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<AppUpdateState>(appUpdateControllerProvider, _onChange);
    final mandatory = ref.watch(
      appUpdateControllerProvider.select((s) => s.kind == UpdateKind.mandatory),
    );
    return mandatory ? const MandatoryUpdateScreen() : widget.child;
  }
}
