import 'dart:async';
import 'dart:io';

import 'package:anvil/models/anvil_event.dart';
import 'package:anvil/screens/chat_screen.dart';
import 'package:anvil/services/anvil_api.dart';
import 'package:anvil/services/chat_media.dart';
import 'package:anvil/state/anvil_controller.dart';
import 'package:anvil/util/file_size.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeApi implements AnvilApi {
  final source = StreamController<AnvilEvent>(sync: true);
  final texts = <String>[];
  final files = <Attachment>[];

  @override
  Stream<AnvilEvent> get events => source.stream;

  @override
  void sendDirectMessage(String peerId, String body) => texts.add(body);

  @override
  void sendFile(String peerId, Attachment file) => files.add(file);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  const channel = MethodChannel('dev.anvil/media');
  const bob = ConversationRef.direct('bob');
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final media = ChatMedia.instance;

  late _FakeApi api;
  late AnvilController controller;
  late List<String> native;
  late int recordedMs;
  late Directory folder;

  setUp(() {
    folder = Directory.systemTemp.createTempSync('anvil-chat');
    native = [];
    recordedMs = 2400;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel,
        (call) async {
      native.add(call.method);
      return switch (call.method) {
        'startRecording' => 'recording',
        'stopRecording' => {
            'path': '${folder.path}/note.m4a',
            'durationMs': recordedMs,
          },
        'play' || 'open' => true,
        _ => null,
      };
    });
  });

  tearDown(() {
    folder.deleteSync(recursive: true);
  });

  Future<void> fromNative(String method, [Object? arguments]) =>
      binding.defaultBinaryMessenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(MethodCall(method, arguments)),
        (_) {},
      );

  Future<void> open(WidgetTester tester) async {
    // Not in setUp, whose async work the test clock does not move along.
    api = _FakeApi();
    controller = AnvilController(api);
    addTearDown(controller.dispose);
    await tester.pumpWidget(MaterialApp(
      home: ChatScreen(
        controller: controller,
        conversation: bob,
        title: 'Bob',
      ),
    ));
    await tester.pump();
  }

  void receive(
    String id, {
    String body = '',
    Map<String, Object>? attachment,
    bool outbound = false,
    String state = 'delivered',
  }) =>
      api.source.add(AnvilEvent.fromJson({
        'type': 'messageReceived',
        'id': id,
        'from': outbound ? 'me' : 'bob',
        'conversation': {'kind': 'direct', 'peerId': 'bob'},
        'body': body,
        'attachment': attachment,
        'outbound': outbound,
        'delivery': {'state': state},
      }));

  testWidgets('the microphone becomes send once there is text', (tester) async {
    await open(tester);
    expect(find.byIcon(Icons.mic), findsOneWidget);

    await tester.enterText(find.byType(TextField), ' hello ');
    await tester.pump();
    expect(find.byIcon(Icons.mic), findsNothing);
    expect(find.byIcon(Icons.photo_camera_outlined), findsNothing);

    await tester.tap(find.byIcon(Icons.send));
    await tester.pump(const Duration(milliseconds: 300));
    expect(api.texts, ['hello']);
    expect(find.byIcon(Icons.mic), findsOneWidget);
  });

  testWidgets('tapping records hands-free until sent', (tester) async {
    await open(tester);
    await tester.tap(find.byIcon(Icons.mic));
    await tester.pump(const Duration(milliseconds: 300));
    await fromNative('level', -10.0);
    await tester.pump();
    expect(find.byTooltip('Delete recording'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.send));
    await tester.pump(const Duration(milliseconds: 300));

    final note = api.files.single;
    expect(note.kind, AttachmentKind.voice);
    expect(note.duration, const Duration(milliseconds: 2400));
    expect(note.waveform, hasLength(ChatMedia.bars));
    expect(find.byType(TextField), findsOneWidget);
  });

  testWidgets('holding records until let go', (tester) async {
    await open(tester);
    final finger =
        await tester.startGesture(tester.getCenter(find.byIcon(Icons.mic)));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(find.textContaining('Slide to cancel'), findsOneWidget);
    expect(api.files, isEmpty);

    await finger.up();
    await tester.pump(const Duration(milliseconds: 300));
    expect(api.files, hasLength(1));
  });

  testWidgets('sliding away while holding throws it out', (tester) async {
    await open(tester);
    final finger =
        await tester.startGesture(tester.getCenter(find.byIcon(Icons.mic)));
    await tester.pump(const Duration(milliseconds: 400));
    await finger.moveBy(const Offset(-160, 0));
    await tester.pump(const Duration(milliseconds: 300));
    await finger.up();
    await tester.pump(const Duration(milliseconds: 300));

    expect(native, contains('stopRecording'));
    expect(api.files, isEmpty);
    expect(media.recording, RecordingState.idle);
  });

  testWidgets('a slip of the finger is not sent', (tester) async {
    recordedMs = 300;
    await open(tester);
    final finger =
        await tester.startGesture(tester.getCenter(find.byIcon(Icons.mic)));
    await tester.pump(const Duration(milliseconds: 400));
    await finger.up();
    await tester.pump(const Duration(milliseconds: 300));
    expect(api.files, isEmpty);
    expect(find.textContaining('Hold to record'), findsOneWidget);
  });

  testWidgets('a call keeps the recording for the user to decide on',
      (tester) async {
    await open(tester);
    await tester.tap(find.byIcon(Icons.mic));
    await tester.pump(const Duration(milliseconds: 300));

    api.source.add(AnvilEvent.fromJson(const {
      'type': 'callStateChanged',
      'call': 'incoming',
      'peerId': 'carol',
      'displayName': 'Carol',
    }));
    await tester.pump(const Duration(milliseconds: 300));

    expect(media.recording, RecordingState.stopped);
    expect(api.files, isEmpty);
    await tester.tap(find.byIcon(Icons.send));
    await tester.pump(const Duration(milliseconds: 300));
    expect(api.files, hasLength(1));

    // And no new one can start until the call is over.
    await tester.tap(find.byIcon(Icons.mic));
    await tester.pump(const Duration(milliseconds: 300));
    expect(media.recording, RecordingState.idle);
    expect(find.textContaining('off the call'), findsOneWidget);
  });

  testWidgets('a voice note arrives, then plays', (tester) async {
    await open(tester);
    receive('n', state: 'pending', attachment: {
      'kind': 'voice',
      'name': 'Voice message.m4a',
      'path': '/received/n.m4a',
      'size': 9000,
      'durationMs': 5000,
      'waveform': [0, 128, 255],
    });
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.byIcon(Icons.play_arrow), findsNothing);

    api.source.add(AnvilEvent.fromJson(
        const {'type': 'messageProgress', 'id': 'n', 'done': 1, 'total': 4}));
    expect(controller.messages(bob).single.progress, 0.25);

    api.source.add(AnvilEvent.fromJson(const {
      'type': 'messageDelivery',
      'id': 'n',
      'delivery': {'state': 'delivered'},
    }));
    await tester.pump();
    expect(find.text('0:05'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.pump();
    await fromNative('position', 2000);
    await tester.pump();
    expect(find.byIcon(Icons.pause), findsOneWidget);
    expect(find.text('0:02'), findsOneWidget);

    await fromNative('finished');
    await tester.pump();
    expect(find.byIcon(Icons.play_arrow), findsOneWidget);
  });

  testWidgets('a failed file can be sent again', (tester) async {
    await open(tester);
    receive('f', outbound: true, state: 'undeliverable', attachment: {
      'kind': 'document',
      'name': 'plan.pdf',
      'path': '/tmp/plan.pdf',
      'size': 3400000,
    });
    await tester.pump();
    expect(find.text('plan.pdf'), findsOneWidget);
    expect(find.text('3.4 MB'), findsOneWidget);

    await tester.tap(find.textContaining('Tap to try again'));
    await tester.pump();
    expect(api.files.single.path, '/tmp/plan.pdf');
    expect(controller.messages(bob), isEmpty, reason: 'replaced, not repeated');
  });

  testWidgets('a few emoji on their own are shown large', (tester) async {
    await open(tester);
    final sizes = <String, double>{};
    const bodies = ['😂', '😂 😂', '👍🏽', '🇳🇬', '❤️', '👨‍👩‍👧', 'ok 😂', '123', '😂😂😂😂'];
    for (final (index, body) in bodies.indexed) {
      receive('$index', body: body);
    }
    await tester.pump(const Duration(milliseconds: 300));
    for (final text in tester.widgetList<Text>(find.byType(Text))) {
      final span = text.textSpan;
      if (span is TextSpan && span.children?.first is TextSpan) {
        final body = span.children!.first as TextSpan;
        sizes[body.text!] = body.style!.fontSize!;
      }
    }
    expect(
      [for (final body in bodies) if ((sizes[body] ?? 0) > 20) body],
      bodies.take(6),
    );
  });

  test('a waveform is always the same length and keeps its peaks', () {
    expect(ChatMedia.condense([]), hasLength(ChatMedia.bars));
    expect(ChatMedia.condense([7]), List.filled(ChatMedia.bars, 7));
    final long = List.filled(1000, 1)..[500] = 200;
    expect(ChatMedia.condense(long), hasLength(ChatMedia.bars));
    expect(ChatMedia.condense(long), contains(200));
  });

  test('copies of what was sent do not outlive the chat', () async {
    final folder = await Directory.systemTemp.createTemp('anvil');
    addTearDown(() => folder.delete(recursive: true));
    const id = '0b5f3c1e-8a44-4d2b-9c11-aabbccddeeff';
    for (final name in ['voice-1.m4a', 'image_picker_1.jpg', 'scaled_a.jpg', '$id.jpg', 'keep.txt']) {
      await File('${folder.path}/$name').create();
    }
    await File('${folder.path}/$id/plan.pdf').create(recursive: true);
    await File('${folder.path}/app-Inbox/plan.pdf').create(recursive: true);

    await AnvilApi.deleteSentFiles(folder);

    final left = folder.listSync().map((entry) => entry.path.split('/').last);
    expect(left, ['keep.txt']);
  });

  test('sizes read naturally', () {
    expect(formatFileSize(900), '900 B');
    expect(formatFileSize(12400), '12 KB');
    expect(formatFileSize(25000000), '25 MB');
  });
}
