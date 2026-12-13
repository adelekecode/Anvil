import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../models/anvil_event.dart';
import '../services/chat_media.dart';
import '../util/elapsed.dart';
import '../util/file_size.dart';
import 'waveform.dart';

/// One message: text, a voice note, a photo or a file.
///
/// Delivery state is shown honestly. With no server there is nothing to hold a
/// message for an absent peer, so "not delivered" is a real and reasonably
/// common outcome. Showing a hopeful clock icon forever would be a lie, and
/// users would learn not to trust any of the indicators.
class MessageBubble extends StatelessWidget {
  const MessageBubble({
    super.key,
    required this.message,
    this.senderName,
    this.media,
    this.audioInUse = false,
    this.lastInGroup = true,
    this.onRetry,
  });

  final ChatMessage message;
  final String? senderName;

  /// Plays voice notes and opens files.
  final ChatMedia? media;

  /// Whether a call or room has the speaker.
  final bool audioInUse;

  /// Whether the next message is from someone else. Only then does it get a
  /// tail, so a run of messages reads as one.
  final bool lastInGroup;

  final VoidCallback? onRetry;

  static const _tail = 7.0;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final outbound = message.outbound;
    final failed = message.delivery.isFailure;
    final attachment = message.attachment;

    final background = failed
        ? theme.colorScheme.errorContainer
        : outbound
            ? theme.colorScheme.primaryContainer
            : theme.colorScheme.surfaceContainerHighest;
    final foreground = failed
        ? theme.colorScheme.onErrorContainer
        : outbound
            ? theme.colorScheme.onPrimaryContainer
            : theme.colorScheme.onSurface;

    final content = switch (attachment?.kind) {
      null => _TextBody(message: message),
      AttachmentKind.voice => _VoiceBody(
          message: message,
          note: attachment!,
          media: media,
          enabled: !audioInUse,
        ),
      AttachmentKind.image =>
        _ImageBody(message: message, image: attachment!, media: media),
      AttachmentKind.document =>
        _DocumentBody(message: message, file: attachment!, media: media),
    };

    return Align(
      alignment: outbound ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.sizeOf(context).width * 0.8,
        ),
        child: Padding(
          padding: EdgeInsets.fromLTRB(8, 1, 8, lastInGroup ? 7 : 1),
          child: Column(
            crossAxisAlignment:
                outbound ? CrossAxisAlignment.end : CrossAxisAlignment.start,
            children: [
              CustomPaint(
                painter: _BubblePainter(
                  color: background,
                  outbound: outbound,
                  hasTail: lastInGroup,
                ),
                child: Padding(
                  padding: attachment?.kind == AttachmentKind.image
                      ? EdgeInsets.fromLTRB(
                          outbound ? 4 : 4 + _tail, 4, outbound ? 4 + _tail : 4, 4)
                      : EdgeInsets.fromLTRB(outbound ? 12 : 12 + _tail, 8,
                          outbound ? 12 + _tail : 12, 7),
                  child: DefaultTextStyle.merge(
                    style: TextStyle(color: foreground),
                    child: IconTheme.merge(
                      data: IconThemeData(color: foreground),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (!outbound && senderName != null) ...[
                            Text(senderName!,
                                style: theme.textTheme.labelSmall),
                            const SizedBox(height: 2),
                          ],
                          content,
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              if (failed) _Failure(outbound: outbound, onRetry: onRetry),
            ],
          ),
        ),
      ),
    );
  }
}

class _Failure extends StatelessWidget {
  const _Failure({required this.outbound, required this.onRetry});

  final bool outbound;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = !outbound
        ? 'Did not arrive. Ask them to send it again.'
        : onRetry == null
            ? 'Not delivered. They were not reachable.'
            : 'Not delivered. Tap to try again.';
    return InkWell(
      onTap: outbound ? onRetry : null,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.error_outline, size: 14, color: theme.colorScheme.error),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                text,
                style: theme.textTheme.labelSmall
                    ?.copyWith(color: theme.colorScheme.error),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The time, and for our own messages how far they got.
class _Meta extends StatelessWidget {
  const _Meta({required this.message, this.color});

  final ChatMessage message;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final colour = color ??
        DefaultTextStyle.of(context).style.color?.withValues(alpha: 0.65);
    final time = message.time;

