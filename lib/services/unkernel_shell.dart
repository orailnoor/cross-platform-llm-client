import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../core/platform_caps.dart';
import 'unkernel_frames.dart';

/// Boots Alpine via the unkernel CLI (`npx unkernel`) on a PTY.
///
/// The kernel runs in this process's child, not in a browser. Guest files
/// persist in the app support directory, and the host home directory is
/// mounted at `/host` inside the guest.
class UnkernelShell {
  UnkernelShell({
    required this.onOutput,
    required this.onStatus,
    required this.onExit,
  });

  final void Function(String data) onOutput;
  final void Function(String status) onStatus;
  final void Function(int? code) onExit;

  static const unsupportedMessage =
      'The shell runs on desktop (Linux, macOS, Windows), where Node can boot '
      'unkernel.';

  /// Whether this platform can boot the shell at all. iPad/iPhone and Android
  /// don't ship python3/npx and can't spawn a PTY child, so the Agent tab and
  /// its Shell segment are hidden there.
  static bool get isSupported =>
      PlatformCaps.canRunUnkernelShell(PlatformCaps.current);

  Process? _process;
  StreamSubscription<List<int>>? _stdoutSub;
  StreamSubscription<String>? _stderrSub;
  var _parser = UnkernelFrameParser();
  var _starting = false;
  var _generation = 0;
  int _cols = 80;
  int _rows = 24;

  // Command execution: writes a command and resolves with the guest output
  // once the shell prompt comes back (or on timeout / exit).
  static final RegExp _promptEnd = RegExp(r'[#$][ \t]*$');
  Completer<String> _commandCompleter = Completer<String>();
  StringBuffer _commandBuffer = StringBuffer();
  bool _commandActive = false;
  Timer? _commandTimer;

  bool get isRunning => _process != null;

