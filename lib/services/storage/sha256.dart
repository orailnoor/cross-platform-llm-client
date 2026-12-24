/// Pure-Dart SHA-256 (FIPS 180-4). No dependency, no I/O. Streaming via
/// [Sha256Digest]. Used for content addressing of shared files.
library;

import 'dart:convert';
import 'dart:typed_data';

const List<int> _k = [
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
  0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
  0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
  0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
  0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
  0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
  0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
  0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

class Sha256Digest {
  int _h0 = 0x6a09e667, _h1 = 0xbb67ae85, _h2 = 0x3c6ef372, _h3 = 0xa54ff53a;
  int _h4 = 0x510e527f, _h5 = 0x9b05688c, _h6 = 0x1f83d9ab, _h7 = 0x5be0cd19;

  final BytesBuilder _pending = BytesBuilder(copy: false);
  int _totalLen = 0; // bytes seen
  bool _done = false;

  void add(List<int> data) {
    if (_done) throw StateError('Sha256Digest already finished');
    _totalLen += data.length;
    _pending.add(data);
    var buf = _pending.toBytes();
    var off = 0;
    while (buf.length - off >= 64) {
      _compress(buf, off);
      off += 64;
    }
    _pending.clear();
    if (off < buf.length) _pending.add(buf.sublist(off));
  }

  void addByte(int b) => add([b & 0xff]);

  /// Finalize and return 32-byte digest.
  Uint8List finish() {
    if (_done) throw StateError('Sha256Digest already finished');
    final bitLen = _totalLen * 8;
    // Pad: 0x80, then zeros, then 8-byte big-endian bit length, to 64-block.
    final padLen = (_totalLen % 64 < 56)
        ? (56 - _totalLen % 64)
        : (120 - _totalLen % 64);
    final tail = Uint8List(padLen + 8);
    tail[0] = 0x80;
    // 64-bit length; Dart ints are 64-bit — write high 32 then low 32.
    final hi = (bitLen ~/ 0x100000000) & 0xffffffff;
    final lo = bitLen & 0xffffffff;
    tail[padLen + 0] = (hi >> 24) & 0xff;
    tail[padLen + 1] = (hi >> 16) & 0xff;
    tail[padLen + 2] = (hi >> 8) & 0xff;
    tail[padLen + 3] = hi & 0xff;
    tail[padLen + 4] = (lo >> 24) & 0xff;
    tail[padLen + 5] = (lo >> 16) & 0xff;
    tail[padLen + 6] = (lo >> 8) & 0xff;
    tail[padLen + 7] = lo & 0xff;
    add(tail); // feed padding through the normal buffered path
    _done = true;
    return _digest();
  }

  Uint8List _digest() {
    final out = Uint8List(32);
    void put(int i, int v) {
      out[i * 4 + 0] = (v >> 24) & 0xff;
      out[i * 4 + 1] = (v >> 16) & 0xff;
      out[i * 4 + 2] = (v >> 8) & 0xff;
      out[i * 4 + 3] = v & 0xff;
    }

    put(0, _h0);
    put(1, _h1);
    put(2, _h2);
    put(3, _h3);
    put(4, _h4);
    put(5, _h5);
    put(6, _h6);
    put(7, _h7);
    return out;
  }

  void _compress(Uint8List b, int off) {
    final w = Uint32List(64);
    for (var i = 0; i < 16; i++) {
      final j = off + i * 4;
      w[i] = ((b[j] & 0xff) << 24) |
          ((b[j + 1] & 0xff) << 16) |
          ((b[j + 2] & 0xff) << 8) |
          (b[j + 3] & 0xff);
    }
    for (var i = 16; i < 64; i++) {
      final s0 = _rotr(w[i - 15], 7) ^ _rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
      final s1 = _rotr(w[i - 2], 17) ^ _rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }
    var a = _h0, b2 = _h1, c = _h2, d = _h3;
    var e = _h4, f = _h5, g = _h6, h = _h7;
    for (var i = 0; i < 64; i++) {
      final s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
      final ch = (e & f) ^ (~e & g);
      final t1 = (h + s1 + ch + _k[i] + w[i]) & 0xffffffff;
      final s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
      final maj = (a & b2) ^ (a & c) ^ (b2 & c);
      final t2 = (s0 + maj) & 0xffffffff;
      h = g;
      g = f;
      f = e;
      e = (d + t1) & 0xffffffff;
      d = c;
      c = b2;
      b2 = a;
      a = (t1 + t2) & 0xffffffff;
    }
    _h0 = (_h0 + a) & 0xffffffff;
    _h1 = (_h1 + b2) & 0xffffffff;
    _h2 = (_h2 + c) & 0xffffffff;
    _h3 = (_h3 + d) & 0xffffffff;
    _h4 = (_h4 + e) & 0xffffffff;
    _h5 = (_h5 + f) & 0xffffffff;
    _h6 = (_h6 + g) & 0xffffffff;
    _h7 = (_h7 + h) & 0xffffffff;
  }

  static int _rotr(int x, int n) =>
      ((x & 0xffffffff) >> n) | ((x << (32 - n)) & 0xffffffff);
}

String _hex(Uint8List bytes) {
  final sb = StringBuffer();
  for (final b in bytes) {
    sb.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

/// One-shot SHA-256 of [data] → lowercase hex.
String sha256Hex(List<int> data) {
  final d = Sha256Digest()..add(data);
  return _hex(d.finish());
}

/// SHA-256 of a UTF-8 string.
String sha256HexString(String s) => sha256Hex(utf8.encode(s));

/// Public hex helper for tests / callers.
String sha256BytesToHex(Uint8List bytes) => _hex(bytes);
