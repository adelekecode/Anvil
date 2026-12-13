// Chat, direct or in a room.
//
// One screen for both, because they are the same thing at different scopes: the
// same peer session, the same encryption, the same reliable-stream delivery.
// Room chat differs only in that it fans out through the relay and can be
// delivered to some members and not others.
//
// The note at the top of an empty conversation is doing deliberate work. Anvil
// has no server to hold a message for someone who is not around, and users have
// no reason to expect that from a messaging app. Saying it once, plainly, up
// front is kinder than letting them discover it from a message that never
// arrives.

import 'dart:async';

import 'package:flutter/material.dart';

import '../models/anvil_event.dart';
import '../services/chat_media.dart';
import '../state/anvil_controller.dart';
import '../widgets/chat_composer.dart';
import '../widgets/message_bubble.dart';

class ChatScreen extends StatefulWidget {
  const ChatScreen({
    super.key,
    required this.controller,
    required this.conversation,
    required this.title,
  });

  final AnvilController controller;
  final ConversationRef conversation;
  final String title;

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final _scroll = ScrollController();
  final _media = ChatMedia.instance;
  late final AppLifecycleListener _lifecycle;
  late int _shown = _messages.length;

  List<ChatMessage> get _messages =>
      widget.controller.messages(widget.conversation);

  @override
  void initState() {
    super.initState();
    // After the frame: this tells listeners, and they may be mid-build.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.controller.startViewing(widget.conversation);
    });
    widget.controller.addListener(_onChanged);
    // A recording must not carry on unseen. It waits to be sent or deleted.
    _lifecycle = AppLifecycleListener(
      onHide: () => unawaited(_media.stopRecording()),
    );
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onChanged);
    widget.controller.stopViewing(widget.conversation);
    _lifecycle.dispose();
    unawaited(_media.discardRecording());
    unawaited(_media.pause());
    _scroll.dispose();
    super.dispose();
  }

  void _onChanged() {
    widget.controller.markRead(widget.conversation);
    if (widget.controller.usingAudio) unawaited(_media.yieldAudio());
    // Only for something new. Progress and ticks must not pull the user away
    // from what they have scrolled back to read.
    final count = _messages.length;
    if (count > _shown) _scrollToEnd();
    _shown = count;
  }

  void _scrollToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;
      _scroll.animateTo(
        _scroll.position.maxScrollExtent,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOut,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final messages = _messages;
        final peerId = widget.conversation.peerId;

        return Scaffold(
          appBar: AppBar(
            title: Text(widget.title),
          ),
          body: Column(
            children: [
              Expanded(
                child: messages.isEmpty
                    ? _EmptyConversation(isDirect: widget.conversation.isDirect)
                    : ListView.builder(
                        controller: _scroll,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        itemCount: messages.length,
                        itemBuilder: (context, index) {
                          final message = messages[index];
                          final next = index + 1 < messages.length
                              ? messages[index + 1]
                              : null;
                          return MessageBubble(
                            key: ValueKey(message.id),
                            message: message,
                            media: _media,
                            audioInUse: widget.controller.usingAudio,
                            lastInGroup: next?.from != message.from,
                            onRetry: widget.conversation.isDirect
                                ? () => widget.controller.resend(message)
                                : null,
                            senderName: widget.conversation.isDirect
                                ? null
                                : _nameFor(message.from),
                          );
                        },
                      ),
              ),
              ChatComposer(
                media: _media,
                audioInUse: () => widget.controller.usingAudio,
                onText: (body) =>
                    widget.controller.sendMessage(widget.conversation, body),
                onFile: peerId == null
                    ? null
                    : (file) => widget.controller.sendFile(peerId, file),
              ),
            ],
          ),
        );
      },
    );
  }

  String? _nameFor(String peerId) =>
      widget.controller.nameOf(peerId);
}

class _EmptyConversation extends StatelessWidget {
  const _EmptyConversation({required this.isDirect});

  final bool isDirect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.lock_outline,
                size: 32, color: theme.colorScheme.onSurfaceVariant),
            const SizedBox(height: 12),
            Text(
              'Messages are end-to-end encrypted',
              style: theme.textTheme.titleSmall,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            Text(
              isDirect
                  ? 'They go straight to the other device. If that person is not '
                      'nearby, the message will not be delivered — there is no '
                      'server holding it for later.'
                  : 'They go to everyone currently in the room. Anyone not '
                      'connected right now will not receive them.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}
