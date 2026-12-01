import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/config/app_version.dart';
import '../../../core/theme/design_tokens.dart';
import '../../../shared/widgets/brand.dart';
import '../../../shared/widgets/ui_kit.dart';
import '../data/app_update_controller.dart';
import 'update_widgets.dart';

/// Shown in place of the home shell while the server says this version may
/// no longer be used (`force_update`, or below the minimum supported build).
///
/// Nothing leads away from it: back is swallowed and there is no close
/// button. Call capture and upload carry on underneath regardless — they are
/// native and never depended on this screen.
class MandatoryUpdateScreen extends ConsumerWidget {
  const MandatoryUpdateScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final z = context.z;
    final info = ref.watch(appUpdateControllerProvider.select((s) => s.info));

    return PopScope(
      canPop: false,
      child: Scaffold(
        backgroundColor: z.canvas,
        body: SafeArea(
          bottom: false,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(
                    AppTokens.gutter,
                    40,
                    AppTokens.gutter,
                    16,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const ZebuAppMark(size: 56),
                      const SizedBox(height: 24),
                      Semantics(
                        header: true,
                        child: Text('Update required', style: AppType.title),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '${updateVersionLabel(info)} of Zebu Echo is needed '
                        'to keep using the app. This phone has '
                        '${AppVersion.name}.',
                        style: AppType.body.copyWith(
                          color: z.ink2,
                          height: 1.5,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'Your calls are still logged and sent to Zebu CRM '
                        'while you update.',
                        style: AppType.small.copyWith(color: z.ink3),
                      ),
                      const SizedBox(height: 24),
                      if (info?.releaseNotes != null)
                        AppCard(
                          child: ReleaseNotes(
                            notes: info!.releaseNotes,
                            maxHeight: 320,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              DecoratedBox(
                decoration: BoxDecoration(
                  color: z.canvas,
                  border: Border(top: BorderSide(color: z.line)),
                ),
                child: const BottomSafe(
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(
                      AppTokens.gutter,
                      16,
                      AppTokens.gutter,
                      0,
                    ),
                    child: UpdateProgressPanel(),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
