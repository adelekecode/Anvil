import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anvil/util/photo_privacy.dart';
import 'package:flutter_test/flutter_test.dart';

List<int> _segment(int marker, List<int> body) =>
    [0xff, marker, (body.length + 2) >> 8, (body.length + 2) & 0xff, ...body];

/// Exif saying which way up the picture goes, and pointing at a GPS block.
List<int> _exif(int turn, {required bool little}) {
  List<int> n(int value, int size) {
    final big = [for (var i = size - 1; i >= 0; i--) (value >> (8 * i)) & 0xff];
    return little ? big.reversed.toList() : big;
  }

  return [
    ...'Exif'.codeUnits, 0, 0, //
    ...(little ? 'II' : 'MM').codeUnits, ...n(42, 2), ...n(8, 4), //
    ...n(2, 2),
    ...n(0x0112, 2), ...n(3, 2), ...n(1, 4), ...n(turn, 2), 0, 0,
    ...n(0x8825, 2), ...n(4, 2), ...n(1, 4), ...n(38, 4),
    ...n(0, 4),
    ...'GPS PLACE'.codeUnits,
  ];
}

Uint8List _photo(List<int> exif) => Uint8List.fromList([
      0xff, 0xd8, //
      ..._segment(0xe0, 'JFIF'.codeUnits),
      ..._segment(0xe1, exif),
      ..._segment(0xe1, 'http://ns.adobe.com GPS PLACE'.codeUnits),
      ..._segment(0xe2, 'ICC_PROFILE colours'.codeUnits),
      ..._segment(0xe2, 'MPF GPS PLACE'.codeUnits),
      ..._segment(0xfe, 'GPS PLACE'.codeUnits),
      ..._segment(0xdb, 'table'.codeUnits),
      // Two scans, with an escaped ff and a restart marker in the first.
      ..._segment(0xda, [1]), 7, 0xff, 0, 8, 0xff, 0xd0, 9,
      ..._segment(0xda, [2]), 6,
      0xff, 0xd9,
      // A second copy after the end.
      ...'GPS PLACE'.codeUnits,
    ]);

List<int> _expected(List<int> turn) => [
      0xff, 0xd8, ...turn, //
      ..._segment(0xe0, 'JFIF'.codeUnits),
      ..._segment(0xe2, 'ICC_PROFILE colours'.codeUnits),
      ..._segment(0xdb, 'table'.codeUnits),
      ..._segment(0xda, [1]), 7, 0xff, 0, 8, 0xff, 0xd0, 9,
      ..._segment(0xda, [2]), 6,
      0xff, 0xd9,
    ];

void main() {
  test('a photo keeps the picture and loses everything else', () {
    expect(jpegWithoutDetails(_photo(_exif(1, little: true))), _expected([]));
  });

  test('a photo still knows which way up it goes', () {
    for (final little in [true, false]) {
      final once = jpegWithoutDetails(_photo(_exif(6, little: little)))!;
      expect(String.fromCharCodes(once), isNot(contains('GPS')));
      expect(once.length, _expected([]).length + 36);
      // Reading its own output back finds the same turn.
      expect(jpegWithoutDetails(once), once);
    }
  });

  test('damaged or foreign files are not passed off as clean', () {
    final photo = _photo(_exif(6, little: true));
    expect(jpegWithoutDetails(Uint8List(0)), isNull);
    expect(jpegWithoutDetails(Uint8List.fromList([0x89, 0x50, 0x4e])), isNull);
    expect(jpegWithoutDetails(Uint8List.sublistView(photo, 0, 40)), isNull);
  });

  testWidgets('other formats are drawn again', (tester) async {
    await tester.runAsync(() async {
      final folder = await Directory.systemTemp.createTemp('anvil');
      addTearDown(() => folder.delete(recursive: true));
      // One pixel, with a comment that says "GPS PLACE".
      final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAAEXRFWHRDb21tZW50AEdQUyBQ'
        'TEFDRe9ipBsAAAANSURBVHicY/jPwPAfAAUAAf+JmT0dAAAAAElFTkSuQmCC',
      );
      expect(String.fromCharCodes(png), contains('GPS'));
      final file = await File('${folder.path}/a.b.png').writeAsBytes(png);
      final clean = await photoWithoutDetails(file.path);
      expect(clean.path, '${folder.path}/a.b-photo.png');
      expect(String.fromCharCodes(await clean.readAsBytes()), isNot(contains('GPS')));
    });
  });
}
