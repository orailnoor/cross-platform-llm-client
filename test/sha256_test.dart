import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:privatelm/services/storage/sha256.dart';

void main() {
  group('SHA-256', () {
    test('empty', () {
      expect(sha256Hex(const []),
          'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855');
    });
    test('abc', () {
      expect(sha256HexString('abc'),
          'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
    });
    test('quick brown fox', () {
      expect(sha256HexString('The quick brown fox jumps over the lazy dog'),
          'd7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb762d02d0bf37c9e592');
    });
    test('56-byte boundary padding', () {
      // length 56 → needs extra block
      expect(sha256Hex(List.filled(56, 0x61)),
          sha256HexString('a' * 56));
    });
    test('million a', () {
      final d = Sha256Digest()..add(utf8.encode('a' * 1000000));
      // known SHA-256("a"*1e6)
      expect(_hex(d.finish()),
          'cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0');
    });
    test('streaming equals one-shot across chunk boundaries', () {
      final data = List<int>.generate(100000, (i) => i % 251);
      final one = sha256Hex(data);
      final d = Sha256Digest();
      var i = 0;
      while (i < data.length) {
        final n = (i % 7) + 1;
        d.add(data.sublist(i, (i + n).clamp(0, data.length)));
        i += n;
      }
      expect(_hex(d.finish()), one);
    });
    test('utf8 string', () {
      expect(sha256HexString('ä'), sha256Hex(utf8.encode('ä')));
    });
  });
}

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