  Future<void> start() async {
    if (_process != null || _starting) return;
    _starting = true;
    final generation = ++_generation;
    _finished = false;
    _parser = UnkernelFrameParser();
    onStatus('Booting');
    try {
      if (!isSupported) {
        throw StateError(unsupportedMessage);
      }
      final python = await _which('python3');
      final npx = await _which('npx');
      if (python == null) {
        throw StateError('python3 was not found.');
      }
      if (npx == null) {
        throw StateError('npx was not found. Install Node 24 or newer.');
      }

      final support = await getApplicationSupportDirectory();
      final dir = Directory('${support.path}/unkernel');
      await dir.create(recursive: true);
      final script = File('${dir.path}/unkernel_pty.py');
      await script.writeAsString(
        await rootBundle.loadString('assets/unkernel_pty.py'),
      );

      final home = Platform.environment['HOME'];
      final args = <String>[
        script.path,
        '--',
        npx,
        '--yes',
        'unkernel',
        '--mem',
        '384',
        '--data',
        '${dir.path}/alpine-data.img',
      ];
      if (home != null && home.isNotEmpty && !home.contains(':')) {
        args.addAll(['--mount', '$home:/host']);
      }

      final process = await Process.start(
        python,
        args,
        workingDirectory: dir.path,
        environment: {
          ...Platform.environment,
          'PYTHONUNBUFFERED': '1',
        },
      );
      if (generation != _generation) {
        process.kill(ProcessSignal.sigterm);
        return;
      }
      _process = process;
      _stdoutSub = process.stdout.listen(
        (chunk) {
          if (generation != _generation) return;
          _onStdout(chunk);
        },
        onError: (Object err) {
          if (generation != _generation) return;
          onOutput('\r\n$err\r\n');
        },
      );
      _stderrSub = process.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
        if (generation != _generation || line.trim().isEmpty) return;
        onOutput('\r\n$line\r\n');
      });
      unawaited(process.exitCode.then((code) {
        if (generation != _generation) return;
        _finish(code);
      }));
      _send(UnkernelFrames.resizeFrame(_cols, _rows));
    } catch (err) {
      if (generation != _generation) return;
      onStatus('Failed');
      onOutput('\r\n$err\r\n');
      onExit(null);
    } finally {
      _starting = false;
    }
  }

  void write(String data) {
    if (_process == null || data.isEmpty) return;
    // The CLI treats Ctrl-] as "quit". Keep that off the key path;
    // the header button restarts the session instead.
    final filtered = data.replaceAll('\x1d', '');
    if (filtered.isEmpty) return;
    _send(UnkernelFrames.encode(UnkernelFrames.data, utf8.encode(filtered)));
  }

  void resize(int cols, int rows) {
    if (cols < 1 || rows < 1) return;
    _cols = cols;
    _rows = rows;
    if (_process == null) return;
    _send(UnkernelFrames.resizeFrame(cols, rows));
  }

  /// Runs a command inside the guest shell and resolves with its output once
  /// the prompt is back. `timeout` bounds how long we wait.
  Future<String> execute(String command,
      {Duration timeout = const Duration(seconds: 60)}) {
    if (_process == null) {
      return Future.value('Shell is not running.');
    }
    if (_commandActive) {
      return Future.value('Shell is busy. Wait for the previous command.');
    }
    _commandActive = true;
    _commandBuffer = StringBuffer();
    final completer = Completer<String>();
    _commandCompleter = completer;
    _commandTimer?.cancel();
    _commandTimer = Timer(timeout, () {
      if (!_commandActive) return;
      _commandActive = false;
      if (!completer.isCompleted) {
        completer.complete(
            'Command timed out after ${timeout.inSeconds}s.\n$_commandBuffer');
      }
    });
    write('$command\r');
    return completer.future;
  }

  Future<void> stop() async {
    _generation++;
    final process = _process;
    _process = null;
    _commandTimer?.cancel();
    _commandTimer = null;
    final completer = _commandCompleter;
    if (_commandActive && !completer.isCompleted) {
      _commandActive = false;
      completer.complete('Shell stopped while a command was running.');
    }
    await _stdoutSub?.cancel();
    await _stderrSub?.cancel();
    _stdoutSub = null;
    _stderrSub = null;
    if (process == null) return;
    process.kill(ProcessSignal.sigterm);
    try {
      await process.exitCode.timeout(const Duration(seconds: 3));
    } catch (_) {
      process.kill(ProcessSignal.sigkill);
    }
  }

  void _send(List<int> frame) {
    final process = _process;
    if (process == null) return;
    try {
      process.stdin.add(frame);
    } catch (_) {}
  }

  void _onStdout(List<int> chunk) {
    List<UnkernelFrame> frames;
    try {
      frames = _parser.add(chunk);
    } catch (err) {
      onOutput('\r\n$err\r\n');
      return;
    }
    for (final frame in frames) {
      if (frame.type == UnkernelFrames.data && frame.payload.isNotEmpty) {
        onStatus('Running');
        final text = utf8.decode(frame.payload, allowMalformed: true);
        if (_commandActive) {
          _commandBuffer.write(text);
          final snapshot = _commandBuffer.toString();
          final prompt = _promptEnd.firstMatch(snapshot);
          if (prompt != null) {
            _commandActive = false;
            _commandTimer?.cancel();
            _commandTimer = null;
            final result = prompt.start > 0
                ? snapshot.substring(0, prompt.start)
                : snapshot;
            final completer = _commandCompleter;
            if (!completer.isCompleted) completer.complete(result);
          }
        }
        onOutput(text);
      } else if (frame.type == UnkernelFrames.exit) {
        final code = int.tryParse(utf8.decode(frame.payload).trim());
        _finish(code);
      }
    }
  }

  var _finished = false;

  void _finish(int? code) {
    if (_finished || _process == null) return;
    _finished = true;
    _process = null;
    _commandTimer?.cancel();
    _commandTimer = null;
    final completer = _commandCompleter;
    if (_commandActive && !completer.isCompleted) {
      _commandActive = false;
      completer.complete('Shell exited while a command was running.');
    }
    onStatus('Stopped');
    onExit(code);
  }

  static Future<String?> _which(String bin) async {
    try {
      final result = await Process.run('which', [bin]);
      if (result.exitCode != 0) return null;
      final path = (result.stdout as String).trim();
      return path.isEmpty ? null : path;
    } catch (_) {
      return null;
    }
  }
}
