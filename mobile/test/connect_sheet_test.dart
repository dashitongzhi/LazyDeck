import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazydeck/app/state.dart';
import 'package:lazydeck/protocol/models.dart';
import 'package:lazydeck/protocol/records.dart';
import 'package:lazydeck/transport/lazydeck_client.dart';
import 'package:lazydeck/ui/connect_sheet.dart';
import 'package:shadcn_ui/shadcn_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('only valid computer pairing codes can replace a pairing', () {
    final valid = <String, dynamic>{
      'host': 'mac.local,100.64.0.2',
      'token': clientNonce(),
    };
    expect(PairingInfo.fromQr(valid).port, 19420);
    for (final invalid in [
      {'host': ''},
      {'token': 'invalid'},
      {'port': 0},
      {'port': 19421},
      {'port': 19420.5},
      {'usbPort': 65536},
      {'host': ', ,'},
    ]) {
      expect(
        () => PairingInfo.fromQr({...valid, ...invalid}),
        throwsFormatException,
      );
    }
  });

  Future<LazyDeckController> showSheet(
    WidgetTester tester, {
    Size size = const Size(375, 812),
  }) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final controller = LazyDeckController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      ShadApp(
        home: Scaffold(body: ConnectSheet(controller: controller)),
      ),
    );
    await tester.pumpAndSettle();
    return controller;
  }

  testWidgets('an open sheet tracks touchpad changes on a small phone', (
    tester,
  ) async {
    final controller = await showSheet(tester, size: const Size(320, 568));
    await controller.updateTouchpadSettings(
      sensitivity: 2.4,
      naturalScroll: false,
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('2.4x'), findsOneWidget);
    expect(tester.widget<ShadSwitch>(find.byType(ShadSwitch)).value, isFalse);
    final slider = find.byType(ShadSlider);
    await tester.ensureVisible(slider);
    await tester.pumpAndSettle();
    await tester.tapAt(tester.getCenter(slider));
    await tester.pumpAndSettle();
    expect(controller.sensitivity, closeTo(1.75, 0.15));
    expect(tester.takeException(), isNull);
  });

  testWidgets('connection sheet lays out all modes with a single selection', (
    tester,
  ) async {
    final controller = await showSheet(tester);
    expect(tester.takeException(), isNull);
    final mode = find.text('自动 + 蓝牙');
    await tester.ensureVisible(mode);
    await tester.pumpAndSettle();
    await tester.tap(mode);
    await tester.pumpAndSettle();
    expect(controller.mode, ConnectionMode.autoBle);
    TextStyle style(String label) =>
        tester.widget<Text>(find.text(label)).style!;
    expect(style('自动').color, style('仅 USB').color);
    expect(style('自动').color, isNot(style('自动 + 蓝牙').color));
    await tester.tap(find.text('自动'));
    await tester.pumpAndSettle();
    expect(controller.mode, ConnectionMode.auto);
  });

  testWidgets('equal ports are rejected before changing the saved computer', (
    tester,
  ) async {
    final controller = await showSheet(tester);
    final inputs = find.byType(EditableText);
    await tester.enterText(inputs.at(3), clientNonce());
    await tester.enterText(inputs.at(4), '19420');
    final save = find.text('保存并连接');
    await tester.ensureVisible(save);
    await tester.pumpAndSettle();
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(controller.token.isEmpty, isTrue);
    expect(controller.savedDevices, isEmpty);
    expect(find.textContaining('不能相同'), findsOneWidget);
  });

  testWidgets('app icon selector switches choices and rolls back on failure', (
    tester,
  ) async {
    const channel = MethodChannel('com.kral.lazydeck/app_icon');
    final calls = <String>[];
    var failNext = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'getCurrentIcon') return 'silver';
          if (call.method == 'setIcon') {
            calls.add(call.arguments as String);
            if (failNext) {
              throw PlatformException(
                code: 'SET_ICON_FAILED',
                message: '系统暂不允许切换',
              );
            }
            return true;
          }
          return null;
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    final controller = await showSheet(tester);
    expect(controller.appIcon, AppIconChoice.silver);
    expect(find.text('应用图标'), findsOneWidget);
    expect(find.text('原版圆环'), findsOneWidget);

    await tester.tap(find.text('原版圆环'));
    await tester.pumpAndSettle();
    expect(controller.appIcon, AppIconChoice.classic);

    failNext = true;
    await controller.setAppIcon(AppIconChoice.spaceBlack);
    await tester.pumpAndSettle();
    expect(controller.appIcon, AppIconChoice.classic);
    expect(calls, contains('spaceBlack'));
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}
