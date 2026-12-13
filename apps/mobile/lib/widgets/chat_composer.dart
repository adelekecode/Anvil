import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';

import '../models/anvil_event.dart';
import '../services/chat_media.dart';
import '../util/elapsed.dart';
import '../util/photo_privacy.dart';
import 'waveform.dart';

/// The bar at the bottom of a chat.
///
/// The button on the right is a microphone until there is something to send.
/// Holding it records for as long as it is held; tapping it records hands-free.
class ChatComposer extends StatefulWidget {
  const ChatComposer({
    super.key,
    required this.media,
    required this.onText,
    this.onFile,
    this.audioInUse = _never,
  });

  final ChatMedia media;
  final ValueChanged<String> onText;

  /// Null where only text can be sent.
  final ValueChanged<Attachment>? onFile;

  /// Whether a call or room has the microphone.
  final bool Function() audioInUse;

  static bool _never() => false;

  @override
  State<ChatComposer> createState() => _ChatComposerState();
}

class _ChatComposerState extends State<ChatComposer> {
  /// The core refuses anything larger.
  static const _largestFile = 100 * 1024 * 1024;

  /// How far left to slide while holding to throw the recording away.
  static const _cancelDistance = 100.0;

  final _input = TextEditingController();
  late final StreamSubscription<RecordingProblem> _problems;

  bool _holding = false;
  double _slide = 0;
  Future<void>? _starting;

  ChatMedia get _media => widget.media;
  bool get _hasText => _input.text.trim().isNotEmpty;
  bool get _recording => _media.recording != RecordingState.idle;
  bool get _canRecord => widget.onFile != null;

  @override
  void initState() {
    super.initState();
    _problems = _media.problems.stream.listen((problem) => _say(problem.message));
  }

  @override
  void dispose() {
    unawaited(_problems.cancel());
    _input.dispose();
    super.dispose();
  }

