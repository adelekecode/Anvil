import 'dart:math' as math;

import 'package:flutter/material.dart';

/// A voice note drawn as bars, filled up to [progress].
class Waveform extends StatelessWidget {
  const Waveform({
    super.key,
    required this.levels,
    required this.progress,
    required this.played,
    required this.unplayed,
  });

  /// 0 to 255.
  final List<int> levels;

  /// 0 to 1.
  final double progress;
  final Color played;
  final Color unplayed;

  @override
  Widget build(BuildContext context) => CustomPaint(
        size: Size.infinite,
        painter: _BarPainter(
          levels: levels.isEmpty ? List.filled(32, 0) : levels,
          progress: progress,
          played: played,
          unplayed: unplayed,
        ),
      );
}

/// The most recent few seconds of a recording, newest on the right.
class LiveWaveform extends StatelessWidget {
  const LiveWaveform({super.key, required this.levels, required this.color});

  final List<int> levels;
  final Color color;

  static const _spacing = 5.0;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, box) {
          final count = math.max(1, box.maxWidth ~/ _spacing);
          final recent = levels.length > count
              ? levels.sublist(levels.length - count)
              : [...List.filled(count - levels.length, 0), ...levels];
          return Waveform(
            levels: recent,
            progress: 1,
            played: color,
            unplayed: color,
          );
        },
      );
}

class _BarPainter extends CustomPainter {
  _BarPainter({
    required this.levels,
    required this.progress,
    required this.played,
    required this.unplayed,
  });

  final List<int> levels;
  final double progress;
  final Color played;
  final Color unplayed;

  @override
  void paint(Canvas canvas, Size size) {
    final slot = size.width / levels.length;
    final paint = Paint()
      ..strokeWidth = math.max(1.5, slot * 0.55)
      ..strokeCap = StrokeCap.round;
    final middle = size.height / 2;

    for (final (index, level) in levels.indexed) {
      final x = slot * (index + 0.5);
      // Silence still shows as a dot.
      final reach = level / 255 * (middle - 2) * 0.9 + 0.5;
      paint.color = (index + 0.5) / levels.length <= progress ? played : unplayed;
      canvas.drawLine(
        Offset(x, middle - reach),
        Offset(x, middle + reach),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_BarPainter old) =>
      old.progress != progress ||
      !identical(old.levels, levels) ||
      old.played != played ||
      old.unplayed != unplayed;
}
