import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

/// A copy of the photo at [path] without what the camera noted alongside it.
///
/// Phones write the exact place a photo was taken into the file. Nobody means
/// to send that with a picture, so only the picture goes.
Future<File> photoWithoutDetails(String path) async {
  final bytes = await File(path).readAsBytes();
  // Animated, and never carries a place.
  if (_startsWith(bytes, const [0x47, 0x49, 0x46, 0x38])) return File(path);

  final jpeg = jpegWithoutDetails(bytes);
  final dot = path.lastIndexOf('.');
  final name = dot > path.lastIndexOf('/') ? path.substring(0, dot) : path;
  return jpeg != null
      ? File('$name-photo.jpg').writeAsBytes(jpeg)
      : File('$name-photo.png').writeAsBytes(await _redrawn(bytes));
}

/// Any other format is drawn again, which leaves only the picture.
Future<Uint8List> _redrawn(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  final image = (await codec.getNextFrame()).image;
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  codec.dispose();
  return png!.buffer.asUint8List();
}

/// [bytes] with only what is needed to show the picture, or null if they are
/// not a JPEG this understands.
///
/// Keeps which way up it goes, without which some photos would lie sideways.
Uint8List? jpegWithoutDetails(Uint8List bytes) {
  if (!_startsWith(bytes, const [0xff, 0xd8])) return null;
  final data = ByteData.sublistView(bytes);
  final kept = BytesBuilder(copy: false);
  var turn = 1;
  var at = 2;

  while (at + 4 <= bytes.length) {
    if (bytes[at] != 0xff) return null;
    final marker = bytes[at + 1];
    if (marker == 0xff) {
      at++; // Padding.
      continue;
    }
    if (marker == 0xd9) break;
    final end = at + 2 + data.getUint16(at + 2);
    if (end < at + 4 || end > bytes.length) return null;
    final body = Uint8List.sublistView(bytes, at + 4, end);

    if (marker == 0xe1 && _startsWith(body, _exif)) turn = _orientation(body);
    if (_needed(marker, body)) kept.add(Uint8List.sublistView(bytes, at, end));
    at = end;

    if (marker == 0xda) {
      // The picture itself runs until a marker that is not part of it.
      final start = at;
      while (at + 1 < bytes.length &&
          (bytes[at] != 0xff ||
              bytes[at + 1] == 0x00 ||
              (bytes[at + 1] >= 0xd0 && bytes[at + 1] <= 0xd7))) {
        at++;
      }
      kept.add(Uint8List.sublistView(bytes, start, at));
    }
  }
  if (kept.isEmpty) return null;

  // Whatever follows the end marker, such as a second copy, is left behind.
  return (BytesBuilder()
        ..add(const [0xff, 0xd8])
        ..add(turn == 1 ? const [] : _turned(turn))
        ..add(kept.takeBytes())
        ..add(const [0xff, 0xd9]))
      .takeBytes();
}

const _exif = [0x45, 0x78, 0x69, 0x66, 0, 0];

bool _needed(int marker, Uint8List body) => switch (marker) {
      // Basic header, and how Adobe software encoded the colours.
      0xe0 || 0xee => true,
      // The colour profile shares its marker with extra pictures.
      0xe2 => _startsWith(body, 'ICC_PROFILE'.codeUnits),
      // Everything else applications add, and comments.
      >= 0xe1 && <= 0xef || 0xfe => false,
      _ => true,
    };

int _orientation(Uint8List exif) {
  final tiff = ByteData.sublistView(exif, _exif.length);
  if (tiff.lengthInBytes < 8) return 1;
  final endian = tiff.getUint8(0) == 0x49 ? Endian.little : Endian.big;
  final directory = tiff.getUint32(4, endian);
  if (directory + 2 > tiff.lengthInBytes) return 1;
  final count = tiff.getUint16(directory, endian);
  for (var i = 0; i < count; i++) {
    final entry = directory + 2 + i * 12;
    if (entry + 12 > tiff.lengthInBytes) return 1;
    if (tiff.getUint16(entry, endian) != 0x0112) continue;
    final turn = tiff.getUint16(entry + 8, endian);
    return turn >= 1 && turn <= 8 ? turn : 1;
  }
  return 1;
}

/// An Exif block that says which way up the picture goes and nothing more.
List<int> _turned(int turn) => [
      0xff, 0xe1, 0, 34, ..._exif, //
      0x4d, 0x4d, 0, 0x2a, 0, 0, 0, 8, // Big-endian, directory at 8.
      0, 1, 0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, turn, 0, 0, // One entry.
      0, 0, 0, 0, // No more directories.
    ];

bool _startsWith(Uint8List bytes, List<int> start) {
  if (bytes.length < start.length) return false;
  for (var i = 0; i < start.length; i++) {
    if (bytes[i] != start[i]) return false;
  }
  return true;
}
