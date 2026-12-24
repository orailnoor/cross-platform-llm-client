/// Evaluates a Dart expression in the running debug app over the VM service.
/// Used to drive the app on a device from the host without touching the UI.
///
///   adb forward tcp:43721 tcp:43721
///   dart run tools/vm_eval.dart 43721 <auth-token> \
///     "Get.find<ServerController>().startServer()"
library;

import 'dart:io';

import 'package:vm_service/vm_service.dart';
import 'package:vm_service/vm_service_io.dart';

Future<void> main(List<String> args) async {
  if (args.length < 3) {
    stderr.writeln('usage: vm_eval.dart <port> <auth-token> <expression>');
    exitCode = 64;
    return;
  }
  final uri = 'ws://127.0.0.1:${args[0]}/${args[1]}/ws';
  final expression = args.sublist(2).join(' ');
  final service = await vmServiceConnectUri(uri);
  try {
    final vm = await service.getVM();
    final isolates = vm.isolates ?? const <IsolateRef>[];
    if (isolates.isEmpty) {
      stderr.writeln('no isolates');
      exitCode = 1;
      return;
    }
    final isolate = isolates.firstWhere(
      (i) => (i.name ?? '') == 'main',
      orElse: () => isolates.first,
    );
    final full = await service.getIsolate(isolate.id!);
    final rootLib = full.rootLib;
    if (rootLib == null) {
      stderr.writeln('no root library');
      exitCode = 1;
      return;
    }
    final result = await service.evaluate(isolate.id!, rootLib.id!, expression);
    if (result is InstanceRef) {
      print(result.valueAsString ?? result.kind);
    } else if (result is ErrorRef) {
      print('ERROR ${result.kind}: ${result.message}');
    } else {
      print(result.json);
    }
  } finally {
    await service.dispose();
  }
}
