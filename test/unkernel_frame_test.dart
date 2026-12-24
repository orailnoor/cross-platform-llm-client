import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/unkernel_frames.dart';

void main() {
  test('frames survive a split read', () {
    final encoded = UnkernelFrames.encode(UnkernelFrames.data, [
      ...'hello'.codeUnits,
    ]);
    final parser = UnkernelFrameParser();
    expect(parser.add(encoded.sublist(0, 3)), isEmpty);
    final frames = parser.add(encoded.sublist(3));
    expect(frames, hasLength(1));
    expect(frames.single.type, UnkernelFrames.data);
    expect(String.fromCharCodes(frames.single.payload), 'hello');
  });

  test('resize payload is cols then rows', () {
    final frame = UnkernelFrames.resizeFrame(120, 40);
    expect(frame[0], UnkernelFrames.resize);
    expect(frame.length, 9);
    final view = ByteData.sublistView(frame);
    expect(view.getUint32(1), 4);
    expect(view.getUint16(5), 120);
    expect(view.getUint16(7), 40);
  });
}
