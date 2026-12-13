/// A file size in words: 900 B, 12 KB, 3.4 MB.
String formatFileSize(int bytes) {
  if (bytes < 1000) return '$bytes B';
  if (bytes < 1000 * 1000) return '${(bytes / 1000).round()} KB';
  final megabytes = bytes / (1000 * 1000);
  return '${megabytes.toStringAsFixed(megabytes < 10 ? 1 : 0)} MB';
}
