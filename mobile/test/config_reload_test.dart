import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazydeck/app/state.dart';
import 'package:lazydeck/protocol/records.dart';
import 'package:lazydeck/transport/lazydeck_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> waitFor(bool Function() done) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) fail('Configuration not received');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'hot reload keeps the last valid layout and only resets changed defaults',
    () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final dir = await Directory.systemTemp.createTemp('ld-reload');
      addTearDown(() => dir.delete(recursive: true));
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = probe.port;
      final usbPort = port == 19421 ? 19422 : 19421;
      await probe.close();
      final token = clientNonce();
      final file = File('${dir.path}/config.yaml');
      Future<void> save(
        String label, {
        double sensitivity = 1.4,
        bool natural = true,
      }) async {
        final replacement = File('${dir.path}/saving.yaml');
        await replacement.writeAsString('''
server: {lan_port: $port, usb_mobile_port: $usbPort}
auth: {token: " $token "}
touchpad: {default_sensitivity: $sensitivity, natural_scroll: $natural}
groups:
  - id: demo
    name: Test
    items:
      - id: demo
        label: "$label"
        action: {type: hotkey, keys: [mod, a]}
''');
        await replacement.rename(file.path);
      }

      await save('initial');
      final daemon = await Process.start(
        '../desktop/target/debug/lazydeck-daemon',
        ['--no-qr', '--no-mdns', '--no-usb', '--config', file.path],
      );
      daemon.stdout.drain<void>();
      daemon.stderr.drain<void>();
      addTearDown(() async {
        daemon.kill();
        await daemon.exitCode;
      });
      final controller = LazyDeckController();
      addTearDown(controller.dispose);
      await controller.updateConnectionSettings(
        host: '127.0.0.1',
        lanPort: port,
        usbPort: usbPort,
        token: token,
        mode: ConnectionMode.lanOnly,
      );
      String? label() => controller.allActions.firstOrNull?.label;
      await waitFor(() => label() == 'initial');
      await controller.updateTouchpadSettings(
        sensitivity: 2.4,
        naturalScroll: false,
      );
      await save('edited');
      await waitFor(() => label() == 'edited');
      expect(controller.sensitivity, 2.4);
      expect(controller.naturalScroll, isFalse);
      await file.writeAsString('');
      await Future<void>.delayed(const Duration(milliseconds: 850));
      expect(label(), 'edited');
      await save('new speed', sensitivity: 1.8);
      await waitFor(() => label() == 'new speed');
      expect(controller.sensitivity, closeTo(1.8, 0.001));
      expect(controller.naturalScroll, isFalse);
      await save('new scroll', sensitivity: 1.8, natural: false);
      await waitFor(() => label() == 'new scroll');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey('cp_sensitivity'), isFalse);
      expect(prefs.containsKey('cp_natural_scroll'), isFalse);
      expect(controller.isConnected, isTrue);
    },
    skip: Platform.environment['LD_INTEROP'] != '1',
  );
}