  void _say(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          behavior: SnackBarBehavior.floating,
          // Above the bar, which is often what it is about.
          margin: EdgeInsets.fromLTRB(16, 0, 16, context.size?.height ?? 0),
        ),
      );
  }

  // --- sending ----------------------------------------------------------

  void _sendText() {
    if (!_hasText) return;
    unawaited(HapticFeedback.lightImpact());
    widget.onText(_input.text.trim());
    _input.clear();
  }

  Future<void> _sendRecording({bool held = false}) async {
    final note = await _media.finishRecording();
    if (note != null) {
      unawaited(HapticFeedback.lightImpact());
      widget.onFile?.call(note);
    } else if (held) {
      _say('Hold to record, release to send. Or tap once to record hands-free.');
    }
  }

  Future<void> _sendFiles(List<XFile> files, AttachmentKind kind) async {
    for (final picked in files) {
      final file = kind == AttachmentKind.image
          ? XFile((await photoWithoutDetails(picked.path)).path)
          : picked;
      final size = await File(file.path).length();
      if (size > _largestFile) {
        _say('${file.name} is too big. Files can be up to 100 MB.');
        continue;
      }
      widget.onFile?.call(
        Attachment(kind: kind, name: file.name, path: file.path, size: size),
      );
    }
  }

  Future<void> _pick(
    Future<List<XFile>> Function() pick,
    AttachmentKind kind, {
    required String problem,
  }) async {
    try {
      await _sendFiles(await pick(), kind);
    } on Exception catch (error) {
      debugPrint('attach: $error');
      _say(
        error is PlatformException && error.code == 'camera_access_denied'
            ? 'To take photos, allow Anvil to use the camera in Settings'
            : problem,
      );
    }
  }

  // Resized and re-saved as JPEG, which every phone can show.
  static const _quality = 85;
  static const _longestSide = 2048.0;

  Future<void> _pickPhotos() => _pick(
        () => ImagePicker().pickMultiImage(
          imageQuality: _quality,
          maxWidth: _longestSide,
          maxHeight: _longestSide,
          limit: 10,
          requestFullMetadata: false,
        ),
        AttachmentKind.image,
        problem: 'Could not open your photos',
      );

  Future<void> _takePhoto() => _pick(
        () async {
          final photo = await ImagePicker().pickImage(
            source: ImageSource.camera,
            imageQuality: _quality,
            maxWidth: _longestSide,
            maxHeight: _longestSide,
            requestFullMetadata: false,
          );
          return [if (photo != null) photo];
        },
        AttachmentKind.image,
        problem: 'Could not open the camera',
      );

  Future<void> _pickFiles() => _pick(
        openFiles,
        AttachmentKind.document,
        problem: 'Could not open that file',
      );

  Future<void> _attach() async {
    FocusScope.of(context).unfocus();
    final pick = await showModalBottomSheet<Future<void> Function()>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('Photos'),
              onTap: () => Navigator.pop(context, _pickPhotos),
            ),
            ListTile(
              leading: const Icon(Icons.insert_drive_file_outlined),
              title: const Text('File'),
              onTap: () => Navigator.pop(context, _pickFiles),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    await pick?.call();
  }

  // --- the button on the right ------------------------------------------

  Future<void> _record() {
    if (widget.audioInUse()) {
      _say('You can record a voice message once you are off the call');
      return Future.value();
    }
    unawaited(HapticFeedback.mediumImpact());
    return _starting = _media.startRecording();
  }

  void _onTap() {
    if (_recording) {
      unawaited(_sendRecording());
    } else if (_hasText || !_canRecord) {
      _sendText();
    } else {
      unawaited(_record());
    }
  }

  void _onHold() {
    if (_recording || _hasText || !_canRecord) return;
    setState(() {
      _holding = true;
      _slide = 0;
    });
    unawaited(_record());
  }

  void _onSlide(double distance) {
    if (!_holding) return;
    setState(() => _slide = distance.clamp(-_cancelDistance, 0));
    if (_slide <= -_cancelDistance) _endHold(send: false);
  }

  Future<void> _endHold({required bool send}) async {
    if (!_holding) return;
    setState(() {
      _holding = false;
      _slide = 0;
    });
    // Let go before the microphone had opened.
    await _starting;
    if (!_recording) return;
    if (send) {
      await _sendRecording(held: true);
    } else {
      unawaited(HapticFeedback.heavyImpact());
      await _media.discardRecording();
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(4, 6, 8, 6),
        child: ListenableBuilder(
          listenable: Listenable.merge([_input, _media]),
          builder: (context, _) => Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Expanded(
                child: _recording
                    ? _RecordingBar(
                        media: _media,
                        holding: _holding,
                        slide: _slide,
                        onDiscard: () => unawaited(_media.discardRecording()),
                      )
                    : _inputs(context),
              ),
              const SizedBox(width: 4),
              _button(context),
            ],
          ),
        ),
      ),
    );
  }

  Widget _inputs(BuildContext context) {
    final colours = Theme.of(context).colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        if (_canRecord)
          IconButton(
            icon: const Icon(Icons.add, size: 28),
            tooltip: 'Attach',
            onPressed: _attach,
          )
        else
          const SizedBox(width: 8),
        Expanded(
          child: TextField(
            controller: _input,
            minLines: 1,
            maxLines: 5,
            textInputAction: TextInputAction.send,
            textCapitalization: TextCapitalization.sentences,
            decoration: InputDecoration(
              hintText: 'Message',
              filled: true,
              fillColor: colours.surfaceContainerHigh,
              isDense: true,
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(24),
                borderSide: BorderSide.none,
              ),
            ),
            // Not onSubmitted alone, which would also close the keyboard.
            onEditingComplete: _sendText,
          ),
        ),
        if (_canRecord && !_hasText)
          IconButton(
            icon: const Icon(Icons.photo_camera_outlined),
            tooltip: 'Take a photo',
            onPressed: _takePhoto,
          ),
      ],
    );
  }

  /// One widget throughout, so a finger holding it is never let go of.
  Widget _button(BuildContext context) {
    final colours = Theme.of(context).colorScheme;
    final sends = !_canRecord || _hasText || (_recording && !_holding);

    return Semantics(
      button: true,
      label: sends ? 'Send' : 'Record a voice message',
      child: RawGestureDetector(
        behavior: HitTestBehavior.opaque,
        gestures: {
          TapGestureRecognizer:
              GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
            TapGestureRecognizer.new,
            (tap) => tap.onTap = _onTap,
          ),
          LongPressGestureRecognizer:
              GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
            () => LongPressGestureRecognizer(
              duration: const Duration(milliseconds: 250),
            ),
            (hold) => hold
              ..onLongPressStart = ((_) => _onHold())
              ..onLongPressMoveUpdate =
                  ((move) => _onSlide(move.localOffsetFromOrigin.dx))
              ..onLongPressEnd = ((_) => unawaited(_endHold(send: true)))
              ..onLongPressCancel = (() => unawaited(_endHold(send: false))),
          ),
        },
        child: AnimatedScale(
          scale: _holding ? 1.35 : 1,
          duration: const Duration(milliseconds: 120),
          child: CircleAvatar(
            radius: 23,
            backgroundColor: colours.primary,
            foregroundColor: colours.onPrimary,
            child: Icon(sends ? Icons.send : Icons.mic, size: 22),
          ),
        ),
      ),
    );
  }
}

class _RecordingBar extends StatelessWidget {
  const _RecordingBar({
    required this.media,
    required this.holding,
    required this.slide,
    required this.onDiscard,
  });

  final ChatMedia media;
  final bool holding;
  final double slide;
  final VoidCallback onDiscard;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final live = media.recording == RecordingState.recording;

    return SizedBox(
      height: 46,
      child: Row(
        children: [
          if (holding)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: Icon(Icons.mic, size: 20, color: theme.colorScheme.error),
            )
          else
            IconButton(
              icon: const Icon(Icons.delete_outline),
              tooltip: 'Delete recording',
              onPressed: onDiscard,
            ),
          Text(
            formatElapsed(media.elapsed),
            style: theme.textTheme.bodyLarge?.copyWith(
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: holding
                ? Transform.translate(
                    offset: Offset(slide, 0),
                    child: Text(
                      '‹  Slide to cancel',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  )
                : LiveWaveform(
                    levels: media.levels,
                    color: live
                        ? theme.colorScheme.primary
                        : theme.colorScheme.onSurfaceVariant,
                  ),
          ),
          const SizedBox(width: 8),
        ],
      ),
    );
  }
}
