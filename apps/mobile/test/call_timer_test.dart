import 'dart:async';

import 'package:anvil/models/anvil_event.dart';
import 'package:anvil/screens/call_screen.dart';
import 'package:anvil/services/anvil_api.dart';
import 'package:anvil/state/anvil_controller.dart';
import 'package:anvil/util/elapsed.dart';
import 'package:anvil/widgets/call_timer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeApi implements AnvilApi {
  final source = StreamController<AnvilEvent>();

  @override
  Stream<AnvilEvent> get events => source.stream;

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

AnvilEvent _call(CallPhase phase) =>
    CallStateChanged(phase: phase, peerId: 'bob', displayName: 'Bob');

void main() {
  test('times read the way a phone shows them', () {
    expect(formatElapsed(Duration.zero), '0:00');
    expect(formatElapsed(const Duration(seconds: 5, milliseconds: 999)), '0:05');
    expect(formatElapsed(const Duration(minutes: 12, seconds: 40)), '12:40');
    expect(formatElapsed(const Duration(hours: 1, minutes: 2, seconds: 9)), '1:02:09');
  });

  test('only time spent connected is counted, and each call starts over',
      () async {
    final api = _FakeApi();
    final controller = AnvilController(api);
    addTearDown(controller.dispose);
    Future<void> become(CallPhase phase) async {
      api.source.add(_call(phase));
      await pumpEventQueue();
    }

    await become(CallPhase.outgoing);
    expect(controller.callElapsed, isNull);

    await become(CallPhase.active);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    // Hearing again that the call is connected does not restart the clock.
    await become(CallPhase.active);
    expect(controller.callElapsed, greaterThan(const Duration(milliseconds: 50)));

    await become(CallPhase.idle);
    expect(controller.callElapsed, isNull);
    await become(CallPhase.active);
    expect(controller.callElapsed, lessThan(const Duration(milliseconds: 50)));
  });

  testWidgets('the timer counts every second', (tester) async {
    var elapsed = const Duration(seconds: 58, milliseconds: 400);
    await tester.pumpWidget(MaterialApp(home: CallTimer(elapsed: () => elapsed)));
    expect(find.text('0:58'), findsOneWidget);

    elapsed = const Duration(seconds: 59);
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.text('0:59'), findsOneWidget);

    elapsed = const Duration(minutes: 1);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('1:00'), findsOneWidget);
  });

  testWidgets('the call screen shows the time once connected', (tester) async {
    final api = _FakeApi();
    final controller = AnvilController(api);
    addTearDown(controller.dispose);
    await tester.pumpWidget(MaterialApp(
      home: AnimatedBuilder(
        animation: controller,
        builder: (_, __) => CallScreen(controller: controller),
      ),
    ));
    api.source.add(_call(CallPhase.outgoing));
    await tester.pumpAndSettle();
    expect(find.text('Calling…'), findsOneWidget);
    expect(find.byType(CallTimer), findsNothing);

    api.source.add(_call(CallPhase.active));
    await tester.pumpAndSettle();
    expect(find.text('0:00'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });
}
