import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../../core/theme/design_tokens.dart';
import '../../../shared/widgets/ui_kit.dart';
import '../data/browser_link_repository.dart';

/// Full-screen camera that reads the QR code shown in the browser extension's
/// popup. Pops with the 8-character code, or null when the agent backs out
/// (they can still type the code).
///
/// The camera runs only while this screen is open; the camera permission is
/// asked by [BrowserLinkScreen] just before it opens this screen.
class BrowserLinkScanScreen extends StatefulWidget {
  const BrowserLinkScanScreen({super.key});

  @override
  State<BrowserLinkScanScreen> createState() => _BrowserLinkScanScreenState();
}

class _BrowserLinkScanScreenState extends State<BrowserLinkScanScreen> {
  final _controller = MobileScannerController(
    formats: const [BarcodeFormat.qrCode],
    detectionSpeed: DetectionSpeed.noDuplicates,
  );
  bool _done = false;
  bool _torchOn = false;
  DateTime _lastHint = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _onDetect(BarcodeCapture capture) {
    if (_done) return;
    for (final barcode in capture.barcodes) {
      final code = browserCodeFromQr(barcode.rawValue);
      if (code != null) {
        _done = true;
        Navigator.of(context).pop(code);
        return;
      }
    }
    // A QR code, but not ours. Say so, without repeating it every frame.
    final now = DateTime.now();
    if (capture.barcodes.isNotEmpty && now.difference(_lastHint) > const Duration(seconds: 3)) {
      _lastHint = now;
      showToast(context, "That isn't a Zebu Echo browser code. Scan the code in the extension's popup.");
    }
  }

  Future<void> _toggleTorch() async {
    try {
      await _controller.toggleTorch();
      if (mounted) setState(() => _torchOn = !_torchOn);
    } catch (_) {
      // No flash on this camera: nothing to toggle.
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        foregroundColor: AppTokens.onBrand,
        title: const Text('Scan the browser code'),
        actions: [
          IconButton(
            tooltip: _torchOn ? 'Turn the light off' : 'Turn the light on',
            icon: Icon(_torchOn ? Icons.flash_on_rounded : Icons.flash_off_rounded),
            onPressed: _toggleTorch,
          ),
        ],
      ),
      body: LayoutBuilder(
        builder: (context, constraints) {
          final side = (constraints.biggest.shortestSide * 0.68).clamp(180.0, 320.0).toDouble();
          final window = Rect.fromCenter(
            center: constraints.biggest.center(Offset.zero),
            width: side,
            height: side,
          );
          return Stack(
            fit: StackFit.expand,
            children: [
              MobileScanner(
                controller: _controller,
                scanWindow: window,
                onDetect: _onDetect,
                errorBuilder: (context, error) => _CameraError(error: error),
              ),
              IgnorePointer(child: CustomPaint(painter: _FramePainter(window))),
              Positioned(
                left: AppTokens.gutter,
                right: AppTokens.gutter,
                top: window.bottom + AppTokens.s24,
                child: const Text(
                  "Point the camera at the QR code in the Zebu Echo extension's popup.",
                  textAlign: TextAlign.center,
                  style: TextStyle(color: AppTokens.onBrand, fontSize: 15, height: 1.4),
                ),
              ),
              Positioned(
                left: AppTokens.gutter,
                right: AppTokens.gutter,
                bottom: MediaQuery.paddingOf(context).bottom + AppTokens.s24,
                child: TextButton(
                  style: TextButton.styleFrom(foregroundColor: AppTokens.onBrand),
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('Type the code instead'),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Dims everything outside the scan window and draws its corners.
class _FramePainter extends CustomPainter {
  _FramePainter(this.window);

  final Rect window;

  @override
  void paint(Canvas canvas, Size size) {
    final hole = RRect.fromRectAndRadius(window, const Radius.circular(AppTokens.r16));
    canvas.drawPath(
      Path.combine(
        PathOperation.difference,
        Path()..addRect(Offset.zero & size),
        Path()..addRRect(hole),
      ),
      Paint()..color = Colors.black.withValues(alpha: 0.55),
    );
    canvas.drawRRect(
      hole,
      Paint()
        ..color = AppTokens.onBrand
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3,
    );
  }

  @override
  bool shouldRepaint(_FramePainter old) => old.window != window;
}

class _CameraError extends StatelessWidget {
  const _CameraError({required this.error});

  final MobileScannerException error;

  @override
  Widget build(BuildContext context) {
    final denied = error.errorCode == MobileScannerErrorCode.permissionDenied;
    return ColoredBox(
      color: Colors.black,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(AppTokens.s32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.no_photography_outlined, color: AppTokens.onBrandMuted, size: 40),
              const SizedBox(height: AppTokens.s16),
              Text(
                denied
                    ? 'Zebu Echo is not allowed to use the camera. Allow "Camera" in Android settings, or type the code instead.'
                    : "The camera couldn't start. Type the code shown in the browser instead.",
                textAlign: TextAlign.center,
                style: const TextStyle(color: AppTokens.onBrand, fontSize: 15, height: 1.4),
              ),
              if (denied) ...[
                const SizedBox(height: AppTokens.s16),
                TextButton(
                  style: TextButton.styleFrom(foregroundColor: AppTokens.onBrand),
                  onPressed: openAppSettings,
                  child: const Text('Open Android settings'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