    final (icon, label) = switch (message.delivery) {
      MessageDelivery.pending => (Icons.schedule, 'Sending'),
      MessageDelivery.sent => (Icons.check, 'Sent'),
      MessageDelivery.delivered => (Icons.done_all, 'Delivered'),
      MessageDelivery.undeliverable => (Icons.error_outline, 'Not delivered'),
      MessageDelivery.partial => (
          Icons.done_all,
          'Delivered to ${message.deliveredCount} of ${message.totalCount}'
        ),
    };

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (time != null)
          Text(
            TimeOfDay.fromDateTime(time).format(context),
            style: TextStyle(fontSize: 11, color: colour),
          ),
        if (message.outbound) ...[
          const SizedBox(width: 3),
          Icon(icon, size: 14, color: colour, semanticLabel: label),
        ],
      ],
    );
  }
}

class _TextBody extends StatelessWidget {
  const _TextBody({required this.message});

  final ChatMessage message;

  /// One to three emoji and nothing else, counting flags, skin tones and joined
  /// emoji as one.
  static final _emojiOnly = RegExp(
    // The lint does not know these Unicode classes. The tests do.
    // ignore: valid_regexps
    r'^(?:(?:\p{Extended_Pictographic}|\p{Regional_Indicator}{2})(?:\uFE0F|\p{Emoji_Modifier}|\u200D\p{Extended_Pictographic})*\s*){1,3}$',
    unicode: true,
  );

  @override
  Widget build(BuildContext context) {
    final meta = _Meta(message: message);
    final big = _emojiOnly.hasMatch(message.body);

    // The text ends with an invisible copy of the time, so the last line
    // leaves room for the real one, and wraps if there is none.
    return Stack(
      children: [
        Text.rich(
          TextSpan(children: [
            TextSpan(
              text: message.body,
              style: TextStyle(fontSize: big ? 36 : 16, height: big ? 1.2 : 1.3),
            ),
            WidgetSpan(
              alignment: PlaceholderAlignment.bottom,
              child: ExcludeSemantics(
                child: Opacity(
                  opacity: 0,
                  child: Padding(
                    padding: const EdgeInsets.only(left: 10),
                    child: meta,
                  ),
                ),
              ),
            ),
          ]),
        ),
        Positioned(right: 0, bottom: 0, child: meta),
      ],
    );
  }
}

/// Shown over an attachment that is still on its way.
class _Progress extends StatelessWidget {
  const _Progress({required this.message});

  final ChatMessage message;

  @override
  Widget build(BuildContext context) => CircularProgressIndicator(
        // Spins until there is something to measure.
        value: message.progress > 0 ? message.progress : null,
        strokeWidth: 2.5,
        color: IconTheme.of(context).color,
      );
}

bool _arriving(ChatMessage message) =>
    message.delivery == MessageDelivery.pending;

/// Whether the whole file is on this device.
bool _isHere(ChatMessage message) =>
    message.outbound || message.delivery == MessageDelivery.delivered;

Future<void> _open(
    BuildContext context, ChatMedia? media, Attachment file) async {
  final messenger = ScaffoldMessenger.of(context);
  if (await media?.open(file) ?? false) return;
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(
        const SnackBar(content: Text('Nothing on this phone can open that')));
}

class _VoiceBody extends StatelessWidget {
  const _VoiceBody({
    required this.message,
    required this.note,
    required this.media,
    required this.enabled,
  });

  final ChatMessage message;
  final Attachment note;
  final ChatMedia? media;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final colour = DefaultTextStyle.of(context).style.color!;
    final media = this.media;
    final ready = media != null && enabled && _isHere(message);

