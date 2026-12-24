import 'dart:typed_data';

/// Length-prefixed frames shared with [assets/unkernel_pty.py].
class UnkernelFrames {
  static const data = 1;
  static const resize = 2;
  static const exit = 3;
  static const maxPayload = 8 * 1024 * 1024;

  static Uint8List encode(int type, List<int> payload) {
    if (payload.length > maxPayload) {
      throw ArgumentError('frame longer than $maxPayload bytes');
    }
    final out = Uint8List(5 + payload.length);
    out[0] = type;
    ByteData.sublistView(out).setUint32(1, payload.length);
    out.setRange(5, out.length, payload);
    return out;
  }

  static Uint8List resizeFrame(int cols, int rows) {
    final payload = Uint8List(4);
    final data = ByteData.sublistView(payload);
    data.setUint16(0, cols.clamp(1, 1000));
    data.setUint16(2, rows.clamp(1, 1000));
    return encode(UnkernelFrames.resize, payload);
  }
}

class UnkernelFrame {
  final int type;
  final Uint8List payload;
  const UnkernelFrame(this.type, this.payload);
}

/// Reassembles frames that arrive split across socket reads.
class UnkernelFrameParser {
  final _buffer = <int>[];
  var _offset = 0;

  List<UnkernelFrame> add(List<int> chunk) {
    _buffer.addAll(chunk);
    final frames = <UnkernelFrame>[];
    while (_buffer.length - _offset >= 5) {
      final type = _buffer[_offset];
      final length = (_buffer[_offset + 1] << 24) |
          (_buffer[_offset + 2] << 16) |
          (_buffer[_offset + 3] << 8) |
          _buffer[_offset + 4];
      if (length < 0 || length > UnkernelFrames.maxPayload) {
        throw StateError('rejected frame of $length bytes');
      }
      if (_buffer.length - _offset < 5 + length) break;
      final start = _offset + 5;
      frames.add(UnkernelFrame(
        type,
        Uint8List.fromList(_buffer.sublist(start, start + length)),
      ));
      _offset = start + length;
    }
    if (_offset > 65536) {
      _buffer.removeRange(0, _offset);
      _offset = 0;
    }
    return frames;
  }
}
