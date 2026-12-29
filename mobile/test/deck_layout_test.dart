import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lazydeck/app/state.dart';
import 'package:lazydeck/protocol/models.dart';
import 'package:lazydeck/transport/lazydeck_client.dart';
import 'package:lazydeck/ui/deck_panel.dart';
import 'package:lazydeck/ui/status_bar.dart';
import 'package:lazydeck/utils/bento_grid.dart';

void main() {
  testWidgets('small phone supports the compact deck and high RTT status', (
    tester,
  ) async {
    final actions = List.generate(
      10,
      (i) => ActionItemModel(
        id: 'a$i',
        label: 'Action $i',
        icon: 'zap',
        accent: 'cyan',
      ),
    );
    final controller = LazyDeckController()
      ..groups = [ActionGroupModel(id: 'test', name: 'Test', items: actions)]
      ..deckTiles = BentoGridEngine.buildDefaultLayout(
        actions.map((e) => e.id).toList(),
      )
      ..status = ConnectionStatus.connected
      ..activeChannel = 'Bonjour'
      ..rttMs = 999;
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 320,
              child: Column(
                children: [
                  LazyDeckStatusBar(
                    controller: controller,
                    onOpenSettings: () {},
                    onOpenEditor: () {},
                    onOpenTextInput: () {},
                    onPasteClipboard: () {},
                  ),
                  SizedBox(
                    height: 160,
                    child: DeckPanel(
                      controller: controller,
                      editMode: false,
                      onToggleEditMode: () {},
                      onOpenConnect: () {},
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    expect(find.text('Action 1'), findsOneWidget);
  });
}
