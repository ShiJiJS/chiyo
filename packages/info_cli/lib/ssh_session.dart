import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'credential_output_filter.dart';
import 'ssh_session_transport.dart';

/// Private identity assembled by the host. A public session ID grants nothing.
class SshSessionBinding {
  const SshSessionBinding(this.library, this.device, this.controller);
  final String library, device, controller;
  bool matches(SshSessionBinding other) =>
      library == other.library &&
      device == other.device &&
      controller == other.controller;
}

typedef SshAuthorizationCheck = Future<void> Function(String action);

String _hexNonce([int byteCount = 8]) {
  final rng = Random.secure();
  final buffer = StringBuffer();
  for (var i = 0; i < byteCount; i++) {
    buffer.write(rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

int _indexOfBytes(List<int> haystack, List<int> needle, [int start = 0]) {
  if (needle.isEmpty || start < 0 || start + needle.length > haystack.length) {
    return -1;
  }
  final first = needle[0];
  final limit = haystack.length - needle.length;
  for (var i = start; i <= limit; i++) {
    if (haystack[i] != first) continue;
    var match = true;
    for (var j = 1; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) {
        match = false;
        break;
      }
    }
    if (match) return i;
  }
  return -1;
}

int _suffixPrefixOverlap(List<int> buffer, List<int> needle) {
  if (buffer.isEmpty || needle.length <= 1) return 0;
  final maxLen = buffer.length < needle.length - 1
      ? buffer.length
      : needle.length - 1;
  for (var len = maxLen; len >= 1; len--) {
    final start = buffer.length - len;
    var match = true;
    for (var i = 0; i < len; i++) {
      if (buffer[start + i] != needle[i]) {
        match = false;
        break;
      }
    }
    if (match) return len;
  }
  return 0;
}

String? _stripLeadingSudo(String command) {
  final trimmed = command.trim();
  if (trimmed.isEmpty) return null;
  final match = RegExp(r'^sudo(?:\s+|$)').firstMatch(trimmed);
  final stripped = match == null ? trimmed : trimmed.substring(match.end).trim();
  return stripped.isEmpty ? null : stripped;
}

bool _containsTopLevelShellOperator(String command) {
  var inSingleQuote = false;
  var inDoubleQuote = false;
  var escaped = false;
  for (var i = 0; i < command.length; i++) {
    final code = command.codeUnitAt(i);
    if (escaped) {
      escaped = false;
      continue;
    }
    if (inSingleQuote) {
      if (code == 39 /* ' */) inSingleQuote = false;
      continue;
    }
    if (inDoubleQuote) {
      if (code == 92 /* \ */) {
        escaped = true;
      } else if (code == 34 /* " */) {
        inDoubleQuote = false;
      }
      continue;
    }
    if (code == 92 /* \ */) {
      escaped = true;
    } else if (code == 39 /* ' */) {
      inSingleQuote = true;
    } else if (code == 34 /* " */) {
      inDoubleQuote = true;
    } else if (code == 59 /* ; */ ||
        code == 124 /* | */ ||
        code == 38 /* & */ ||
        code == 60 /* < */ ||
        code == 62 /* > */ ||
        code == 10 /* \n */ ||
        code == 13 /* \r */) {
      return true;
    }
  }
  return false;
}

/// Returns true when [command] contains unquoted top-level shell operators
/// (such as `&&`, `||`, `;`, `|`, `<`, `>`, or newlines) that cannot be safely
/// wrapped by a single outer `sudo -S -p` invocation.
bool isCompoundSshSudoCommand(String command) =>
    _containsTopLevelShellOperator(command);

/// A resident, native-PTY SSH shell session with zero remote Python dependency.
/// All transport writes are serialized, every mutation is authorized immediately
/// before writing, commands are framed by random POSIX shell boundary markers,
/// and sudo credentials are delivered at most once via `sudo -S -p`.
class SshSession {
  SshSession({
    required this.id,
    required this.binding,
    required this.transport,
    required this.authorize,
    Iterable<List<int>> secrets = const [],
    this.outputLimit = 1024 * 1024,
    this.responseTimeout = const Duration(seconds: 10),
    this.interruptProbeDelay = const Duration(milliseconds: 250),
  }) {
    _readyNonce = _hexNonce();
    _readyMarker = utf8.encode('__CHIYO_READY_${_readyNonce}__');
    for (final secret in secrets) {
      registerSecret(secret);
    }
    transport.output.listen(_receive, onError: (_) => _lost(), onDone: _lost);
    transport.diagnostics.listen((bytes) {
      if (_transportEnded) return;
      final filtered = _diagnosticFilter.add(bytes);
      if (state == 'opening' &&
          _openingDiagnostics.length < 4096 &&
          filtered.isNotEmpty) {
        _openingDiagnostics.write(utf8.decode(filtered, allowMalformed: true));
      }
      _append(filtered);
    }, onError: (_) {});
    unawaited(transport.exitCode.then((_) => _lost(), onError: (_) => _lost()));
    unawaited(_bootstrapShell());
  }

  final String id;
  final SshSessionBinding binding;
  final SshTransportProcess transport;
  final SshAuthorizationCheck authorize;
  final int outputLimit;
  final Duration responseTimeout;
  final Duration interruptProbeDelay;

  late final String _readyNonce;
  late final List<int> _readyMarker;
  final _ready = Completer<void>();
  final _operations =
      <String, ({String digest, Map<String, dynamic> result})>{};
  final _runs = <String, _Run>{};
  final _secretDigests = <String>{};
  final _secrets = <List<int>>[];
  final _chunks = <({int cursor, String text, int size, String? runId})>[];
  final _terminalBytes = <int>[];
  final _rawBuffer = <int>[];
  final _openingDiagnostics = StringBuffer();
  final CredentialOutputFilter _diagnosticFilter = CredentialOutputFilter(
    const [],
  );
  Future<void> _writing = Future.value();
  String state = 'opening';
  String? closeReason;
  _Run? _current;
  Map<String, dynamic> capabilities = {};
  int _cursor = 0, _size = 0;
  bool _transportEnded = false;
  bool _gracefulClosePending = false;

  Future<void> get ready => _ready.future;

  void requireController(SshSessionBinding caller) {
    if (!binding.matches(caller)) {
      throw const SshTransportFailure('session_mismatch');
    }
  }

  void registerSecret(List<int> secret) {
    if (secret.isEmpty ||
        !_secretDigests.add(sha256.convert(secret).toString())) {
      return;
    }
    final copy = Uint8List.fromList(secret);
    _secrets.add(copy);
    _diagnosticFilter.addSecret(copy);
    _current?.filter.addSecret(copy);
  }

  Future<void> _bootstrapShell() async {
    // Use concatenated strings so even an unmuted PTY echo cannot match the
    // ready marker prematurely. stty -echo is best-effort for minimal shells.
    final init =
        "stty -echo 2>/dev/null; PS1='' PS2='' PROMPT='' RPROMPT='' PROMPT_COMMAND=''; "
        "printf '\\n%s%s__\\n' '__CHIYO_READY_' '$_readyNonce'\n";
    try {
      await _writeRaw(utf8.encode(init));
    } on Object {
      _lost();
    }
  }

  Future<void> _writeRaw(List<int> bytes) {
    if (_transportEnded) {
      return Future.error(const SshTransportFailure('session_lost'));
    }
    final next = _writing.then((_) async {
      if (_transportEnded) {
        throw const SshTransportFailure('session_lost');
      }
      await transport.send(bytes);
    });
    _writing = next.then((_) {}, onError: (_) {});
    return next;
  }

  void _append(List<int> bytes, {String? runId}) {
    if (bytes.isEmpty) return;
    // Hold incomplete UTF-8 sequences between events, preserving split scalars.
    _terminalBytes.addAll(bytes);
    var safe = _terminalBytes.length;
    var continuation = 0;
    for (var i = _terminalBytes.length - 1; i >= 0 && continuation < 3; i--) {
      final byte = _terminalBytes[i];
      if (byte & 0xc0 == 0x80) {
        continuation++;
        continue;
      }
      final width = byte & 0xf8 == 0xf0
          ? 4
          : byte & 0xf0 == 0xe0
          ? 3
          : byte & 0xe0 == 0xc0
          ? 2
          : 1;
      if (width > continuation + 1) safe = i;
      break;
    }
    if (safe == 0) return;
    final text = utf8.decode(
      _terminalBytes.sublist(0, safe),
      allowMalformed: true,
    );
    _terminalBytes.removeRange(0, safe);
    final size = utf8.encode(text).length;
    _chunks.add((
      cursor: ++_cursor,
      text: text,
      size: size,
      runId: runId ?? _current?.id,
    ));
    _size += size;
    while ((_size > outputLimit || _chunks.length > 4096) &&
        _chunks.isNotEmpty) {
      _size -= _chunks.removeAt(0).size;
    }
  }

  void _emitRunOutput(_Run run, List<int> rawBytes) {
    if (rawBytes.isEmpty) return;
    _append(run.filter.add(rawBytes), runId: run.id);
  }

  void _receive(List<int> bytes) {
    if (_transportEnded || bytes.isEmpty) return;
    _rawBuffer.addAll(bytes);
    _processRawBuffer();
  }

  void _processRawBuffer() {
    while (_rawBuffer.isNotEmpty && !_transportEnded) {
      if (state == 'opening') {
        final idx = _indexOfBytes(_rawBuffer, _readyMarker);
        if (idx < 0) {
          final keep = _suffixPrefixOverlap(_rawBuffer, _readyMarker);
          if (_rawBuffer.length > keep) {
            _rawBuffer.removeRange(0, _rawBuffer.length - keep);
          }
          return;
        }
        var end = idx + _readyMarker.length;
        if (end < _rawBuffer.length && _rawBuffer[end] == 13) end++;
        if (end < _rawBuffer.length && _rawBuffer[end] == 10) end++;
        _rawBuffer.removeRange(0, end);
        capabilities = {
          'pty': true,
          'controllingTerminal': true,
          'remoteHelper': false,
          'sudoPrompt': true,
        };
        state = 'ready';
        if (!_ready.isCompleted) _ready.complete();
        continue;
      }

      final run = _current;
      if (run == null) {
        // Discard idle shell noise while keeping buffer bounded.
        if (_rawBuffer.length > 4096) {
          _rawBuffer.removeRange(0, _rawBuffer.length - 4096);
        }
        return;
      }

      if (!run.started) {
        final idx = _indexOfBytes(_rawBuffer, run.startMarker);
        if (idx < 0) {
          final keep = _suffixPrefixOverlap(_rawBuffer, run.startMarker);
          if (_rawBuffer.length > keep) {
            _rawBuffer.removeRange(0, _rawBuffer.length - keep);
          }
          return;
        }
        var end = idx + run.startMarker.length;
        // Wait for the trailing line break printed by printf '%s%s__\n'.
        if (end < _rawBuffer.length && _rawBuffer[end] == 13) end++;
        if (end >= _rawBuffer.length) {
          if (idx > 0) _rawBuffer.removeRange(0, idx);
          return;
        }
        if (_rawBuffer[end] == 10) end++;
        _rawBuffer.removeRange(0, end);
        run.started = true;
        continue;
      }

      // Active run collecting business output and watching for sudo/end markers.
      final sudoIdx = run.sudoMarker == null
          ? -1
          : _indexOfBytes(_rawBuffer, run.sudoMarker!);
      final endIdx = _indexOfBytes(_rawBuffer, run.endPrefix);

      if (sudoIdx >= 0 && (endIdx < 0 || sudoIdx < endIdx)) {
        if (sudoIdx > 0) {
          _emitRunOutput(run, _rawBuffer.sublist(0, sudoIdx));
        }
        _rawBuffer.removeRange(0, sudoIdx + run.sudoMarker!.length);
        _handleSudoPrompt(run);
        continue;
      }

      if (endIdx >= 0) {
        if (endIdx > 0) {
          _emitRunOutput(run, _rawBuffer.sublist(0, endIdx));
          _rawBuffer.removeRange(0, endIdx);
        }
        // Now _rawBuffer starts with run.endPrefix. Parse "<digits>__\r?\n".
        final parsed = _tryParseEndMarker(run.endPrefix.length);
        if (parsed == null) {
          // Incomplete end marker; wait for remaining bytes.
          return;
        }
        if (parsed.malformed) {
          _emitRunOutput(run, _rawBuffer.sublist(0, run.endPrefix.length));
          _rawBuffer.removeRange(0, run.endPrefix.length);
          continue;
        }
        _rawBuffer.removeRange(0, parsed.consumed);
        _completeRun(run, parsed.exitCode);
        continue;
      }

      // Neither marker found completely; hold back only a possible partial prefix.
      var keep = _suffixPrefixOverlap(_rawBuffer, run.endPrefix);
      if (run.sudoMarker != null) {
        final sudoKeep = _suffixPrefixOverlap(_rawBuffer, run.sudoMarker!);
        if (sudoKeep > keep) keep = sudoKeep;
      }
      final flushCount = _rawBuffer.length - keep;
      if (flushCount > 0) {
        _emitRunOutput(run, _rawBuffer.sublist(0, flushCount));
        _rawBuffer.removeRange(0, flushCount);
      }
      return;
    }
  }

  ({bool malformed, int consumed, int exitCode})? _tryParseEndMarker(
    int prefixLen,
  ) {
    var pos = prefixLen;
    if (pos < _rawBuffer.length && _rawBuffer[pos] == 45 /* '-' */ ) {
      pos++;
    }
    final digitStart = pos;
    while (pos < _rawBuffer.length &&
        _rawBuffer[pos] >= 48 &&
        _rawBuffer[pos] <= 57) {
      pos++;
      if (pos - digitStart > 10) {
        return (malformed: true, consumed: 0, exitCode: 0);
      }
    }
    if (pos == _rawBuffer.length) return null;
    if (pos == digitStart) {
      return (malformed: true, consumed: 0, exitCode: 0);
    }
    if (_rawBuffer[pos] != 95 /* '_' */ ) {
      return (malformed: true, consumed: 0, exitCode: 0);
    }
    if (pos + 1 >= _rawBuffer.length) return null;
    if (_rawBuffer[pos + 1] != 95 /* '_' */ ) {
      return (malformed: true, consumed: 0, exitCode: 0);
    }
    final codeText = ascii.decode(_rawBuffer.sublist(prefixLen, pos));
    var consumed = pos + 2;
    if (consumed < _rawBuffer.length && _rawBuffer[consumed] == 13) {
      consumed++;
    }
    if (consumed >= _rawBuffer.length) return null;
    if (_rawBuffer[consumed] == 10) consumed++;
    return (
      malformed: false,
      consumed: consumed,
      exitCode: int.parse(codeText),
    );
  }

  void _handleSudoPrompt(_Run run) {
    if (run.sudoDelivered) {
      // Never replay a sudo password on a second prompt (e.g. wrong password).
      // Send EOF so `sudo -S` terminates cleanly with nonzero exit instead of hanging.
      unawaited(_sendSudoCancel(run));
      return;
    }
    run.sudoDelivered = true;
    unawaited(_deliverSudoSecret(run));
  }

  Future<void> _sendSudoCancel(_Run run) async {
    try {
      await _writeRaw(const [0x04]);
    } on Object {
      // Transport may already have closed while cancelling sudo prompt.
    }
  }

  Future<void> _deliverSudoSecret(_Run run) async {
    final secret = run.takeSudoSecret();
    if (secret == null) return;
    final next = _writing.then((_) async {
      try {
        if (_transportEnded || _current != run || run.state != 'running') {
          return;
        }
        await authorize('credential');
        if (run.authorizeSudoDelivery != null) {
          await run.authorizeSudoDelivery!();
        }
        if (_transportEnded || _current != run || run.state != 'running') {
          return;
        }
        final payload = Uint8List(secret.length + 1);
        payload.setRange(0, secret.length, secret);
        payload[secret.length] = 10;
        try {
          await transport.send(payload);
        } finally {
          payload.fillRange(0, payload.length, 0);
        }
      } on Object {
        if (!_transportEnded && _current == run && run.state == 'running') {
          try {
            await transport.send(const [0x04]);
          } on Object {
            // Transport closed before EOF cancellation could be written.
          }
        }
      } finally {
        secret.fillRange(0, secret.length, 0);
      }
    });
    _writing = next.then((_) {}, onError: (_) {});
  }

  void _completeRun(_Run run, int exitCode) {
    run.interruptTimer?.cancel();
    run.interruptTimer = null;
    run.clearSudoSecret();
    _append(run.filter.finish(), runId: run.id);
    run.state = 'exited';
    run.exitCode = exitCode;
    _current = null;
    if (state == 'busy') {
      state = 'ready';
    } else if (state == 'draining' && _gracefulClosePending) {
      _gracefulClosePending = false;
      unawaited(_sendGracefulExit());
    }
  }

  Future<void> _sendGracefulExit() async {
    try {
      await _writeRaw(utf8.encode('exit\n'));
      await transport.closeInput();
    } on Object {
      // Transport may already have exited during graceful shutdown.
    }
  }

  void _unknownRun() {
    if (_current case final run?) {
      run.interruptTimer?.cancel();
      run.interruptTimer = null;
      run.clearSudoSecret();
      _append(run.filter.finish(), runId: run.id);
      run.state = 'unknown';
      _current = null;
    }
  }

  void _lost() {
    if (_transportEnded) return;
    _transportEnded = true;
    if (state != 'closed' && state != 'draining') state = 'lost';
    if (state == 'draining' && _current == null) state = 'closed';
    _unknownRun();
    _append(_diagnosticFilter.finish());
    for (final secret in _secrets) {
      secret.fillRange(0, secret.length, 0);
    }
    _secrets.clear();
    if (!_ready.isCompleted) {
      final diag = _openingDiagnostics.toString();
      final lower = diag.toLowerCase();
      final failureCode = diag.contains('ssh_login_challenge_repeated')
          ? 'ssh_login_challenge_repeated'
          : diag.contains('ssh_login_challenge_unsupported')
          ? 'ssh_login_challenge_unsupported'
          : (lower.contains('remote host identification has changed') ||
                RegExp(r'host key for .+ has changed').hasMatch(lower) ||
                lower.contains('offending ') ||
                lower.contains('key is revoked'))
          ? 'ssh_host_key_changed'
          : (lower.contains('host key verification failed') ||
                RegExp(r'no .+ host key is known for').hasMatch(lower) ||
                lower.contains('authenticity of host'))
          ? 'ssh_host_unknown'
          : 'remote_capability_unavailable';
      if (failureCode != 'remote_capability_unavailable') {
        closeReason ??= failureCode;
      }
      _ready.completeError(SshTransportFailure(failureCode));
    }
  }

  String _digest(Object? value) =>
      sha256.convert(utf8.encode(jsonEncode(value))).toString();

  Map<String, dynamic>? _previous(String operation, Object? value) {
    final previous = _operations[operation];
    if (previous == null) {
      if (_operations.length >= 4096) {
        throw const SshTransportFailure('operation_limit');
      }
      _operations[operation] = (
        digest: _digest(value),
        result: {'status': 'operation_unknown'},
      );
      return null;
    }
    if (previous.digest != _digest(value)) {
      throw const SshTransportFailure('operation_conflict');
    }
    return Map<String, dynamic>.from(previous.result);
  }

  Map<String, dynamic> _remember(String operation, Map<String, dynamic> value) {
    _operations[operation] = (
      digest: _operations[operation]!.digest,
      result: value,
    );
    return value;
  }

  Map<String, dynamic> status({String? runId}) => {
    'status': 'ok',
    'sessionId': id,
    'sessionState': state,
    'reason': ?closeReason,
    'capabilities': capabilities,
    if (runId != null && _runs[runId] != null) 'run': _runs[runId]!.toJson(),
    if (runId == null && _current != null) 'run': _current!.toJson(),
  };

  Map<String, dynamic> output({int cursor = 0, String? runId}) => {
    ...status(runId: runId),
    'cursor': _cursor,
    'gap': cursor < (_chunks.firstOrNull?.cursor ?? (_cursor + 1)) - 1,
    'mergedOutput': true,
    'output': _chunks
        .where((e) => e.cursor > cursor && (runId == null || e.runId == runId))
        .map((e) => {'cursor': e.cursor, 'runId': e.runId, 'text': e.text})
        .toList(),
  };

  Future<Map<String, dynamic>> run(
    String operation,
    String command, {
    List<int>? sudoSecret,
    Future<void> Function()? authorizeSudoDelivery,
  }) async {
    final old = _previous(operation, ['run', command, sudoSecret != null]);
    if (old != null) return old;
    if (state != 'ready') {
      return _remember(operation, {
        'status': state == 'busy' ? 'busy' : 'session_closed',
      });
    }
    if (utf8.encode(command).length > 65536 || command.contains('\x00')) {
      return _remember(operation, {'status': 'invalid_command'});
    }
    String effectiveCommand = command;
    String? sudoNonce;
    Uint8List? secretCopy;
    if (sudoSecret != null) {
      if (sudoSecret.isEmpty ||
          sudoSecret.any((b) => b == 0 || b == 10 || b == 13)) {
        return _remember(operation, {'status': 'invalid_credential'});
      }
      if (isCompoundSshSudoCommand(command)) {
        return _remember(operation, {
          'status': 'invalid_command',
          'reason': 'sudo_compound_command',
        });
      }
      final stripped = _stripLeadingSudo(command);
      if (stripped == null) {
        return _remember(operation, {'status': 'invalid_command'});
      }
      registerSecret(sudoSecret);
      sudoNonce = _hexNonce();
      secretCopy = Uint8List.fromList(sudoSecret);
      effectiveCommand = stripped;
    }

    final nonce = _hexNonce();
    final run = _Run(
      id: operation,
      nonce: nonce,
      filter: CredentialOutputFilter(_secrets),
      sudoMarker: sudoNonce == null
          ? null
          : utf8.encode('__CHIYO_SUDO_${sudoNonce}__'),
      sudoSecret: secretCopy,
      authorizeSudoDelivery: authorizeSudoDelivery,
    );
    _current = run;
    _runs[run.id] = run;
    state = 'busy';
    try {
      await authorize('run');
      if (_current != run || state != 'busy' || _transportEnded) {
        run.clearSudoSecret();
        return _remember(operation, {'status': 'operation_unknown'});
      }
      final script = sudoNonce == null
          ? "{\n"
              "printf '%s%s__\\n' '__CHIYO_START_' '$nonce'\n"
              "$effectiveCommand\n"
              "__chiyo_ec=\$?\n"
              "printf '%s%s:%d__\\n' '__CHIYO_END_' '$nonce' \"\$__chiyo_ec\"\n"
              "}\n"
          : "{\n"
              "__chiyo_sp='__CHIYO_SUDO_''${sudoNonce}__'\n"
              "printf '%s%s__\\n' '__CHIYO_START_' '$nonce'\n"
              "sudo -S -p \"\$__chiyo_sp\" $effectiveCommand\n"
              "__chiyo_ec=\$?\n"
              "unset __chiyo_sp\n"
              "printf '%s%s:%d__\\n' '__CHIYO_END_' '$nonce' \"\$__chiyo_ec\"\n"
              "}\n";
      await _writeRaw(utf8.encode(script));
      if (run.state == 'accepted') run.state = 'running';
      return _remember(operation, {
        'status': 'accepted',
        'sessionId': id,
        'runId': run.id,
      });
    } on Object {
      run.clearSudoSecret();
      run.state = 'failed';
      if (_current == run) _current = null;
      if (state == 'busy') state = 'ready';
      rethrow;
    }
  }

  Future<Map<String, dynamic>> input(
    String runId,
    String inputId,
    List<int> bytes,
  ) async {
    final old = _previous(inputId, ['input', runId, base64Encode(bytes)]);
    if (old != null) return old;
    await authorize('input');
    if (state != 'busy' || _current?.id != runId) {
      return _remember(inputId, {'status': 'stale_run'});
    }
    var stale = false;
    final next = _writing.then((_) async {
      await authorize('input');
      if (_transportEnded) {
        throw const SshTransportFailure('session_lost');
      }
      if (state != 'busy' || _current?.id != runId) {
        stale = true;
        return;
      }
      await transport.send(bytes);
    });
    _writing = next.then((_) {}, onError: (_) {});
    try {
      await next;
    } on SshTransportFailure {
      if (_transportEnded) {
        return _remember(inputId, {'status': 'operation_unknown'});
      }
      rethrow;
    }
    return _remember(inputId, {'status': stale ? 'stale_run' : 'accepted'});
  }

  Future<Map<String, dynamic>> interrupt(String runId) async {
    final run = _current;
    if (run == null || run.id != runId) return {'status': 'stale_run'};
    if (_transportEnded) return {'status': 'operation_unknown'};
    try {
      await transport.send(const [0x03]);
    } on Object {
      _lost();
      return {'status': 'operation_unknown'};
    }
    run.interruptTimer?.cancel();
    run.interruptTimer = Timer(interruptProbeDelay, () {
      if (_transportEnded || _current != run || run.state != 'running') return;
      final probe =
          "__chiyo_ec=\$?; printf '%s%s:%d__\\n' '__CHIYO_END_' '${run.nonce}' \"\$__chiyo_ec\"\n";
      unawaited(
        _writeRaw(utf8.encode(probe)).catchError((Object _) {}),
      );
    });
    return {'status': 'accepted'};
  }

  Future<Map<String, dynamic>> close({bool force = false}) async {
    if (_transportEnded) return status();
    state = 'draining';
    if (force) {
      _unknownRun();
      await transport.terminate();
      state = 'closed';
      return {'status': 'closed', 'sessionState': state};
    }
    if (_current != null) {
      _gracefulClosePending = true;
      return {'status': 'draining', 'sessionState': state};
    }
    await _sendGracefulExit();
    try {
      await transport.exitCode.timeout(responseTimeout);
    } on TimeoutException {
      await transport.terminate();
    }
    state = 'closed';
    return {'status': 'closed', 'sessionState': state};
  }

  Future<void> authorizationLost() async {
    if (!{'ready', 'busy'}.contains(state)) return;
    await close();
  }
}

class _Run {
  _Run({
    required this.id,
    required this.nonce,
    required this.filter,
    this.sudoMarker,
    Uint8List? sudoSecret,
    this.authorizeSudoDelivery,
  }) : startMarker = utf8.encode('__CHIYO_START_${nonce}__'),
       endPrefix = utf8.encode('__CHIYO_END_$nonce:'),
       _sudoSecret = sudoSecret;

  final String id;
  final String nonce;
  final CredentialOutputFilter filter;
  final List<int> startMarker;
  final List<int> endPrefix;
  final List<int>? sudoMarker;
  final Future<void> Function()? authorizeSudoDelivery;
  Uint8List? _sudoSecret;
  bool started = false;
  bool sudoDelivered = false;
  Timer? interruptTimer;
  String state = 'accepted';
  int? exitCode;

  Uint8List? takeSudoSecret() {
    final s = _sudoSecret;
    _sudoSecret = null;
    return s;
  }

  void clearSudoSecret() {
    final s = _sudoSecret;
    _sudoSecret = null;
    if (s != null) s.fillRange(0, s.length, 0);
  }

  Map<String, Object?> toJson() => {
    'runId': id,
    'state': state,
    'exitCode': ?exitCode,
  };
}
