import 'package:flutter_test/flutter_test.dart';
import 'package:zebu_call_tracker/features/browser_link/data/browser_link_repository.dart';

void main() {
  group('normaliseBrowserCode', () {
    test('drops the dash, spaces and case', () {
      expect(normaliseBrowserCode(' k7qm-3xpt '), 'K7QM3XPT');
      expect(normaliseBrowserCode('K7QM 3XPT'), 'K7QM3XPT');
    });
  });

  group('browserCodeFromQr', () {
    test("reads the extension's deep link", () {
      expect(browserCodeFromQr('zebuecho://link-browser?code=K7QM3XPT'), 'K7QM3XPT');
      expect(browserCodeFromQr(' ZEBUECHO://link-browser?code=k7qm-3xpt '), 'K7QM3XPT');
    });

    test('accepts a bare code', () {
      expect(browserCodeFromQr('K7QM-3XPT'), 'K7QM3XPT');
      expect(browserCodeFromQr('k7qm3xpt'), 'K7QM3XPT');
    });

    test('refuses QR codes that are not ours', () {
      expect(browserCodeFromQr(null), isNull);
      expect(browserCodeFromQr(''), isNull);
      expect(browserCodeFromQr('https://example.com/?code=K7QM3XPT'), isNull);
      expect(browserCodeFromQr('zebuecho://other?code=K7QM3XPT'), isNull);
      expect(browserCodeFromQr('zebuecho://link-browser?code=SHORT'), isNull);
      expect(browserCodeFromQr('WIFI:S:office;T:WPA;P:secret;;'), isNull);
      expect(browserCodeFromQr('K7QM-3XPT-EXTRA'), isNull);
    });
  });

  group('ClickToCallPreferences.fromJson', () {
    test('reads the server shape', () {
      final p = ClickToCallPreferences.fromJson({
        'enabled': true,
        'mode': 'auto',
        'org_mode': 'dialer',
        'my_mode': 'auto',
        'can_choose_mode': true,
      });
      expect(p.enabled, isTrue);
      expect(p.mode, BrowserCallMode.auto);
      expect(p.orgMode, BrowserCallMode.dialer);
      expect(p.myMode, BrowserCallMode.auto);
      expect(p.canChooseMode, isTrue);
    });

    test('null my_mode follows the organisation; unknown values fall back to dialer', () {
      final p = ClickToCallPreferences.fromJson({'enabled': true, 'mode': 'sideways', 'my_mode': null});
      expect(p.myMode, isNull);
      expect(p.mode, BrowserCallMode.dialer);
      expect(p.canChooseMode, isFalse);
    });
  });

  test('LinkedBrowser falls back to a generic label', () {
    final b = LinkedBrowser.fromJson({'id': 'bl_1', 'label': '  ', 'dial_count': 3});
    expect(b.label, 'Browser');
    expect(b.dialCount, 3);
  });
}
