// Debug helper: dump a copied Hive box file.
// Usage: dart run tool/dump_hive_box.dart <dir-with-box.hive> [boxName]
import 'dart:io';

import 'package:hive/hive.dart';

Future<void> main(List<String> args) async {
  final dir = args.isNotEmpty ? args[0] : '.';
  final name = args.length > 1 ? args[1] : 'settings';
  final box = await Hive.openBox(name, path: dir);
  final entries = [
    for (final key in box.keys) MapEntry(key, box.get(key)),
  ];
  int sortKey(MapEntry entry) {
    final value = entry.value;
    if (value is Map) {
      for (final field in ['createdAt', 'timestamp', 'updatedAt', 'time']) {
        final raw = value[field];
        if (raw is int) return raw;
        if (raw is String) return DateTime.tryParse(raw)?.millisecondsSinceEpoch ?? 0;
      }
    }
    return 0;
  }

  entries.sort((a, b) => sortKey(a).compareTo(sortKey(b)));
  for (final entry in entries) {
    stdout.writeln('${entry.key} = ${entry.value}');
  }
  exit(0);
}
