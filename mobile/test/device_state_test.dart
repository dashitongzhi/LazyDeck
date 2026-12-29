import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazydeck/app/state.dart';
import 'package:lazydeck/protocol/models.dart';
import 'package:lazydeck/protocol/records.dart';
import 'package:lazydeck/transport/lazydeck_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const speech = MethodChannel('com.kral.lazydeck/speech');
  const storage = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  late LazyDeckController controller;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    controller = LazyDeckController()..mode = ConnectionMode.lanOnly;
  });
  tearDown(() {
    controller.dispose();
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(speech, null);
    messenger.setMockMethodCallHandler(storage, null);
  });

  test(
    'changing computers cancels phone dictation and clears preview',
    () async {
      controller
        ..token = clientNonce()
        ..voiceSource = VoiceInputSource.phoneMic
        ..isPhoneVoiceRecording = true
        ..phoneVoicePreview = 'unfinished';
      await controller.applyPairing(
        PairingInfo(
          host: '',
          port: 19420,
          usbPort: 19421,
          token: clientNonce(),
        ),
      );
      expect(controller.isPhoneVoiceRecording, isFalse);
      expect(controller.phoneVoicePreview, isEmpty);
    },
  );

  test('cancelling during permission request ignores the late start', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final started = Completer<bool>();
    final calls = <String>[];
    messenger.setMockMethodCallHandler(speech, (call) async {
      calls.add(call.method);
      if (call.method == 'start') return started.future;
      return '';
    });
    controller
      ..status = ConnectionStatus.connected
      ..voiceSource = VoiceInputSource.phoneMic;
    controller.triggerAction('voice_input');
    await controller.cancelPhoneMicVoice();
    started.complete(true);
    await Future<void>.delayed(Duration.zero);
    expect(calls, ['start', 'cancel']);
    expect(controller.isVoiceActive, isFalse);
  });

  test('backgrounding during speech finalization cancels late text', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final stopped = Completer<String>();
    final calls = <String>[];
    messenger.setMockMethodCallHandler(speech, (call) async {
      calls.add(call.method);
      if (call.method == 'stop') return stopped.future;
      return '';
    });
    controller
      ..status = ConnectionStatus.connected
      ..voiceSource = VoiceInputSource.phoneMic
      ..isPhoneVoiceRecording = true
      ..phoneVoicePreview = 'partial';
    controller.triggerAction('voice_input');
    // RemotePage only cancels a still-active session on pause.
    if (controller.isVoiceActive) await controller.cancelPhoneMicVoice();
    stopped.complete('final');
    await Future<void>.delayed(Duration.zero);
    expect(calls, ['stop', 'cancel']);
    expect(controller.isVoiceActive, isFalse);
    expect(controller.lastToastMessage, '已取消语音输入');
  });

  test('a second stop tap cannot discard the final transcription', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final stopped = Completer<String>();
    final calls = <String>[];
    messenger.setMockMethodCallHandler(speech, (call) async {
      calls.add(call.method);
      if (call.method == 'stop') return stopped.future;
      return true;
    });
    controller
      ..status = ConnectionStatus.connected
      ..voiceSource = VoiceInputSource.phoneMic
      ..isPhoneVoiceRecording = true;
    controller.triggerAction('voice_input');
    controller.triggerAction('voice_input');
    stopped.complete('final');
    await Future<void>.delayed(Duration.zero);
    expect(calls, ['stop']);
    expect(controller.lastToastMessage, '已发送：final');
    expect(controller.toastSeq, 1);
    expect(controller.isVoiceActive, isFalse);
  });

  test(
    'unavailable secure storage does not persist new secrets in preferences',
    () async {
      messenger.setMockMethodCallHandler(
        storage,
        (_) async => throw PlatformException(code: 'unavailable'),
      );
      await controller.applyPairing(
        PairingInfo(
          host: '',
          port: 19420,
          usbPort: 19421,
          token: clientNonce(),
        ),
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.containsKey('cp_token'), isFalse);
      expect(prefs.containsKey('cp_saved_devices_v1'), isFalse);
      expect(controller.token.isNotEmpty, isTrue);
      expect(controller.lastToastIsError, isTrue);
    },
  );
  test(
    'forgetting a computer while storage is locked survives a restart',
    () async {
      final original = clientNonce();
      final backup = clientNonce();
      SharedPreferences.setMockInitialValues({
        'cp_mode': ConnectionMode.lanOnly.index,
      });
      final stored = {
        'lazydeck.token.v1': original,
        'lazydeck.saved_devices.v1': jsonEncode([
          {'token': original},
          {'token': backup},
        ]),
      };
      var locked = false;
      messenger.setMockMethodCallHandler(storage, (call) async {
        if (locked) throw PlatformException(code: 'locked');
        final key = call.arguments['key'] as String;
        if (call.method == 'read') return stored[key];
        if (call.method == 'write') stored[key] = call.arguments['value'];
        if (call.method == 'delete') stored.remove(key);
        return null;
      });
      await controller.init();
      expect(controller.savedDevices.length, 2);
      locked = true;
      await controller.removeSavedDevice(original);
      locked = false;
      final restored = LazyDeckController();
      addTearDown(restored.dispose);
      await restored.init();
      expect(restored.token.isEmpty, isTrue);
      expect(restored.savedDevices.length, 1);
      expect(restored.savedDevices.single.token == backup, isTrue);
      expect(stored.values.any((value) => value.contains(original)), isFalse);
    },
  );
  test(
    'a recovered device-list read preserves other devices before writing',
    () async {
      final original = clientNonce();
      final backup = clientNonce();
      final newer = clientNonce();
      SharedPreferences.setMockInitialValues({
        'cp_saved_devices_v1': jsonEncode([
          {'token': original},
        ]),
      });
      final stored = <String, String>{
        'lazydeck.saved_devices.v1': jsonEncode([
          {'token': original},
          {'token': backup},
        ]),
      };
      var failDeviceListRead = true;
      messenger.setMockMethodCallHandler(storage, (call) async {
        final key = call.arguments['key'] as String;
        if (call.method == 'read' &&
            key == 'lazydeck.saved_devices.v1' &&
            failDeviceListRead) {
          throw PlatformException(code: 'locked');
        }
        if (call.method == 'read') return stored[key];
        if (call.method == 'write') {
          stored[key] = call.arguments['value'] as String;
        }
        if (call.method == 'delete') stored.remove(key);
        return null;
      });
      await controller.init();
      expect(controller.savedDevices.length, 1);
      failDeviceListRead = false;
      await controller.applyPairing(
        PairingInfo(host: '', port: 19420, usbPort: 19421, token: newer),
      );
      final persisted =
          (jsonDecode(stored['lazydeck.saved_devices.v1']!) as List)
              .whereType<Map<String, dynamic>>()
              .map((entry) => entry['token'])
              .toSet();
      expect(persisted, containsAll([original, backup, newer]));
    },
  );
  test(
    'an unreadable legacy list cannot break forgetting a computer',
    () async {
      SharedPreferences.setMockInitialValues({
        'cp_saved_devices_v1': 'broken data',
      });
      controller.token = clientNonce();
      await controller.removeSavedDevice(controller.token);
      expect(controller.token.isEmpty, isTrue);
    },
  );

  test('a malformed saved entry does not erase other computers', () async {
    final original = clientNonce();
    final stored = <String, String>{
      'lazydeck.saved_devices.v1': jsonEncode([
        {'token': clientNonce(), 'port': 'invalid'},
        {'token': original},
      ]),
    };
    messenger.setMockMethodCallHandler(storage, (call) async {
      final key = call.arguments['key'] as String;
      if (call.method == 'read') return stored[key];
      if (call.method == 'write') stored[key] = call.arguments['value'];
      return null;
    });
    await controller.init();
    expect(controller.savedDevices.length, 1);
    await controller.applyPairing(
      PairingInfo(host: '', port: 19420, usbPort: 19421, token: clientNonce()),
    );
    final saved = jsonDecode(stored['lazydeck.saved_devices.v1']!) as List;
    expect(saved.length, 2);
    expect(saved.any((item) => item['token'] == original), isTrue);
  });
}
