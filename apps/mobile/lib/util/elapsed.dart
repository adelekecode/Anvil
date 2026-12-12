/// A running time the way phones show one: 0:05, 12:40, 1:02:09.
String formatElapsed(Duration elapsed) {
  String two(int n) => n.toString().padLeft(2, '0');

  final minutes = elapsed.inMinutes.remainder(60);
  final seconds = two(elapsed.inSeconds.remainder(60));
  return elapsed.inHours > 0
      ? '${elapsed.inHours}:${two(minutes)}:$seconds'
      : '$minutes:$seconds';
}
