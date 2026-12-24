// Debug helper: set a value in the Hive `settings` box of a settings.hive.
// Usage: dart run tool/set_settings.dart <dir-with-settings.hive> <key> <value>
// Values: true/false -> bool, integers -> int, everything else -> String.
import 'dart:io';

import 'package:hive/hive.dart';

void main(List<String> args) async {
  if (args.length < 3) {
    stderr.writeln('usage: dart run tool/set_settings.dart <dir> <key> <value>');
    exit(2);
  }
  final dir = args[0];
  final key = args[1];
  final raw = args[2];
  final dynamic value = raw == 'true'
      ? true
      : raw == 'false'
          ? false
          : int.tryParse(raw) ?? raw;
  final box = await Hive.openBox('settings', path: dir);
  final old = box.get(key);
  await box.put(key, value);
  stdout.writeln('$key: $old -> ${box.get(key)}');
  await box.close();
  exit(0);
}
