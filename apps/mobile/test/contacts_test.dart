import 'dart:async';

import 'package:anvil/models/anvil_event.dart';
import 'package:anvil/screens/home_screen.dart';
import 'package:anvil/screens/peer_screen.dart';
import 'package:anvil/services/anvil_api.dart';
import 'package:anvil/state/anvil_controller.dart';
import 'package:anvil/util/ago.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeApi implements AnvilApi {
  final source = StreamController<AnvilEvent>();
  final commands = <String>[];

  @override
  Stream<AnvilEvent> get events => source.stream;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    commands.add(invocation.memberName.toString().split('"')[1]);
    return null;
  }
}

Map<String, dynamic> _contact(String name, {String trust = 'unverified'}) => {
      'peerId': 'anv_$name',
      'fingerprint': 'fp-$name',
      'displayName': name,
      'trust': trust,
      'lastContact': DateTime.now().millisecondsSinceEpoch ~/ 1000,
    };

AnvilEvent _contacts(List<Map<String, dynamic>> contacts) =>
    AnvilEvent.fromJson({'type': 'contactsChanged', 'contacts': contacts});

AnvilEvent _nearby(String name) => AnvilEvent.fromJson({
      'type': 'peerDiscovered',
      'fingerprint': 'fp-$name',
      'peerId': 'anv_$name',
      'displayName': name,
      'confirmed': true,
    });

void main() {
  late _FakeApi api;
  late AnvilController controller;

  setUp(() {
    api = _FakeApi();
    controller = AnvilController(api);
  });
  tearDown(() => controller.dispose());

  Future<void> emit(AnvilEvent event) async {
    api.source.add(event);
    await pumpEventQueue();
  }

  test('someone nearby is recognised, whichever is heard of first', () async {
    await emit(_nearby('Bob'));
    expect(controller.peers.single.known, isFalse);

    await emit(_contacts([_contact('Bob', trust: 'verified'), _contact('Carol')]));
    expect(controller.peers.single.known, isTrue);
    expect(controller.peers.single.trust, PeerTrust.verified);

    await emit(_nearby('Carol'));
    expect(controller.peerById('anv_Carol')!.known, isTrue);
  });

  test('forgetting someone makes them new again', () async {
    await emit(_nearby('Bob'));
    await emit(_contacts([_contact('Bob', trust: 'verified')]));
    await emit(_contacts([]));

    expect(controller.contacts, isEmpty);
    expect(controller.peers.single.known, isFalse);
    expect(controller.peers.single.trust, isNull);
  });

  test('someone who leaves is no longer nearby but keeps their name', () async {
    await emit(_contacts([_contact('Bob')]));
    await emit(_nearby('Bob'));
    await emit(AnvilEvent.fromJson({'type': 'peerLost', 'peerId': 'anv_Bob'}));

    expect(controller.peers, isEmpty);
    expect(controller.nameOf('anv_Bob'), 'Bob');
  });

  test('days are counted by the calendar', () {
    final now = DateTime(2026, 12, 12, 9);
    expect(daysAgo(DateTime(2026, 12, 12, 1), now: now), 'today');
    expect(daysAgo(DateTime(2026, 12, 11, 23), now: now), 'yesterday');
    expect(daysAgo(DateTime(2026, 12, 8), now: now), '4 days ago');
    expect(daysAgo(DateTime(2026, 3, 3), now: now), '3 Mar');
    expect(daysAgo(DateTime(2025, 12, 31), now: now), '31 Dec 2025');
    expect(daysAgo(DateTime(2026, 12, 13), now: now), 'today');
  });

  testWidgets('the home screen lists a few, and all of them on request',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 3000);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: AnimatedBuilder(
        animation: controller,
        builder: (_, __) => HomeScreen(controller: controller),
      ),
    ));
    expect(find.textContaining('will be listed here'), findsOneWidget);

    api.source.add(_contacts([
      for (final name in ['Ada', 'Bob', 'Carol', 'Dan']) _contact(name),
    ]));
    api.source.add(_nearby('Bob'));
    await tester.pumpAndSettle();
    expect(find.text('Nearby now'), findsOneWidget);
    expect(find.text('Last talked today'), findsNWidgets(2));
    expect(find.text('Dan'), findsNothing);

    await tester.tap(find.text('See all'));
    await tester.pumpAndSettle();
    expect(find.text('Dan'), findsOneWidget);
  });

  testWidgets('a contact out of range cannot be called, but can be removed',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 3000);
    addTearDown(tester.view.reset);
    api.source.add(_contacts([_contact('Bob')]));
    await tester.pumpWidget(MaterialApp(
      home: PeerScreen(controller: controller, fingerprint: 'fp-Bob'),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Not nearby · last talked today'), findsOneWidget);

    await tester.tap(find.text('Voice call'));
    expect(api.commands, isNot(contains('callPeer')));

    await tester.tap(find.text('Remove from connections'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    expect(api.commands, contains('forgetContact'));
  });
}
