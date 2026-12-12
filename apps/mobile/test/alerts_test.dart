import 'dart:async';

import 'package:anvil/models/anvil_event.dart';
import 'package:anvil/services/alerts.dart';
import 'package:anvil/services/anvil_api.dart';
import 'package:anvil/state/anvil_controller.dart';
import 'package:flutter/services.dart';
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

ChatMessage _message(String id, {String body = 'hi', bool outbound = false}) =>
    ChatMessage(
      id: id,
      from: 'bob',
      conversation: const ConversationRef.direct('bob'),
      body: body,
      atMs: 0,
      outbound: outbound,
      delivery: MessageDelivery.values.first,
      deliveredCount: 0,
      totalCount: 1,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('dev.anvil/alerts');

  late _FakeApi api;
  late AnvilController controller;
  late Alerts alerts;
  late List<MethodCall> sent;
  late List<String> opened;

  setUp(() {
    api = _FakeApi();
    controller = AnvilController(api);
    sent = [];
    opened = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      sent.add(call);
      return null;
    });
    alerts = Alerts(controller,
        onOpenConversation: (conversation, title) => opened.add(conversation.key));
  });

  tearDown(() {
    alerts.dispose();
    controller.dispose();
    messenger.setMockMethodCallHandler(channel, null);
  });

  Future<void> emit(AnvilEvent event) async {
    api.source.add(event);
    await pumpEventQueue();
  }

  Future<void> tap(String action, String target) async {
    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(
          MethodCall('action', {'action': action, 'target': target})),
      (_) {},
    );
  }

  List<Map<Object?, Object?>> calls(String method) => [
        for (final call in sent)
          if (call.method == method) call.arguments as Map<Object?, Object?>
      ];

  const ringing = IncomingCall(peerId: 'bob', displayName: 'Bob');

  test('a call rings until it is over', () async {
    await emit(ringing);
    await emit(const CallFinished(peerId: 'bob', reason: CallEndReason.cancelled));

    expect(calls('status').map((s) => s['kind']), ['ringing', 'idle']);
    expect(calls('status').first['title'], 'Bob');
  });

  test('answering from an alert answers that call and no other', () async {
    await emit(ringing);
    await tap('accept', 'carol');
    expect(api.commands, isNot(contains('acceptCall')));

    await tap('accept', 'bob');
    expect(api.commands, contains('acceptCall'));
  });

  test('an answer that arrives after the call ended does nothing', () async {
    await emit(ringing);
    await emit(const CallFinished(peerId: 'bob', reason: CallEndReason.cancelled));
    await tap('accept', 'bob');
    await tap('end', 'bob');

    expect(api.commands, isEmpty);
  });

  test('muting from the system call screen sets it, never flips it', () async {
    await emit(ringing);
    await emit(const MuteChanged(true));
    expect(calls('status').last['muted'], 'true');

    await tap('mute', '');
    expect(api.commands, isEmpty);
    await tap('unmute', '');
    expect(api.commands, ['unmute']);
  });

  test('a message alerts once, however many ways it arrives', () async {
    await emit(MessageReceived(_message('1')));
    await emit(MessageReceived(_message('1')));
    await emit(MessageReceived(_message('2', outbound: true)));

    expect(calls('message').map((m) => m['id']), ['1']);
  });

  test('the conversation on screen does not alert, and clears its alerts', () async {
    const bob = ConversationRef.direct('bob');
    await emit(MessageReceived(_message('1')));
    controller.startViewing(bob);
    await emit(MessageReceived(_message('2')));

    expect(calls('message').map((m) => m['id']), ['1']);
    expect(calls('clear').single['key'], 'peer:bob');

    controller.stopViewing(bob);
    await emit(MessageReceived(_message('3')));
    expect(calls('message').map((m) => m['id']), ['1', '3']);
  });

  test('a long message is cut without splitting a character', () async {
    await emit(MessageReceived(_message('1', body: '🔨' * 500)));

    expect(calls('message').single['body'], '${'🔨' * 200}…');
  });

  test('tapping a message opens it, unless it is gone or already open', () async {
    await tap('open', 'peer:bob');
    expect(opened, isEmpty);

    await emit(MessageReceived(_message('1')));
    await tap('open', 'peer:bob');
    expect(opened, ['peer:bob']);

    controller.startViewing(const ConversationRef.direct('bob'));
    await tap('open', 'peer:bob');
    expect(opened, ['peer:bob']);
  });
}
