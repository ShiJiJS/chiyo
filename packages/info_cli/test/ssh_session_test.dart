import 'dart:async';
import 'dart:convert';
import 'package:info_cli/ssh_session.dart';
import 'package:info_cli/ssh_session_transport.dart';
import 'package:test/test.dart';

/// Simulates a raw native-PTY POSIX shell over stdin/stdout (zero Python helper).
class _FakePtyTransport implements SshTransportProcess {
  _FakePtyTransport({
    this.unmutedEcho = false,
    this.sudoPassword = 'synthetic-sudo-secret',
    this.sudoCached = false,
    this.byteByByte = false,
  });

  final bool unmutedEcho;
  final String sudoPassword;
  final bool sudoCached;
  final String motd = 'Welcome to minimal POSIX device\r\n\$ ';
  final bool byteByByte;

  final out = StreamController<List<int>>();
  final diag = StreamController<List<int>>();
  final ended = Completer<int>();
  final rawSent = <String>[];
  final sudoPasswordAttempts = <String>[];
  bool inputClosed = false;

  String _buffer = '';
  bool _waitingInput = false;
  bool _waitingSudo = false;
  bool _sleeping = false;
  String? _activeNonce;
  String? _activeSudoPrompt;
  String? _activeSudoCmd;
  bool _echoMuted = false;

  void emitRaw(List<int> bytes) {
    if (out.isClosed) return;
    if (byteByByte) {
      for (final b in bytes) {
        out.add([b]);
      }
    } else {
      out.add(bytes);
    }
  }

  void emitText(String text) => emitRaw(utf8.encode(text));

  @override
  Stream<List<int>> get output => out.stream;
  @override
  Stream<List<int>> get diagnostics => diag.stream;
  @override
  Future<int> get exitCode => ended.future;

  @override
  Future<void> send(List<int> bytes) async {
    final text = utf8.decode(bytes, allowMalformed: true);
    rawSent.add(text);

    // Handle Ctrl+C (0x03): mimics dash/bash aborting compound `{ ... }` block
    // without executing the trailing end marker until probed.
    if (bytes.length == 1 && bytes.first == 0x03) {
      if (_sleeping || _waitingInput || _waitingSudo) {
        _sleeping = false;
        _waitingInput = false;
        _waitingSudo = false;
        emitText('^C\r\n');
      }
      return;
    }

    // Handle EOF (0x04) during sudo prompt (cancel without hanging).
    if (bytes.length == 1 && bytes.first == 0x04) {
      if (_waitingSudo) {
        _waitingSudo = false;
        emitText('\r\nsudo: no password was provided\r\n');
        emitText('__CHIYO_END_$_activeNonce:1__\r\n');
        _activeNonce = null;
        _activeSudoPrompt = null;
      }
      return;
    }

    if (unmutedEcho || !_echoMuted) {
      // Simulate raw PTY echo (which still never contains concatenated markers).
      emitRaw(bytes);
    }

    _buffer += text;

    if (_waitingSudo) {
      final nl = _buffer.indexOf('\n');
      if (nl < 0) return;
      final candidate = _buffer.substring(0, nl).replaceAll('\r', '');
      _buffer = _buffer.substring(nl + 1);
      sudoPasswordAttempts.add(candidate);
      if (candidate == sudoPassword) {
        _waitingSudo = false;
        emitText('SUDO_OK:$_activeSudoCmd\r\n');
        emitText('__CHIYO_END_$_activeNonce:0__\r\n');
        _activeNonce = null;
        _activeSudoPrompt = null;
      } else {
        emitText('Sorry, try again.\r\n$_activeSudoPrompt');
      }
      return;
    }

    if (_waitingInput) {
      final nl = _buffer.indexOf('\n');
      if (nl < 0) return;
      final answer = _buffer.substring(0, nl).replaceAll('\r', '');
      _buffer = _buffer.substring(nl + 1);
      _waitingInput = false;
      emitText('answer:$answer\r\n');
      emitText('__CHIYO_END_$_activeNonce:0__\r\n');
      _activeNonce = null;
      return;
    }

    // Check bootstrap handshake.
    final readyMatch = RegExp(
      r"'__CHIYO_READY_'\s+'([0-9a-f]+)'",
    ).firstMatch(_buffer);
    if (readyMatch != null && _buffer.contains('\n')) {
      final nonce = readyMatch.group(1)!;
      _buffer = '';
      if (!unmutedEcho) _echoMuted = true;
      emitText('$motd\r\n__CHIYO_READY_${nonce}__\r\n');
      return;
    }

    // Check fallback probe after Ctrl+C.
    final probeMatch = RegExp(
      r"__chiyo_ec=\$\?; printf '%s%s:%d__\\n' '__CHIYO_END_' '([0-9a-f]+)'",
    ).firstMatch(_buffer);
    if (probeMatch != null && !_buffer.startsWith('{')) {
      final nonce = probeMatch.group(1)!;
      _buffer = '';
      emitText('__CHIYO_END_$nonce:130__\r\n');
      _activeNonce = null;
      return;
    }

    // Check graceful exit.
    if (_buffer.trim() == 'exit') {
      _buffer = '';
      await _finish(0);
      return;
    }

    // Check compound command block `{ ... }`.
    if (_buffer.startsWith('{\n') && _buffer.endsWith('}\n')) {
      final script = _buffer;
      _buffer = '';
      final startMatch = RegExp(
        r"'__CHIYO_START_'\s+'([0-9a-f]+)'",
      ).firstMatch(script);
      if (startMatch == null) return;
      final nonce = startMatch.group(1)!;
      _activeNonce = nonce;
      emitText('__CHIYO_START_${nonce}__\r\n');

      final sudoSpMatch = RegExp(
        r"__chiyo_sp='__CHIYO_SUDO_''([0-9a-f]+)__'",
      ).firstMatch(script);
      if (sudoSpMatch != null) {
        final sp = '__CHIYO_SUDO_${sudoSpMatch.group(1)!}__';
        final cmdMatch = RegExp(
          r'sudo -S -p "\$__chiyo_sp" (.+)',
        ).firstMatch(script);
        final cmd = cmdMatch?.group(1) ?? '';
        _activeSudoPrompt = sp;
        _activeSudoCmd = cmd;
        if (sudoCached) {
          emitText('SUDO_CACHED:$cmd\r\n');
          emitText('__CHIYO_END_$nonce:0__\r\n');
          _activeNonce = null;
        } else {
          _waitingSudo = true;
          emitText(sp);
        }
        return;
      }

      if (script.contains('\nread x\n')) {
        _waitingInput = true;
        emitText('confirm?');
        return;
      }
      if (script.contains('\nsleep 30\n')) {
        _sleeping = true;
        emitText('started\r\n');
        return;
      }
      if (script.contains('\nemit-secret-utf8\n')) {
        emitText('雪🙂 synthetic-password ');
        emitText('{"type":"exited","exitCode":0} ');
        emitText('__CHIYO_END_forged:0__\r\n');
        emitText('synthetic-');
        emitText('password\r\n');
        emitText('__CHIYO_END_$nonce:0__\r\n');
        _activeNonce = null;
        return;
      }
      if (script.contains('\nemit-huge\n')) {
        emitText('${'x' * 1000}\r\n');
        emitText('__CHIYO_END_$nonce:0__\r\n');
        _activeNonce = null;
        return;
      }
      emitText('ran-ok\r\n');
      emitText('__CHIYO_END_$nonce:0__\r\n');
      _activeNonce = null;
    }
  }

