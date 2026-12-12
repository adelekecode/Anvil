import 'dart:async';

import 'package:flutter/material.dart';

import '../util/elapsed.dart';

/// How long a call has lasted, counting up.
class CallTimer extends StatefulWidget {
  const CallTimer({super.key, required this.elapsed, this.style});

  /// Read on every tick, so the time shown never drifts from the real one.
  final Duration? Function() elapsed;
  final TextStyle? style;

  @override
  State<CallTimer> createState() => _CallTimerState();
}

class _CallTimerState extends State<CallTimer> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _scheduleTick();
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  /// Wakes as the next second begins. A plain one-second timer slips a little
  /// each time and eventually skips a number.
  void _scheduleTick() {
    final into = (widget.elapsed() ?? Duration.zero).inMilliseconds % 1000;
    _tick = Timer(Duration(milliseconds: 1000 - into), () {
      setState(_scheduleTick);
    });
  }

  @override
  Widget build(BuildContext context) {
    final elapsed = widget.elapsed() ?? Duration.zero;
    return Text(
      formatElapsed(elapsed),
      semanticsLabel: 'Call time ${formatElapsed(elapsed)}',
      style: (widget.style ?? const TextStyle())
          // Digits of one width, so the text does not wobble as it counts.
          .copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
    );
  }
}