    Widget body(BuildContext context) {
      final playing = media?.isPlaying(note) ?? false;
      final position = media?.positionIn(note) ?? Duration.zero;
      final length = note.duration.inMilliseconds;
      final progress =
          length == 0 ? 0.0 : (position.inMilliseconds / length).clamp(0.0, 1.0);

      void seek(BuildContext context, Offset at) {
        final width = context.size?.width ?? 0;
        if (!ready || width <= 0) return;
        unawaited(media.seek(note, note.duration * (at.dx / width).clamp(0.0, 1.0)));
      }

      return SizedBox(
        width: 250,
        child: Row(
          children: [
            SizedBox.square(
              dimension: 44,
              child: _arriving(message)
                  ? Padding(
                      padding: const EdgeInsets.all(8),
                      child: _Progress(message: message),
                    )
                  : IconButton(
                      iconSize: 32,
                      padding: EdgeInsets.zero,
                      color: colour,
                      disabledColor: colour.withValues(alpha: 0.4),
                      icon: Icon(playing ? Icons.pause : Icons.play_arrow),
                      tooltip: playing ? 'Pause' : 'Play voice message',
                      onPressed:
                          ready ? () => unawaited(media.toggle(note)) : null,
                    ),
            ),
            const SizedBox(width: 4),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Builder(
                    builder: (context) => GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTapUp: (tap) => seek(context, tap.localPosition),
                      onHorizontalDragUpdate: (drag) =>
                          seek(context, drag.localPosition),
                      child: SizedBox(
                        height: 30,
                        child: Waveform(
                          levels: note.waveform,
                          progress: progress,
                          played: colour,
                          unplayed: colour.withValues(alpha: 0.35),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 2),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        formatElapsed(
                            position > Duration.zero ? position : note.duration),
                        style: TextStyle(
                          fontSize: 11,
                          color: colour.withValues(alpha: 0.65),
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                      _Meta(message: message),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    return media == null
        ? body(context)
        : ListenableBuilder(
            listenable: media,
            builder: (context, _) => body(context),
          );
  }
}

class _ImageBody extends StatelessWidget {
  const _ImageBody({
    required this.message,
    required this.image,
    required this.media,
  });

  final ChatMessage message;
  final Attachment image;
  final ChatMedia? media;

  /// One size for all, so nothing jumps when a photo finishes loading.
  static const _size = Size(240, 280);

  @override
  Widget build(BuildContext context) {
    final here = _isHere(message);
    const blank = Center(child: Icon(Icons.image_outlined, size: 40));

    return Semantics(
      button: here,
      label: 'Photo',
      child: GestureDetector(
        onTap: here ? () => unawaited(_open(context, media, image)) : null,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(14),
          child: SizedBox.fromSize(
            size: _size,
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (here)
                  Image.file(
                    File(image.path),
                    fit: BoxFit.cover,
                    // Decoded at about the size shown: a photo at full size
                    // takes tens of megabytes.
                    cacheWidth: 720,
                    errorBuilder: (_, __, ___) => blank,
                  )
                else
                  blank,
                if (_arriving(message)) ...[
                  const ColoredBox(color: Colors.black38),
                  Center(
                    child: IconTheme.merge(
                      data: const IconThemeData(color: Colors.white),
                      child: _Progress(message: message),
                    ),
                  ),
                ],
                Positioned(
                  right: 6,
                  bottom: 6,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: Colors.black45,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Padding(
                      padding:
                          const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                      child: _Meta(message: message, color: Colors.white),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DocumentBody extends StatelessWidget {
  const _DocumentBody({
    required this.message,
    required this.file,
    required this.media,
  });

  final ChatMessage message;
  final Attachment file;
  final ChatMedia? media;

  @override
  Widget build(BuildContext context) {
    final here = _isHere(message);
    final faded =
        DefaultTextStyle.of(context).style.color?.withValues(alpha: 0.65);

    return InkWell(
      onTap: here ? () => unawaited(_open(context, media, file)) : null,
      child: SizedBox(
        width: 250,
        child: Row(
          children: [
            SizedBox.square(
              dimension: 40,
              child: _arriving(message)
                  ? Padding(
                      padding: const EdgeInsets.all(6),
                      child: _Progress(message: message),
                    )
                  : const Icon(Icons.insert_drive_file_outlined, size: 32),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(file.name, maxLines: 2, overflow: TextOverflow.ellipsis),
                  const SizedBox(height: 3),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        formatFileSize(file.size),
                        style: TextStyle(fontSize: 11, color: faded),
                      ),
                      _Meta(message: message),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BubblePainter extends CustomPainter {
  const _BubblePainter({
    required this.color,
    required this.outbound,
    required this.hasTail,
  });

  final Color color;
  final bool outbound;
  final bool hasTail;

  @override
  void paint(Canvas canvas, Size size) {
    const tail = MessageBubble._tail;
    final (width, height) = (size.width, size.height);
    final path = Path()
      ..addRRect(RRect.fromLTRBR(
          0, 0, width - tail, height, const Radius.circular(18)));
    if (hasTail) {
      // A small hook curling out of the bottom corner.
      path.addPath(
        Path()
          ..moveTo(width - tail - 1, height - 20)
          ..quadraticBezierTo(width - tail, height - 5, width, height)
          ..quadraticBezierTo(
              width - tail - 6, height + 1, width - tail - 12, height - 5)
          ..close(),
        Offset.zero,
      );
    }
    if (!outbound) {
      // The same shape, seen in a mirror.
      canvas
        ..translate(width, 0)
        ..scale(-1, 1);
    }
    canvas.drawPath(path, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_BubblePainter old) =>
      old.color != color || old.outbound != outbound || old.hasTail != hasTail;
}