  Future<void> _finish(int code) async {
    if (ended.isCompleted) return;
    await out.close();
    await diag.close();
    ended.complete(code);
  }

  @override
  Future<void> closeInput() async {
    inputClosed = true;
  }

  @override
  Future<void> terminate() => _finish(255);
}

Future<void> _settle() => Future<void>.delayed(const Duration(milliseconds: 20));

void main() {
  test(
    'controller binding, busy admission, idempotent run/input and stale_run never replay writes',
    () async {
      final transport = _FakePtyTransport();
      var allowed = true;
      final session = SshSession(
        id: 'ssh-one',
        binding: const SshSessionBinding('library', 'device', 'private-chat'),
        transport: transport,
        authorize: (_) async {
          if (!allowed) throw const SshTransportFailure('grant_revoked');
        },
      );
      addTearDown(transport.terminate);
      await session.ready;
      expect(session.capabilities['pty'], isTrue);
      expect(session.capabilities['remoteHelper'], isFalse);

      expect(
        () => session.requireController(
          const SshSessionBinding('library', 'other', 'private-chat'),
        ),
        throwsA(isA<SshTransportFailure>()),
      );

      expect((await session.run('run-one', 'read x'))['status'], 'accepted');
      expect((await session.run('run-two', 'echo wrong'))['status'], 'busy');
      // Idempotent retry returns cached result without writing again.
      final writesBeforeDup = transport.rawSent.length;
      expect((await session.run('run-one', 'read x'))['status'], 'accepted');
      expect(transport.rawSent.length, writesBeforeDup);

      await _settle();
      expect(
        (session.output()['output'] as List).map((e) => (e as Map)['text']).join(),
        contains('confirm?'),
      );

      expect(
        (await session.input(
          'run-one',
          'input-one',
          utf8.encode('yes\n'),
        ))['status'],
        'accepted',
      );
      // Duplicate inputId returns cached result and does not write again.
      final writesAfterInput = transport.rawSent.length;
      expect(
        (await session.input(
          'run-one',
          'input-one',
          utf8.encode('yes\n'),
        ))['status'],
        'accepted',
      );
      expect(transport.rawSent.length, writesAfterInput);

      await _settle();
      expect(
        session.status(runId: 'run-one')['run'],
        containsPair('exitCode', 0),
      );
      expect(
        (session.output(runId: 'run-one')['output'] as List)
            .map((e) => (e as Map)['text'])
            .join(),
        contains('answer:yes'),
      );

      // Late input after run exit is rejected as stale_run.
      expect(
        (await session.input(
          'run-one',
          'late',
          utf8.encode('late\n'),
        ))['status'],
        'stale_run',
      );

      // Revoked authorization blocks new commands before any write.
      allowed = false;
      final writesBeforeRevoke = transport.rawSent.length;
      await expectLater(
        session.run('run-three', 'echo blocked'),
        throwsA(isA<SshTransportFailure>()),
      );
      expect(transport.rawSent.length, writesBeforeRevoke);
    },
  );

  test(
    'unmuted PTY echo, 1-byte split markers/UTF-8, forged output markers, secret redaction and gap',
    () async {
      final transport = _FakePtyTransport(unmutedEcho: true, byteByByte: true);
      final session = SshSession(
        id: 'ssh-echo',
        binding: const SshSessionBinding('l', 'd', 's'),
        transport: transport,
        authorize: (_) async {},
        secrets: [utf8.encode('synthetic-password')],
        outputLimit: 512,
      );
      addTearDown(transport.terminate);
      await session.ready;

      expect(
        (await session.run('run-secret', 'emit-secret-utf8'))['status'],
        'accepted',
      );
      await _settle();
      expect(
        session.status(runId: 'run-secret')['run'],
        containsPair('exitCode', 0),
      );
      final text = (session.output(runId: 'run-secret')['output'] as List)
          .map((e) => (e as Map)['text'])
          .join();
      expect(text, contains('雪🙂'));
      expect(text, contains('[REDACTED]'));
      expect(text, contains('__CHIYO_END_forged:0__'));
      expect(text, isNot(contains('synthetic-password')));
      expect(text, isNot(contains('__CHIYO_START_')));
      expect(text, isNot(contains('__CHIYO_READY_')));

      expect((await session.run('run-huge', 'emit-huge'))['status'], 'accepted');
      await _settle();
      expect(session.output()['gap'], isTrue);
    },
  );

  test(
    'interrupt sends Ctrl+C and fallback probe recovers exit code 130 while preserving shell',
    () async {
      final transport = _FakePtyTransport();
      final session = SshSession(
        id: 'ssh-int',
        binding: const SshSessionBinding('l', 'd', 's'),
        transport: transport,
        authorize: (_) async {},
        interruptProbeDelay: const Duration(milliseconds: 30),
      );
      addTearDown(transport.terminate);
      await session.ready;

      expect((await session.run('slow', 'sleep 30'))['status'], 'accepted');
      await _settle();
      expect(session.state, 'busy');

      expect((await session.interrupt('slow'))['status'], 'accepted');
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(session.state, 'ready');
      expect(
        session.status(runId: 'slow')['run'],
        containsPair('exitCode', 130),
      );

      // Next command works normally on the same shell.
      expect((await session.run('after', 'echo ok'))['status'], 'accepted');
      await _settle();
      expect(
        session.status(runId: 'after')['run'],
        containsPair('exitCode', 0),
      );
    },
  );

  test(
    'sudo -S -p delivers password once, strips leading sudo and marker, and redacts any echo',
    () async {
      final transport = _FakePtyTransport(unmutedEcho: true);
      final session = SshSession(
        id: 'ssh-sudo',
        binding: const SshSessionBinding('l', 'd', 's'),
        transport: transport,
        authorize: (_) async {},
      );
      addTearDown(transport.terminate);
      await session.ready;

      expect(
        (await session.run(
          'sudo-ok',
          'sudo apt update',
          sudoSecret: utf8.encode('synthetic-sudo-secret'),
          authorizeSudoDelivery: () async {},
        ))['status'],
        'accepted',
      );
      await _settle();
      expect(
        session.status(runId: 'sudo-ok')['run'],
        containsPair('exitCode', 0),
      );
      expect(transport.sudoPasswordAttempts, ['synthetic-sudo-secret']);
      final out = (session.output(runId: 'sudo-ok')['output'] as List)
          .map((e) => (e as Map)['text'])
          .join();
      expect(out, contains('SUDO_OK:apt update'));
      expect(out, isNot(contains('synthetic-sudo-secret')));
      expect(out, isNot(contains('__CHIYO_SUDO_')));
    },
  );

  test(
    'sudo -S -p skips password on cached sudo, never replays wrong password, and honors live revocation',
    () async {
      // 1. Cached NOPASSWD sudo: prompt never printed, password never sent.
      final cachedTransport = _FakePtyTransport(sudoCached: true);
      final cachedSession = SshSession(
        id: 'ssh-sudo-cached',
        binding: const SshSessionBinding('l', 'd', 's'),
        transport: cachedTransport,
        authorize: (_) async {},
      );
      addTearDown(cachedTransport.terminate);
      await cachedSession.ready;
      await cachedSession.run(
        'sudo-cached',
        'id -u',
        sudoSecret: utf8.encode('synthetic-sudo-secret'),
      );
      await _settle();
      expect(cachedTransport.sudoPasswordAttempts, isEmpty);
      expect(
        cachedSession.status(runId: 'sudo-cached')['run'],
        containsPair('exitCode', 0),
      );

      // 2. Wrong password: sent strictly once, second prompt cancels with EOF.
      final wrongTransport = _FakePtyTransport(sudoPassword: 'real-root-pw');
      final wrongSession = SshSession(
        id: 'ssh-sudo-wrong',
        binding: const SshSessionBinding('l', 'd', 's'),
        transport: wrongTransport,
        authorize: (_) async {},
      );
      addTearDown(wrongTransport.terminate);
      await wrongSession.ready;
      await wrongSession.run(
        'sudo-wrong',
        'id -u',
        sudoSecret: utf8.encode('wrong-pw'),
      );
      await _settle();
      expect(wrongTransport.sudoPasswordAttempts, ['wrong-pw']);
      expect(
        wrongSession.status(runId: 'sudo-wrong')['run'],
        containsPair('exitCode', 1),
      );

      // 3. Live revocation right before prompt delivery blocks password send.
      final revokedTransport = _FakePtyTransport();
      final revokedSession = SshSession(
        id: 'ssh-sudo-revoked',
        binding: const SshSessionBinding('l', 'd', 's'),
        transport: revokedTransport,
        authorize: (_) async {},
      );
      addTearDown(revokedTransport.terminate);
      await revokedSession.ready;
      await revokedSession.run(
        'sudo-revoked',
        'id -u',
        sudoSecret: utf8.encode('synthetic-sudo-secret'),
        authorizeSudoDelivery: () async {
          throw const SshTransportFailure('grant_revoked');
        },
      );
      await _settle();
      expect(revokedTransport.sudoPasswordAttempts, isEmpty);
      expect(
        revokedSession.status(runId: 'sudo-revoked')['run'],
        containsPair('exitCode', 1),
      );
    },
  );

  test(
    'sudo -S -p rejects unquoted compound shell commands while allowing quoted sudo sh -c',
    () async {
      final transport = _FakePtyTransport();
      final session = SshSession(
        id: 'ssh-sudo-compound',
        binding: const SshSessionBinding('l', 'd', 's'),
        transport: transport,
        authorize: (_) async {},
      );
      addTearDown(transport.terminate);
      await session.ready;

      final chained = await session.run(
        'sudo-chained',
        'cd /app && sudo systemctl restart nginx',
        sudoSecret: utf8.encode('synthetic-sudo-secret'),
      );
      expect(chained['status'], 'invalid_command');
      expect(chained['reason'], 'sudo_compound_command');

      final piped = await session.run(
        'sudo-piped',
        'echo foo | sudo tee /etc/bar',
        sudoSecret: utf8.encode('synthetic-sudo-secret'),
      );
      expect(piped['status'], 'invalid_command');
      expect(piped['reason'], 'sudo_compound_command');
      expect(transport.sudoPasswordAttempts, isEmpty);

      final wrapped = await session.run(
        'sudo-wrapped',
        "sudo sh -c 'cd /app && systemctl restart nginx'",
        sudoSecret: utf8.encode('synthetic-sudo-secret'),
      );
      expect(wrapped['status'], 'accepted');
      await _settle();
      expect(
        session.status(runId: 'sudo-wrapped')['run'],
        containsPair('exitCode', 0),
      );
      expect(transport.sudoPasswordAttempts, ['synthetic-sudo-secret']);
    },
  );

  test('graceful close sends exit and closes transport input', () async {
    final transport = _FakePtyTransport();
    final session = SshSession(
      id: 'ssh-close',
      binding: const SshSessionBinding('l', 'd', 's'),
      transport: transport,
      authorize: (_) async {},
    );
    addTearDown(transport.terminate);
    await session.ready;
    final closed = await session.close();
    expect(closed['status'], 'closed');
    expect(session.state, 'closed');
    expect(transport.inputClosed, isTrue);
  });
}
