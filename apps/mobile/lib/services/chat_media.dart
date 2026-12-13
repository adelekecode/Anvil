// Voice notes, and opening the files people send.
//
// The native side does the recording and playing. This keeps track of what is
// happening so the composer and every bubble agree on it: there is one
// microphone and one speaker, so only ever one recording or one note playing.

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../models/anvil_event.dart';

enum RecordingState {
  idle,
  recording,

  /// Stopped by something else, such as a call coming in. Nothing is sent
  /// until the user says so, and nothing they said is lost.
  stopped,
}

/// Why a recording did not start, if it did not.
enum RecordingProblem {
  denied('Allow the microphone for Anvil in Settings to record voice messages'),
  failed('Could not start recording');

  const RecordingProblem(this.message);
  final String message;
}

class ChatMedia extends ChangeNotifier {
  ChatMedia() {
    _channel.setMethodCallHandler(_onNativeCall);
  }

  static final instance = ChatMedia();
  static const _channel = MethodChannel('dev.anvil/media');

  /// Anything shorter is a slip of the finger.
  static const shortest = Duration(seconds: 1);

  /// Bars in a sent waveform. The core keeps at most 64.
  static const bars = 48;

  RecordingState _recording = RecordingState.idle;
  final _clock = Stopwatch();
  final List<int> _levels = [];
  Attachment? _draft;
  bool _starting = false;
  Future<void>? _stopping;

  String? _playing;
  bool _isPlaying = false;
  Duration _position = Duration.zero;

  /// Set when microphone access is refused, for the composer to explain.
  final problems = StreamController<RecordingProblem>.broadcast();

  // --- recording --------------------------------------------------------

  RecordingState get recording => _recording;
  Duration get elapsed => _draft?.duration ?? _clock.elapsed;

  /// Loudness so far, 0 to 255, ten a second.
  List<int> get levels => _levels;

  Future<void> startRecording() async {
    if (_starting || _recording != RecordingState.idle) return;
    _starting = true;
    try {
      _isPlaying = false;
      final outcome = await _channel.invokeMethod<String>('startRecording');
      switch (outcome) {
        case 'recording':
          _levels.clear();
          _clock
            ..reset()
            ..start();
          _recording = RecordingState.recording;
        case 'denied':
          problems.add(RecordingProblem.denied);
        case 'asked':
          break;
        default:
          problems.add(RecordingProblem.failed);
      }
    } on PlatformException {
      problems.add(RecordingProblem.failed);
    } finally {
      _starting = false;
    }
    notifyListeners();
  }

  /// Stop, and hand over the voice note. Null if it was too short to mean.
  Future<Attachment?> finishRecording() async {
    await stopRecording();
    final note = _draft;
    _clear();
    if (note != null && note.duration < shortest) {
      _delete(note);
      return null;
    }
    return note;
  }

  Future<void> discardRecording() async {
    await stopRecording();
    final note = _draft;
    _clear();
    if (note != null) _delete(note);
  }

  /// Stop, but keep it for the user to send or delete.
  ///
  /// A call coming in and the user pressing send can both ask at once. The
  /// second waits for the first rather than finding nothing there yet.
  Future<void> stopRecording() =>
      _stopping ??= _stop().whenComplete(() => _stopping = null);

  Future<void> _stop() async {
    if (_recording != RecordingState.recording) return;
    _recording = RecordingState.stopped;
    _clock.stop();
    final made =
        await _channel.invokeMapMethod<String, dynamic>('stopRecording');
    if (made == null) {
      _clear();
      return;
    }
    _draft = Attachment(
      kind: AttachmentKind.voice,
      name: 'Voice message.m4a',
      path: made['path'] as String,
      duration: Duration(milliseconds: made['durationMs'] as int),
      waveform: condense(_levels),
    );
    notifyListeners();
  }

  void _clear() {
    _recording = RecordingState.idle;
    _draft = null;
    _levels.clear();
    _clock
      ..stop()
      ..reset();
    notifyListeners();
  }

  static void _delete(Attachment note) {
    File(note.path).delete().then((_) {}, onError: (_) {});
  }

  /// Any number of levels as exactly [bars] of them, keeping the peaks.
  static List<int> condense(List<int> levels) {
    if (levels.isEmpty) return List.filled(bars, 0);
    return List.generate(bars, (bar) {
      final from = bar * levels.length ~/ bars;
      final to = math.max(from + 1, (bar + 1) * levels.length ~/ bars);
      return levels.sublist(from, to).reduce(math.max);
    });
  }

  // --- playback ---------------------------------------------------------

  bool isPlaying(Attachment note) => _isPlaying && _playing == note.path;

  Duration positionIn(Attachment note) =>
      _playing == note.path ? _position : Duration.zero;

  Future<void> toggle(Attachment note) =>
      isPlaying(note) ? pause() : _play(note, positionIn(note));

  /// Jump to a point, and carry on as before.
  Future<void> seek(Attachment note, Duration position) async {
    if (isPlaying(note)) return _play(note, position);
    await pause();
    _playing = note.path;
    _position = position;
    notifyListeners();
  }

  Future<void> _play(Attachment note, Duration from) async {
    if (_recording == RecordingState.recording) return;
    final started = await _channel.invokeMethod<bool>('play', {
      'path': note.path,
      'positionMs': from.inMilliseconds,
    });
    _playing = note.path;
    _position = from;
    _isPlaying = started ?? false;
    notifyListeners();
  }

  Future<void> pause() async {
    if (!_isPlaying) return;
    _isPlaying = false;
    notifyListeners();
    await _channel.invokeMethod<void>('pause');
  }

  // --- everything else --------------------------------------------------

  /// Something else needs the microphone or speaker.
  Future<void> yieldAudio() async {
    await stopRecording();
    await pause();
  }

  /// Show a file in the system's viewer. False if nothing can open it.
  Future<bool> open(Attachment file) async =>
      await _channel.invokeMethod<bool>(
          'open', {'path': file.path, 'name': file.name}) ??
      false;

  Future<void> _onNativeCall(MethodCall call) async {
    switch (call.method) {
      case 'level' when _recording == RecordingState.recording:
        _levels.add(loudness((call.arguments as num).toDouble()));
      case 'position' when _isPlaying:
        _position = Duration(milliseconds: call.arguments as int);
      case 'finished':
        _isPlaying = false;
        _position = Duration.zero;
      case 'interrupted':
        await yieldAudio();
      case 'denied':
        problems.add(RecordingProblem.denied);
      default:
        return;
    }
    notifyListeners();
  }

  /// Decibels below full volume, as a bar height. Speech sits between a
  /// whisper at about -50 and 0.
  static int loudness(double decibels) =>
      ((decibels + 50) / 50 * 255).clamp(0, 255).round();
}
