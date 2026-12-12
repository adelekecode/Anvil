import 'dart:async';

import 'package:anvil/models/anvil_event.dart';
import 'package:anvil/screens/home_screen.dart';
import 'package:anvil/services/anvil_api.dart';
import 'package:anvil/state/anvil_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeApi implements AnvilApi {
  final source = StreamController<AnvilEvent>();
  final names = <String>[];

  @override
  Stream<AnvilEvent> get events => source.stream;

  @override
  void renameProfile(String displayName) {
    names.add(displayName);
    source.add(_profile(displayName));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

AnvilEvent _profile(String name) => AnvilEvent.fromJson({
      'type': 'profileReady',
      'displayName': name,
      'peerId': 'anv_me',
      'fingerprint': '47:96:B0:1E',
    });

void main() {
  for (final button in ['Save', 'Cancel']) {
    testWidgets('the rename dialog closes cleanly on $button', (tester) async {
      final api = _FakeApi();
      final controller = AnvilController(api);
      addTearDown(controller.dispose);
      api.source.add(_profile('Alice'));
      await tester.pumpWidget(MaterialApp(
        home: AnimatedBuilder(
          animation: controller,
          builder: (_, __) => HomeScreen(controller: controller),
        ),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Alice'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, 'Alicia');
      await tester.tap(find.text(button));
      // The dialog is still on screen, fading out, for these frames, and the
      // keyboard sliding away makes it lay out again.
      await tester.pump();
      tester.view.viewInsets = const FakeViewPadding(bottom: 10);
      addTearDown(tester.view.reset);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(api.names, button == 'Save' ? ['Alicia'] : isEmpty);
      expect(find.text(button == 'Save' ? 'Alicia' : 'Alice'), findsOneWidget);
    });
  }
}
