import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../../core/errors/user_facing_error.dart';
import '../../../core/theme/design_tokens.dart';
import '../../../shared/widgets/ui_kit.dart';
import '../data/browser_link_repository.dart';
import 'browser_link_scan_screen.dart';

/// "Browser calls": link the Zebu Echo browser extension to this phone, see
/// and unlink linked browsers, and choose what a click does.
///
/// Opened from Settings, or straight from the extension's QR code
/// (`zebuecho://link-browser?code=…`) with [initialCode] filled in. Linking
/// always takes a tap on the confirmation, which names the browser.
class BrowserLinkScreen extends ConsumerStatefulWidget {
  const BrowserLinkScreen({super.key, this.initialCode});

  final String? initialCode;

  @override
  ConsumerState<BrowserLinkScreen> createState() => _BrowserLinkScreenState();
}

enum _ModeChoice { company, auto, dialer }

class _BrowserLinkScreenState extends ConsumerState<BrowserLinkScreen>
    with WidgetsBindingObserver {
  late final TextEditingController _code;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _code = TextEditingController(text: _pretty(widget.initialCode ?? ''));
    if ((widget.initialCode ?? '').isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _link());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _code.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Back from Android settings: the Phone permission may have changed.
    if (state == AppLifecycleState.resumed) {
      ref.invalidate(canPlaceCallsDirectlyProvider);
    }
  }

  static String _pretty(String raw) {
    final code = normaliseBrowserCode(raw);
    return code.length == 8 ? '${code.substring(0, 4)}-${code.substring(4)}' : code;
  }

  Future<void> _link() async {
    final code = normaliseBrowserCode(_code.text);
    if (code.length != 8) {
      showToast(context, 'Enter the 8-character code shown in your browser.');
      return;
    }
    final repo = ref.read(browserLinkRepositoryProvider);
    setState(() => _busy = true);
    try {
      final preview = await repo.preview(code);
      if (!mounted) return;
      final ok = await _confirm(preview.label ?? 'a browser');
      if (ok != true || !mounted) return;
      final link = await repo.approve(code);
      if (!mounted) return;
      _code.clear();
      ref.invalidate(linkedBrowsersProvider);
      showToast(context, '${link.label} is linked. Click a number there to call it.');
    } catch (e) {
      if (mounted) showToast(context, UserFacingError.from(e).message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Opens the camera to read the extension's QR code. The camera permission
  /// is asked here, only when the agent taps Scan; typing the code needs none.
  Future<void> _scan() async {
    final status = await Permission.camera.request();
    if (!mounted) return;
    if (!status.isGranted) {
      showToast(
        context,
        status.isPermanentlyDenied
            ? 'Allow "Camera" for Zebu Echo in Android settings to scan, or type the code.'
            : 'Scanning needs the camera. You can type the code instead.',
        action: status.isPermanentlyDenied
            ? const SnackBarAction(label: 'Settings', onPressed: openAppSettings)
            : null,
      );
      return;
    }
    final code = await Navigator.of(context).push<String>(
      MaterialPageRoute<String>(builder: (_) => const BrowserLinkScanScreen()),
    );
    if (code == null || !mounted) return;
    _code.text = _pretty(code);
    await _link();
  }

  Future<bool?> _confirm(String label) => showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('Link $label?'),
          content: const Text(
            'Numbers you click in that browser will be called from this '
            'phone. Only link a browser you are using right now.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Link'),
            ),
          ],
        ),
      );

  Future<void> _unlink(LinkedBrowser browser) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Unlink ${browser.label}?'),
        content: const Text('It will stop calling from this phone until you link it again.'),
        actions: [
          TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.of(context).pop(true), child: const Text('Unlink')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await ref.read(browserLinkRepositoryProvider).unlink(browser.id);
      ref.invalidate(linkedBrowsersProvider);
      if (mounted) showToast(context, '${browser.label} is unlinked.');
    } catch (e) {
      if (mounted) showToast(context, UserFacingError.from(e).message);
    }
  }

  Future<void> _setMode(_ModeChoice choice) async {
    final mode = switch (choice) {
      _ModeChoice.company => null,
      _ModeChoice.auto => BrowserCallMode.auto,
      _ModeChoice.dialer => BrowserCallMode.dialer,
    };
    try {
      final prefs = await ref.read(browserLinkRepositoryProvider).setMode(mode);
      ref.invalidate(clickToCallPreferencesProvider);
      if (prefs.mode == BrowserCallMode.auto) await _askCallPermission();
    } catch (e) {
      if (mounted) showToast(context, UserFacingError.from(e).message);
    }
  }

  /// CALL_PHONE, asked only when calls are meant to start by themselves.
  Future<void> _askCallPermission() async {
    final status = await Permission.phone.request();
    ref.invalidate(canPlaceCallsDirectlyProvider);
    if (status.isPermanentlyDenied && mounted) {
      showToast(context, 'Allow "Phone" for Zebu Echo in Android settings to call automatically.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final z = context.z;
    final links = ref.watch(linkedBrowsersProvider);
    final prefs = ref.watch(clickToCallPreferencesProvider).value;
    final canCall = ref.watch(canPlaceCallsDirectlyProvider).value ?? false;

    return Scaffold(
      appBar: AppBar(backgroundColor: Colors.transparent, title: const Text('Browser calls')),
      body: ListView(
        padding: context.scrollPadding(top: 4, bottom: 32, horizontal: 0),
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppTokens.gutter),
            child: InfoBanner(
              tone: prefs != null && !prefs.enabled ? BannerTone.warning : BannerTone.info,
              message: prefs != null && !prefs.enabled
                  ? 'Calling from the browser is switched off by your administrator.'
                  : 'Click a phone number in your browser and this phone calls it. '
                      'Open the Zebu Echo browser extension, then scan its QR code '
                      'or type its code below.',
            ),
          ),

          // ── Link ──
          const SectionLabel('Link a browser'),
          ListGroup(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(AppTokens.gutter, 12, AppTokens.gutter, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ZButton(
                      label: 'Scan QR code',
                      icon: Icons.qr_code_scanner_rounded,
                      onPressed: _busy ? null : _scan,
                    ),
                    const SizedBox(height: 16),
                    TextField(
                      controller: _code,
                      textCapitalization: TextCapitalization.characters,
                      autocorrect: false,
                      enableSuggestions: false,
                      maxLength: 9,
                      decoration: const InputDecoration(
                        labelText: 'Code shown in the browser',
                        hintText: 'ABCD-2345',
                        counterText: '',
                      ),
                      onSubmitted: (_) => _link(),
                    ),
                    const SizedBox(height: 12),
                    ZButton(
                      label: 'Link with code',
                      variant: ZButtonVariant.secondary,
                      loading: _busy,
                      onPressed: _busy ? null : _link,
                    ),
                  ],
                ),
              ),
            ],
          ),

          // ── Linked ──
          const SectionLabel('Linked browsers'),
          links.when(
            data: (items) => ListGroup(
              children: items.isEmpty
                  ? [const ListRow(title: 'No browsers linked yet')]
                  : [
                      for (final b in items)
                        ListRow(
                          title: b.label,
                          subtitle: b.dialCount == 0
                              ? 'Not used yet'
                              : '${b.dialCount} ${b.dialCount == 1 ? "call" : "calls"} from this browser',
                          value: 'Unlink',
                          valueColor: z.danger,
                          onTap: () => _unlink(b),
                          chevron: false,
                        ),
                    ],
            ),
            loading: () => const ListGroup(children: [ListRow(title: 'Loading…')]),
            error: (e, _) => ListGroup(
              children: [
                ListRow(
                  title: "Couldn't load linked browsers",
                  subtitle: UserFacingError.from(e).message,
                  onTap: () => ref.invalidate(linkedBrowsersProvider),
                ),
              ],
            ),
          ),

          // ── Mode ──
          if (prefs != null && prefs.enabled) ...[
            const SectionLabel('When you click a number'),
            if (prefs.canChooseMode)
              DecoratedBox(
                decoration: BoxDecoration(
                  color: z.raised,
                  border: Border.symmetric(horizontal: BorderSide(color: z.line)),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: AppTokens.gutter, vertical: 12),
                  child: SegmentedPicker<_ModeChoice>(
                    segments: {
                      _ModeChoice.auto: 'Call now',
                      _ModeChoice.dialer: 'Open dialer',
                      _ModeChoice.company: 'Default',
                    },
                    selected: switch (prefs.myMode) {
                      null => _ModeChoice.company,
                      BrowserCallMode.auto => _ModeChoice.auto,
                      BrowserCallMode.dialer => _ModeChoice.dialer,
                    },
                    onSelected: _setMode,
                  ),
                ),
              ),
            ListGroup(
              children: [
                ListRow(
                  title: prefs.mode == BrowserCallMode.auto
                      ? 'The call starts by itself'
                      : 'The dialer opens with the number filled in',
                  subtitle: prefs.canChooseMode
                      ? (prefs.myMode == null
                          ? 'Company default'
                          : 'Your choice')
                      : 'Set by your administrator',
                ),
                if (prefs.mode == BrowserCallMode.auto)
                  ListRow(
                    title: 'Phone permission',
                    subtitle: canCall
                        ? 'Allowed'
                        : 'Needed to call by itself; until then the dialer opens',
                    value: canCall ? 'On' : 'Allow',
                    valueColor: canCall ? z.ok : z.warn,
                    onTap: canCall ? null : _askCallPermission,
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
