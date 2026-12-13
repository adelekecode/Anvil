// Gets the user's attention: ringing, notifications, haptics, Dynamic Island.
//
// The split is the same as everywhere else in Anvil. This file decides *what*
// deserves attention; the native side decides *how* to show it, because only it
// knows whether the app is in front, whether notifications are allowed, and
// whether there is a Dynamic Island to use.
//
// There is no push server, so all of this only works while the app is running.
// Once the system suspends Anvil in the background, nothing can wake it.

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../models/anvil_event.dart';
import '../state/anvil_controller.dart';

/// What the app is in the middle of, as the native side needs to show it.
@immutable
class AlertStatus {
  const AlertStatus(
    this.kind, {
    this.title = '',
    this.target = '',
    this.detail = '',
    this.muted = false,
  });

  factory AlertStatus.of(AnvilController controller) {
    final kind = switch (controller.callPhase) {
      CallPhase.incoming => 'ringing',
      CallPhase.outgoing => 'outgoing',
      CallPhase.active => 'call',
      CallPhase.idle => null,
    };
    if (kind != null) {
      return AlertStatus(
        kind,
        title: controller.callPeerName,
        target: controller.callPeerId ?? '',
        muted: controller.muted,
      );
    }
    final room = controller.room;
    if (room != null) {
      return AlertStatus(
        'room',
        title: 'Room ${room.shortId}',
        target: room.roomId,
        detail: room.participants.length > 1
            ? '${room.participants.length} in the room'
            : 'Waiting for others',
      );
    }
    return const AlertStatus('idle');
  }

  /// One of `idle`, `ringing`, `outgoing`, `call`, `room`.
  final String kind;
  final String title;

  /// The peer or room it is about, so a late tap cannot act on the next call.
  final String target;
  final String detail;

  /// Kept in step with the system's own call screen, which has a mute button.
  final bool muted;

  Map<String, String> toMap() => {
        'kind': kind,
        'title': title,
        'target': target,
        'detail': detail,
        'muted': '$muted',
      };

  @override
  bool operator ==(Object other) =>
      other is AlertStatus &&
      other.kind == kind &&
      other.title == title &&
      other.target == target &&
      other.detail == detail &&
      other.muted == muted;

  @override
  int get hashCode => Object.hash(kind, title, target, detail, muted);
}

class Alerts {
  Alerts(this._controller, {required this.onOpenConversation}) {
    _channel.setMethodCallHandler(_onNativeCall);
    _controller.addListener(_onChanged);
    _arrivals = _controller.arrivals.listen(_onMessage);
    _onChanged();
  }

  static const _channel = MethodChannel('dev.anvil/alerts');

  /// Names and messages come from other people's phones, and Live Activities
  /// refuse anything over 4 KB.
  static const _longestPreview = 200;

  final AnvilController _controller;

  /// The user tapped a message alert.
  final void Function(ConversationRef conversation, String title) onOpenConversation;

  late final StreamSubscription<ChatMessage> _arrivals;
  AlertStatus _status = const AlertStatus('idle');
  ConversationRef? _viewing;
  bool _asked = false;

  void dispose() {
    _channel.setMethodCallHandler(null);
    _controller.removeListener(_onChanged);
    unawaited(_arrivals.cancel());
  }

  void _onChanged() {
    // Asked once there is someone to alert, not over the welcome screen.
    if (!_asked && !_controller.needsProfile) {
      _asked = true;
      _send('requestPermission');
    }

    final viewing = _controller.viewing;
    if (viewing != _viewing) {
      _viewing = viewing;
      if (viewing != null) _send('clear', {'key': viewing.key});
    }

    final status = AlertStatus.of(_controller);
    if (status == _status) return;
    final previous = _status;
    _status = status;
    _send('status', status.toMap());
    _feel(previous, status);
  }

  void _feel(AlertStatus previous, AlertStatus status) {
    if (!_inFront || previous.kind == status.kind) return;
    switch (status.kind) {
      case 'call' || 'room':
        HapticFeedback.mediumImpact();
      case 'idle':
        HapticFeedback.heavyImpact();
    }
  }

  void _onMessage(ChatMessage message) {
    final conversation = message.conversation;
    if (_inFront && _controller.viewing == conversation) {
      // They are looking right at it.
      HapticFeedback.lightImpact();
      return;
    }
    final sender = _controller.nameOf(message.from) ?? 'Someone nearby';
    _send('message', {
      'id': message.id,
      'key': conversation.key,
      'title': conversation.isDirect ? sender : '$sender in a room',
      'body': _preview(message.attachment?.summary ?? message.body),
    });
  }

  /// Cut by rune, so an emoji at the limit is not sliced in half.
  static String _preview(String body) => body.runes.length <= _longestPreview
      ? body
      : '${String.fromCharCodes(body.runes.take(_longestPreview))}…';

  bool get _inFront {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == null || state == AppLifecycleState.resumed;
  }

  Future<void> _onNativeCall(MethodCall call) async {
    if (call.method != 'action') return;
    final arguments = (call.arguments as Map).cast<String, dynamic>();
    final target = arguments['target'] as String? ?? '';

    switch (arguments['action']) {
      case 'open':
        _open(target);
      // An alert can outlive the call it was for. Only act on the same one.
      case 'accept' when _status.kind == 'ringing' && _status.target == target:
        _controller.acceptCall();
      case 'decline' when _status.kind == 'ringing' && _status.target == target:
        _controller.declineCall();
      case 'mute' when !_controller.muted:
      case 'unmute' when _controller.muted:
        _controller.toggleMute();
      case 'end' when _status.target == target:
        if (_status.kind == 'room') {
          _controller.leaveRoom();
        } else if (_status.kind == 'call' || _status.kind == 'outgoing') {
          _controller.endCall();
        }
    }
  }

  void _open(String key) {
    final conversation = ConversationRef.fromKey(key);
    if (conversation == null || conversation == _controller.viewing) return;
    // Conversations live in memory only. After a restart there is nothing to
    // open, and the home screen is the honest answer.
    if (_controller.messages(conversation).isEmpty) return;
    final title = conversation.isDirect
        ? _controller.nameOf(conversation.peerId!) ?? 'Unknown'
        : 'Room ${_controller.room?.shortId ?? ''}'.trim();
    onOpenConversation(conversation, title);
  }

  void _send(String method, [Map<String, String>? arguments]) {
    // Alerts are never worth breaking the app over, and some platforms
    // (desktop, tests) have nothing listening.
    _channel
        .invokeMethod<void>(method, arguments)
        .catchError((Object error) => debugPrint('alerts: $error'));
  }
}
