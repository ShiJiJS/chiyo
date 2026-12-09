import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:info_cli/browser_fill_types.dart';
import 'package:info_cli/chiyo_cli.dart';
import 'package:info_cli/device_credential_batch_host.dart';
import 'package:info_cli/ssh_session_host.dart';
import 'package:info_cli/ssh_session_transport.dart';
import 'package:info_core/agent_server.dart';
import 'package:info_core/info_core.dart';
import 'package:info_remote/agent_connection.dart';
import 'package:info_remote/app_endpoint.dart';
import 'package:test/test.dart';

class _NoopBrowser implements DeviceCredentialBatchBrowser {
  @override
  Future<BrowserFormInspection> inspect(Map<String, dynamic> locator) async =>
      throw const CredentialUseFailure('browser_unavailable');

  @override
  Future<Map<String, Object?>> fill(
    BrowserFormTarget target,
    List<int> material, {
    required Future<void> Function() beforeDispatch,
  }) async => {'status': 'refused', 'code': 'browser_unavailable'};
}

class _ControllableFocusDriver implements FocusedFillDiscoveryDriver {
  String? refusedCode;
  final application = FocusedFillApplication.fromJson({
    'executable': 'C:/synthetic/gui.exe',
    'sha256': 'b' * 64,
  });

  @override
  Future<FocusedFillTarget> inspectTarget() async {
    if (refusedCode != null) {
      return FocusedFillTarget.refused(refusedCode!);
    }
    return FocusedFillTarget.ready(application);
  }

  @override
  Future<PreparedFocusedFill> prepare(FocusedFillApplication expected) async {
    throw const CredentialUseFailure('unsupported_target');
  }
}

class _ControllableNativeDriver implements NativeFillDriver {
  String? discoverError;
  String? receivedSecret;
  final refs = <(String, String), NativeFillTarget>{};
  final target = NativeFillTarget.fromJson({
    'targetId': 'T' * 32,
    'helperInstanceId': 'H' * 32,
    'platform': Platform.isWindows ? 'windows' : 'macos',
    'application': {
      'executable': Platform.isWindows
          ? r'C:\Program Files\Termius\Termius.exe'
          : '/Applications/Termius.app/Contents/MacOS/Termius',
      'sha256': 'c' * 64,
    },
    'appId': Platform.isWindows
        ? r'C:\Program Files\Termius\Termius.exe'
        : 'com.termius-dmg.mac',
    'appName': 'Termius',
    'windowId': 'W' * 32,
    'windowTitle': 'Connect to server',
    'fieldLabel': 'Password',
    'controlKind': Platform.isWindows
        ? 'windows_uia_password'
        : 'macos_ax_password',
  });

  @override
  Future<List<NativeFillTarget>> discover({
    required String scope,
    required String appId,
    String? windowId,
  }) async {
    if (discoverError != null) {
      throw CredentialUseFailure(discoverError!);
    }
    if (appId != target.appId) return const [];
    refs[(scope, target.targetId)] = target;
    return [target];
  }

  @override
  Future<PreparedNativeFill> prepare({
    required String scope,
    required String targetId,
    NativeFillTarget? expected,
  }) async {
    final found = refs[(scope, targetId)];
    if (found == null) throw const CredentialUseFailure('target_unavailable');
    return _ControllablePreparedNative(this, found);
  }

  @override
  Future<void> release({
    required String scope,
    required String targetId,
  }) async {
    refs.remove((scope, targetId));
  }

  @override
  Future<void> dispose() async {
    refs.clear();
  }
}

class _ControllablePreparedNative implements PreparedNativeFill {
  _ControllablePreparedNative(this.driver, this.target);
  final _ControllableNativeDriver driver;
  @override
  final NativeFillTarget target;

  @override
  Future<NativeFillResult> setValue(
    List<int> utf8Bytes, {
    required Future<void> Function() beforeDispatch,
  }) async {
    await beforeDispatch();
    driver.receivedSecret = utf8.decode(utf8Bytes);
    return const NativeFillResult(NativeFillState.sent);
  }

  @override
  Future<void> close() async {}
}

class _FailingSshLauncher implements SshTransportLauncher {
  _FailingSshLauncher(this.diagnosticText);
  final String diagnosticText;

  @override
  Future<SshTransportProcess> start(SshTransportLaunch launch) async {
    if (Platform.isMacOS) {
      // On macOS, SshSessionHost.onProcessCreated verifies that the broker is
      // its own process group leader via CredentialProcessJob.observe.
      final broker = await Process.start('/usr/bin/python3', const [
        '-c',
        'import os, sys, time; os.setpgid(0, 0); sys.stdout.write("ready\\n"); sys.stdout.flush(); time.sleep(30)',
      ]);
      await broker.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first;
      final identity = CredentialProcessIdentity.capture(broker.pid);
      try {
        await launch.onProcessCreated?.call(
          broker.pid,
          identity?.value ?? 'synthetic-broker-identity',
        );
      } on Object {
        Process.killPid(broker.pid, ProcessSignal.sigkill);
        rethrow;
      } finally {
        identity?.close();
      }
      return _FailingSshTransport(diagnosticText, brokerPid: broker.pid);
    }
    await launch.onProcessCreated?.call(pid, 'synthetic-broker-identity');
    return _FailingSshTransport(diagnosticText);
  }
}

class _FailingSshTransport implements SshTransportProcess {
  _FailingSshTransport(this.diagnosticText, {this.brokerPid}) {
    unawaited(() async {
      diag.add(utf8.encode(diagnosticText));
      await diag.close();
      await out.close();
      if (brokerPid != null) {
        Process.killPid(brokerPid!, ProcessSignal.sigkill);
      }
      if (!ended.isCompleted) ended.complete(255);
    }());
  }

  final String diagnosticText;
  final int? brokerPid;
  final out = StreamController<List<int>>();
  final diag = StreamController<List<int>>();
  final ended = Completer<int>();

  @override
  Stream<List<int>> get output => out.stream;

  @override
  Stream<List<int>> get diagnostics => diag.stream;

  @override
  Future<int> get exitCode => ended.future;

  @override
  Future<void> send(List<int> bytes) async {}

  @override
  Future<void> closeInput() async {}

  @override
  Future<void> terminate() async {
    if (brokerPid != null) {
      Process.killPid(brokerPid!, ProcessSignal.sigkill);
    }
    if (!ended.isCompleted) ended.complete(255);
  }
}

void main() {
  test(
    'isTerminalFillApp recognizes common Windows and macOS terminal emulators without matching GUI apps',
    () {
      for (final terminal in [
        'com.apple.Terminal',
        'com.googlecode.iterm2',
        'dev.warp.warp-stable',
        'com.github.wez.wezterm',
        'org.alacritty',
        'net.kovidgoyal.kitty',
        'com.mitchellh.ghostty',
        r'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe',
        r'C:\Program Files\PowerShell\7\pwsh.exe',
        r'C:\Windows\System32\cmd.exe',
        r'C:\Users\alice\AppData\Local\Microsoft\WindowsApps\wt.exe',
        'WindowsTerminal.exe',
      ]) {
        expect(isTerminalFillApp(terminal), isTrue, reason: terminal);
      }

      for (final guiApp in [
        null,
        '',
        'com.termius-dmg.mac',
        'com.1password.1password',
        r'C:\Program Files\PuTTY\putty.exe',
        r'C:\Program Files\DBeaver\dbeaver.exe',
      ]) {
        expect(isTerminalFillApp(guiApp), isFalse, reason: '$guiApp');
      }
    },
  );

  test(
    'chiyoProtocolFailureMessage and chiyoProtocolFailureGuidance distinguish password vs publickey and fill focus/native/lock errors',
    () {
      final terminalMsg = chiyoProtocolFailureMessage(
        commandPath: 'fill targets',
        code: 'unsupported_target',
        exitCode: 2,
        viaOption: 'native',
        appOption: 'com.apple.Terminal',
      );
      expect(terminalMsg, contains('chiyo ssh'));
      expect(terminalMsg, contains('chiyo exec'));
      expect(terminalMsg, contains('chiyo credentials reveal'));
      expect(terminalMsg, contains('私钥文件不支持读取原文'));

      final focusUnsupported = chiyoProtocolFailureMessage(
        commandPath: 'fill request',
        code: 'unsupported_target',
        exitCode: 2,
        viaOption: 'focus',
      );
      expect(focusUnsupported, contains('普通黑框终端请改用 chiyo ssh 或 chiyo exec'));
      expect(focusUnsupported, contains('chiyo credentials reveal'));

      final locked = chiyoProtocolFailureMessage(
        commandPath: 'fill run',
        code: 'desktop_locked',
        exitCode: 2,
      );
      expect(locked, contains('锁屏'));

      final focusChanged = chiyoProtocolFailureMessage(
        commandPath: 'fill run',
        code: 'focus_changed',
        exitCode: 2,
      );
      expect(focusChanged, contains('焦点已变化'));

      final accessDenied = chiyoProtocolFailureMessage(
        commandPath: 'fill targets',
        code: 'access_denied',
        exitCode: 3,
      );
      expect(accessDenied, contains('辅助功能'));
      expect(accessDenied, contains('设置 → 凭据填写'));
      expect(accessDenied, contains('chiyo credentials reveal'));

      final sshPwdGuidance = chiyoProtocolFailureGuidance(
        commandPath: 'ssh open',
        code: 'session_lost',
        exitCode: 7,
        data: const {
          'cause': 'ssh_login_challenge_repeated',
          'authentication': 'password',
        },
      );
      expect(sshPwdGuidance['revealEligible'], isTrue);
      expect(sshPwdGuidance['hint'], contains('credentials reveal'));

      final sshKeyGuidance = chiyoProtocolFailureGuidance(
        commandPath: 'ssh open',
        code: 'session_lost',
        exitCode: 7,
        data: const {
          'cause': 'remote_capability_unavailable',
          'authentication': 'publickey',
        },
      );
      expect(sshKeyGuidance['revealEligible'], isFalse);
      expect(sshKeyGuidance['hint'], contains('不支持读取原文'));

      final sshKeyMsg = chiyoProtocolFailureMessage(
        commandPath: 'ssh open',
        code: 'session_lost',
        exitCode: 7,
        data: const {
          'cause': 'remote_capability_unavailable',
          'authentication': 'publickey',
        },
      );
      expect(sshKeyMsg, contains('无口令私钥'));
      expect(sshKeyMsg, contains('不支持读取原文'));
      expect(sshKeyMsg, isNot(contains('询问是否申请 chiyo credentials reveal')));

      final sudoCompoundMsg = chiyoProtocolFailureMessage(
        commandPath: 'ssh run',
        code: 'invalid_command',
        exitCode: 2,
        data: const {'reason': 'sudo_compound_command'},
      );
      expect(sudoCompoundMsg, contains('单条待提权命令'));
      expect(sudoCompoundMsg, contains("sudo sh -c '...'"));

      final sudoCompoundGuidance = chiyoProtocolFailureGuidance(
        commandPath: 'ssh run',
        code: 'invalid_command',
        exitCode: 2,
        data: const {'reason': 'sudo_compound_command'},
      );
      expect(sudoCompoundGuidance['hint'], contains('单条待提权命令'));

      final platformMsg = chiyoProtocolFailureMessage(
        commandPath: 'exec run',
        code: 'unsupported_platform',
        exitCode: 3,
      );
      expect(platformMsg, contains('当前操作系统暂不支持本机凭据执行宿主'));
    },
  );

  test(
    'CLI help exposes reveal fallback and fill terminal guidance offline',
    () async {
      final revealHelp = await ChiyoCli().run([
        'credentials',
        'reveal',
        '--help',
      ]);
      expect(revealHelp.exitCode, 0);
      expect(revealHelp.render(), contains('字符串凭据'));
      expect(revealHelp.render(), contains('私钥文件不可读原文'));

      final fillHelp = await ChiyoCli().run(['fill', '--help']);
      expect(fillHelp.exitCode, 0);
      expect(fillHelp.render(), contains('普通黑框终端请改用 ssh 或 exec'));

      final fillTargetsHelp = await ChiyoCli().run([
        'fill',
        'targets',
        '--help',
      ]);
      expect(fillTargetsHelp.exitCode, 0);
      expect(fillTargetsHelp.render(), contains('不适用于黑框终端'));
    },
  );

  test(
    'E2E T1 App Hub + chiyo fill: terminal redirect hints, access_denied/unsupported_target/focus guidance, and native fill happy path',
    () async {
      final root = await Directory.systemTemp.createTemp('chiyo-t9-fill-e2e-');
      final service = InformationService(
        repository: MemoryInformationRepository(),
      );
      final appToken = '${'A' * 22}.${'B' * 43}';
      const libraryId = 'synthetic-library-t9fill';
      final server = await AgentServer.start(
        service.agent,
        port: 0,
        connectionToken: appToken,
        libraryId: libraryId,
        enableReusableCredentialUse: true,
        enableFocusedFill: true,
        enableCredentialBatches: true,
      );
      await AppEndpointStore(root.path).publish(
        AppEndpoint(
          port: server.port,
          pid: pid,
          token: appToken,
          libraryId: libraryId,
        ),
      );
      final focusDriver = _ControllableFocusDriver();
      final nativeDriver = _ControllableNativeDriver();
      final batchHost = await DeviceCredentialBatchHost.start(
        directory: root,
        driver: focusDriver,
        nativeDriver: nativeDriver,
        browser: _NoopBrowser(),
      );
      addTearDown(() async {
        await batchHost.close();
        await server.close();
        await service.close();
        await root.delete(recursive: true);
      });

      var cred = await service.owner.createStringCredential(
        name: 'GUI 登录密码',
        publicPurpose: '图形 SSH 客户端',
        secret: 'SYNTHETIC-GUI-SECRET-T9',
      );
      cred = await service.owner.updateCredentialMetadata(
        cred.id,
        cred.revision,
        name: cred.name,
        publicPurpose: cred.publicPurpose,
        privateNote: '',
        suggestedBinding: 'password',
        discoverable: true,
      );

      final baseEnv = {
        'CHIYO_CONNECTION_DIRECTORY': root.path,
        'CHIYO_STATE_DIR': '${root.path}/state',
      };
      final started = await ChiyoCli(environment: baseEnv).run([
        'chat',
        'start',
        '--agent',
        'T9 Agent',
        '--label',
        'Fill E2E',
        '--json',
      ]);
      expect(started.exitCode, 0, reason: started.render());
      final sessionToken =
          (started.output['data'] as Map)['sessionToken'] as String;
      Future<ChiyoRunResult> runCli(List<String> args) => ChiyoCli(
        environment: {...baseEnv, 'CHIYO_SESSION_TOKEN': sessionToken},
      ).run([...args, '--json']);

      // 1. Empty target scan on a terminal emulator attaches redirect hint.
      final termEmpty = await runCli([
        'fill',
        'targets',
        '--via',
        'native',
        '--app',
        'com.apple.Terminal',
      ]);
      expect(termEmpty.exitCode, 0, reason: termEmpty.render());
      final termData = termEmpty.output['data'] as Map;
      expect(termData['targets'], isEmpty);
      expect(termData['hint'], contains('chiyo ssh'));
      expect(termData['hint'], contains('chiyo exec'));
      expect(termData['hint'], contains('credentials reveal'));

      // 2. Native driver throws unsupported_target for Windows Terminal.
      nativeDriver.discoverError = 'unsupported_target';
      final wtErr = await runCli([
        'fill',
        'targets',
        '--via',
        'native',
        '--app',
        r'C:\Users\alice\AppData\Local\Microsoft\WindowsApps\wt.exe',
      ]);
      expect(wtErr.exitCode, 2, reason: wtErr.render());
      final wtError = wtErr.output['error'] as Map;
      expect(wtError['code'], 'unsupported_target');
      expect(wtError['message'], contains('普通命令行终端'));
      expect(wtError['message'], contains('chiyo ssh'));
      expect((wtErr.output['data'] as Map)['revealEligible'], isTrue);

      // 3. Native driver throws access_denied (e.g. macOS Accessibility disabled).
      nativeDriver.discoverError = 'access_denied';
      final axErr = await runCli([
        'fill',
        'targets',
        '--via',
        'native',
        '--app',
        nativeDriver.target.appId,
      ]);
      expect(axErr.exitCode, 3, reason: axErr.render());
      final axError = axErr.output['error'] as Map;
      expect(axError['code'], 'access_denied');
      expect(axError['message'], contains('辅助功能'));
      expect(axError['message'], contains('credentials reveal'));
      expect((axErr.output['data'] as Map)['revealEligible'], isTrue);

      // 4. Focus fill against a non-password control (e.g. black-box terminal).
      nativeDriver.discoverError = null;
      focusDriver.refusedCode = 'unsupported_target';
      final focusErr = await runCli([
        'fill',
        'request',
        '--via',
        'focus',
        '--credential',
        cred.id,
        '--purpose',
        '前台填表测试',
        '--operation',
        'focus-term-1',
      ]);
      expect(focusErr.exitCode, 2, reason: focusErr.render());
      expect((focusErr.output['error'] as Map)['code'], 'unsupported_target');
      expect(
        (focusErr.output['error'] as Map)['message'],
        contains('普通黑框终端请改用 chiyo ssh 或 chiyo exec'),
      );
      expect((focusErr.output['data'] as Map)['revealEligible'], isTrue);

      // 5. Happy path: native discover -> request -> approve -> run -> filled.
      final found = await runCli([
        'fill',
        'targets',
        '--via',
        'native',
        '--app',
        nativeDriver.target.appId,
      ]);
      expect(found.exitCode, 0, reason: found.render());
      final targets = (found.output['data'] as Map)['targets'] as List;
      expect(targets, hasLength(1));
      final targetId = (targets.single as Map)['targetId'] as String;

      final reqRes = await runCli([
        'fill',
        'request',
        '--via',
        'native',
        '--target',
        targetId,
        '--credential',
        cred.id,
        '--title',
        '登录图形客户端',
        '--summary',
        '向 Termius 原生密码框填写登录密码',
        '--operation',
        'native-req-1',
      ]);
      expect(reqRes.exitCode, 0, reason: reqRes.render());
      final requestId = (reqRes.output['data'] as Map)['requestId'] as String;
      await service.owner.decideCredentialBatch(
        requestId,
        operationId: 'approve-native-1',
        revision: 1,
        approvedItems: const ['b1'],
      );

      final runRes = await runCli([
        'fill',
        'run',
        '--request',
        requestId,
        '--operation',
        'native-run-1',
      ]);
      expect(runRes.exitCode, 0, reason: runRes.render());
      expect(runRes.render(), isNot(contains('SYNTHETIC-GUI-SECRET-T9')));

      final deadline = DateTime.now().add(const Duration(seconds: 5));
      Map<String, dynamic>? finalOp;
      while (DateTime.now().isBefore(deadline)) {
        final show = await runCli(['operations', 'show', 'native-run-1']);
        final op = show.output['data'] as Map<String, dynamic>;
        if (op['executionState'] == 'filled') {
          finalOp = op;
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(finalOp, isNotNull);
      expect(nativeDriver.receivedSecret, 'SYNTHETIC-GUI-SECRET-T9');
    },
  );

  test(
    'E2E T8/T9 reveal & discoverable boundaries: hidden credentials guide user, file credentials refuse reveal, string reveal requires approval and never replays',
    () async {
      final root = await Directory.systemTemp.createTemp('chiyo-t8-reveal-');
      final service = InformationService(
        repository: MemoryInformationRepository(),
      );
      final appToken = '${'C' * 22}.${'D' * 43}';
      const libraryId = 'synthetic-library-t8rev';
      final server = await AgentServer.start(
        service.agent,
        port: 0,
        connectionToken: appToken,
        libraryId: libraryId,
        enableReusableCredentialUse: true,
        enableCredentialBatches: true,
      );
      await AppEndpointStore(root.path).publish(
        AppEndpoint(
          port: server.port,
          pid: pid,
          token: appToken,
          libraryId: libraryId,
        ),
      );
      addTearDown(() async {
        await server.close();
        await service.close();
        await root.delete(recursive: true);
      });

      final hiddenCred = await service.owner.createStringCredential(
        name: '隐藏密码',
        publicPurpose: '默认未开启可发现',
        secret: 'SYNTHETIC-HIDDEN-SECRET',
      );
      var keyCred = await service.owner.createFileCredential(
        name: '生产 SSH 私钥',
        publicPurpose: '私钥文件不可读原文',
        fileName: 'id_ed25519',
        bytes: utf8.encode('SYNTHETIC-PRIVATE-KEY-NEVER-REVEALED'),
      );
      keyCred = await service.owner.updateCredentialMetadata(
        keyCred.id,
        keyCred.revision,
        name: keyCred.name,
        publicPurpose: keyCred.publicPurpose,
        privateNote: '',
        suggestedBinding: 'CREDENTIAL_FILE',
        discoverable: true,
      );
      var pwdCred = await service.owner.createStringCredential(
        name: '服务器密码',
        publicPurpose: '兜底测试密码',
        secret: 'SYNTHETIC-REVEAL-PASSWORD',
      );
      pwdCred = await service.owner.updateCredentialMetadata(
        pwdCred.id,
        pwdCred.revision,
        name: pwdCred.name,
        publicPurpose: pwdCred.publicPurpose,
        privateNote: '',
        suggestedBinding: 'PASSWORD',
        discoverable: true,
      );

      final baseEnv = {
        'CHIYO_CONNECTION_DIRECTORY': root.path,
        'CHIYO_STATE_DIR': '${root.path}/state',
      };
      final started = await ChiyoCli(environment: baseEnv).run([
        'chat',
        'start',
        '--agent',
        'T8 Agent',
        '--label',
        'Reveal E2E',
        '--json',
      ]);
      expect(started.exitCode, 0, reason: started.render());
      final sessionToken =
          (started.output['data'] as Map)['sessionToken'] as String;
      Future<ChiyoRunResult> runCli(List<String> args) => ChiyoCli(
        environment: {...baseEnv, 'CHIYO_SESSION_TOKEN': sessionToken},
      ).run([...args, '--json']);

      // 1. Hidden credential is absent from catalog and gives clear discoverable hint.
      final listed = await runCli(['credentials', 'list']);
      expect(listed.exitCode, 0);
      final listedIds = ((listed.output['data'] as Map)['credentials'] as List)
          .map((e) => (e as Map)['credentialId'])
          .toList();
      expect(listedIds, isNot(contains(hiddenCred.id)));
      expect(listedIds, containsAll([keyCred.id, pwdCred.id]));

      final hiddenNoVer = await runCli([
        'credentials',
        'reveal',
        'request',
        '--credential',
        hiddenCred.id,
        '--purpose',
        '测试未勾选可发现',
        '--reason',
        '自动方式不可用',
      ]);
      expect(hiddenNoVer.exitCode, 2);
      expect(
        (hiddenNoVer.output['error'] as Map)['message'],
        contains('允许 AI 发现并申请使用'),
      );

      final hiddenWithVer = await runCli([
        'credentials',
        'reveal',
        'request',
        '--credential',
        hiddenCred.id,
        '--version',
        '1',
        '--purpose',
        '测试已知ID与版本',
        '--reason',
        '自动方式不可用',
      ]);
      expect(hiddenWithVer.exitCode, 2);
      expect((hiddenWithVer.output['error'] as Map)['code'], 'invalid_reference');
      expect((hiddenWithVer.output['data'] as Map)['revealEligible'], isFalse);

      // 2. File credential (SSH private key) refuses reveal both without and with --version.
      final keyNoVer = await runCli([
        'credentials',
        'reveal',
        'request',
        '--credential',
        keyCred.id,
        '--purpose',
        '尝试读取私钥',
        '--reason',
        '自动方式不可用',
      ]);
      expect(keyNoVer.exitCode, 2);
      expect((keyNoVer.output['error'] as Map)['code'], 'invalid_reference');
      expect(
        (keyNoVer.output['error'] as Map)['message'],
        contains('文件类型凭据（如 SSH 私钥）不支持读取原文'),
      );
      expect(keyNoVer.render(), isNot(contains('SYNTHETIC-PRIVATE-KEY')));

      final keyWithVer = await runCli([
        'credentials',
        'reveal',
        'request',
        '--credential',
        keyCred.id,
        '--version',
        '1',
        '--purpose',
        '尝试带版本号读取私钥',
        '--reason',
        '自动方式不可用',
      ]);
      expect(keyWithVer.exitCode, 2);
      expect((keyWithVer.output['error'] as Map)['code'], 'invalid_reference');
      expect(
        (keyWithVer.output['error'] as Map)['message'],
        contains('文件类型凭据如 SSH 私钥不允许读取原文'),
      );
      expect((keyWithVer.output['data'] as Map)['revealEligible'], isFalse);
      expect(keyWithVer.render(), isNot(contains('SYNTHETIC-PRIVATE-KEY')));

      // 3. String credential full reveal flow: request -> refused before approval -> approve -> read -> no replay.
      final req = await runCli([
        'credentials',
        'reveal',
        'request',
        '--credential',
        pwdCred.id,
        '--purpose',
        '自动方式均不可用，经用户同意读取密码原文',
        '--reason',
        '目标设备要求人工交互且无原生密码框',
        '--operation',
        'rev-req-1',
      ]);
      expect(req.exitCode, 0, reason: req.render());
      expect(req.render(), isNot(contains('SYNTHETIC-REVEAL-PASSWORD')));
      final requestId = (req.output['data'] as Map)['requestId'] as String;

      final beforeApprove = await runCli([
        'credentials',
        'reveal',
        'read',
        '--request',
        requestId,
        '--operation',
        'rev-read-early',
      ]);
      expect(beforeApprove.exitCode, 4);
      expect(beforeApprove.render(), isNot(contains('SYNTHETIC-REVEAL-PASSWORD')));

      await service.owner.decideCredentialUse(
        requestId,
        approveCredential: true,
      );

      final readOnce = await runCli([
        'credentials',
        'reveal',
        'read',
        '--request',
        requestId,
        '--operation',
        'rev-read-1',
      ]);
      expect(readOnce.exitCode, 0, reason: readOnce.render());
      expect(
        (readOnce.output['data'] as Map)['secret'],
        'SYNTHETIC-REVEAL-PASSWORD',
      );

      // Replaying the same read operation queries audit and never re-delivers plaintext.
      final replay = await runCli([
        'credentials',
        'reveal',
        'read',
        '--request',
        requestId,
        '--operation',
        'rev-read-1',
      ]);
      expect(replay.exitCode, 7);
      expect((replay.output['data'] as Map)['secretReturned'], isFalse);
      expect(replay.render(), isNot(contains('SYNTHETIC-REVEAL-PASSWORD')));
    },
  );

  test(
    'E2E SshSessionHost surfaces authentication type on session_lost so CLI differentiates password (revealEligible=true) vs publickey (revealEligible=false)',
    () async {
      final root = await Directory.systemTemp.createTemp('chiyo-t8-ssh-auth-');
      final service = InformationService(
        repository: MemoryInformationRepository(),
      );
      final appToken = '${'E' * 22}.${'F' * 43}';
      const libraryId = 'synthetic-library-t8ssh';
      final server = await AgentServer.start(
        service.agent,
        port: 0,
        connectionToken: appToken,
        libraryId: libraryId,
        enableReusableCredentialUse: true,
        enableCredentialBatches: true,
      );
      await service.owner.setSshAllowLocalKnownHosts(true);
      final profile = AgentConnectionProfile.local(
        port: server.port,
        deviceToken: appToken,
        libraryId: libraryId,
      );
      final session = service.agent.openSession('T8 SSH Auth Differentiation');

      var pwdCred = await service.owner.createStringCredential(
        name: 'SSH 密码',
        publicPurpose: 'password auth',
        secret: 'SYNTHETIC-SSH-PWD',
      );
      pwdCred = await service.owner.updateCredentialMetadata(
        pwdCred.id,
        pwdCred.revision,
        name: pwdCred.name,
        publicPurpose: pwdCred.publicPurpose,
        privateNote: '',
        suggestedBinding: 'password',
        discoverable: true,
      );
      var keyCred = await service.owner.createFileCredential(
        name: 'SSH 私钥',
        publicPurpose: 'publickey auth',
        fileName: 'id_ed25519',
        bytes: utf8.encode('SYNTHETIC-SSH-PRIVATE-KEY'),
      );
      keyCred = await service.owner.updateCredentialMetadata(
        keyCred.id,
        keyCred.revision,
        name: keyCred.name,
        publicPurpose: keyCred.publicPurpose,
        privateNote: '',
        suggestedBinding: 'CREDENTIAL_FILE',
        discoverable: true,
      );

      final fakeSshExe = File('${root.path}/fake-ssh');
      await fakeSshExe.writeAsString('stub');

      final pwdHost = SshSessionHost(
        profile,
        Directory('${root.path}/pwd-host'),
        launcher: _FailingSshLauncher('ssh_login_challenge_repeated\r\n'),
        sshExecutable: fakeSshExe.absolute.path,
      );
      final keyHost = SshSessionHost(
        profile,
        Directory('${root.path}/key-host'),
        launcher: _FailingSshLauncher('Permission denied (publickey).\r\n'),
        sshExecutable: fakeSshExe.absolute.path,
      );
      addTearDown(() async {
        await pwdHost.close();
        await keyHost.close();
        await server.close();
        await service.close();
        await root.delete(recursive: true);
      });

      // Password SSH request + approval + failed open.
      final pwdReq = await service.agent.requestCredentialBatch(
        session,
        'E' * 22,
        CredentialBatchInput.fromJson({
          'protocolVersion': 3,
          'purpose': 'Password SSH test',
          'items': [
            {
              'credentialId': pwdCred.id,
              'version': pwdCred.version,
              'destination': {
                'via': 'ssh',
                'target': SshSessionTarget(
                  host: '203.0.113.10',
                  port: 22,
                  user: 'deploy',
                  authentication: 'password',
                  credentialUse: 'login',
                  validity: 'session',
                ).toJson(),
              },
            },
          ],
        }),
        operationId: 'ssh-pwd-req',
      );
      await service.owner.decideCredentialBatch(
        pwdReq.id,
        operationId: 'approve-pwd-ssh',
        revision: pwdReq.revision,
        approvedItems: pwdReq.items.map((i) => i.id),
        lifetime: null,
      );
      final pwdOpen = await pwdHost.execute(session, {
        'command': 'ssh-open',
        'requestId': pwdReq.id,
        'operationId': 'ssh-pwd-open',
      });
      expect(pwdOpen['status'], 'session_lost');
      expect(pwdOpen['authentication'], 'password');
      expect(pwdOpen['cause'], 'ssh_login_challenge_repeated');
      final pwdGuidance = chiyoProtocolFailureGuidance(
        commandPath: 'ssh open',
        code: 'session_lost',
        exitCode: 7,
        data: pwdOpen,
      );
      expect(pwdGuidance['revealEligible'], isTrue);
      expect(
        chiyoProtocolFailureMessage(
          commandPath: 'ssh open',
          code: 'session_lost',
          exitCode: 7,
          data: pwdOpen,
        ),
        contains('chiyo credentials reveal'),
      );

      // Publickey SSH request + approval + failed open.
      final keyReq = await service.agent.requestCredentialBatch(
        session,
        'E' * 22,
        CredentialBatchInput.fromJson({
          'protocolVersion': 3,
          'purpose': 'Publickey SSH test',
          'items': [
            {
              'credentialId': keyCred.id,
              'version': keyCred.version,
              'destination': {
                'via': 'ssh',
                'target': SshSessionTarget(
                  host: '203.0.113.11',
                  port: 22,
                  user: 'deploy',
                  authentication: 'publickey',
                  credentialUse: 'login',
                  validity: 'session',
                ).toJson(),
              },
            },
          ],
        }),
        operationId: 'ssh-key-req',
      );
      await service.owner.decideCredentialBatch(
        keyReq.id,
        operationId: 'approve-key-ssh',
        revision: keyReq.revision,
        approvedItems: keyReq.items.map((i) => i.id),
        lifetime: null,
      );
      final keyOpen = await keyHost.execute(session, {
        'command': 'ssh-open',
        'requestId': keyReq.id,
        'operationId': 'ssh-key-open',
      });
      expect(keyOpen['status'], 'session_lost');
      expect(keyOpen['authentication'], 'publickey');
      expect(keyOpen['cause'], 'remote_capability_unavailable');
      final keyGuidance = chiyoProtocolFailureGuidance(
        commandPath: 'ssh open',
        code: 'session_lost',
        exitCode: 7,
        data: keyOpen,
      );
      expect(keyGuidance['revealEligible'], isFalse);
      final keyMsg = chiyoProtocolFailureMessage(
        commandPath: 'ssh open',
        code: 'session_lost',
        exitCode: 7,
        data: keyOpen,
      );
      expect(keyMsg, contains('不支持读取原文'));
      expect(keyMsg, isNot(contains('询问是否申请 chiyo credentials reveal')));
    },
  );

  test(
    'bundled agent-info-access Skill and docs/cli.md stay synchronized with T1-T9',
    () async {
      final root = Directory('../../integrations/skills/agent-info-access');
      expect(root.existsSync(), isTrue);
      final skill = await File('${root.path}/SKILL.md').readAsString();
      final credUse = await File(
        '${root.path}/references/credential-use.md',
      ).readAsString();
      final sshDoc = await File(
        '${root.path}/references/ssh-sessions.md',
      ).readAsString();
      final remoteDoc = await File(
        '${root.path}/references/remote-connection.md',
      ).readAsString();
      final cliDoc = await File('../../docs/cli.md').readAsString();

      expect(skill, contains('chiyo ssh'));
      expect(skill, contains('chiyo exec'));
      expect(skill, contains('chiyo fill'));
      expect(skill, contains('chiyo credentials reveal request'));
      expect(skill, contains('私钥文件不可读原文'));

      expect(credUse, isNot(contains('ssh_identity')));
      expect(credUse, isNot(contains('gh_token')));
      expect(credUse, isNot(contains('aws_shared_credentials')));
      expect(credUse, contains('不再冻结可执行文件 SHA-256'));
      expect(credUse, contains('直接读取密码原文（兜底决策规则）'));
      expect(credUse, contains('辅助功能'));

      expect(sshDoc, isNot(contains('chiyo_sudo')));
      expect(sshDoc, isNot(contains('terminal_descendants_active')));
      expect(sshDoc, contains('无需 Python 3'));
      expect(sshDoc, contains('ProxyJump'));
      expect(sshDoc, contains('keyboard-interactive'));
      expect(sshDoc, contains('sudo -S -p'));
      expect(sshDoc, contains('只传单条待提权命令'));
      expect(sshDoc, contains('sudo sh -c'));
      expect(sshDoc, contains('同时信任本机连过的 SSH 服务器'));
      expect(sshDoc, contains('chiyo credentials reveal request'));

      expect(remoteDoc, contains('CHIYO_SESSION_TOKEN'));
      expect(remoteDoc, contains('app_not_running'));

      expect(cliDoc, isNot(contains('--context-out')));
      expect(cliDoc, isNot(contains('ssh_identity')));
      expect(cliDoc, isNot(contains('gh_token')));
      expect(cliDoc, isNot(contains('aws_shared_credentials')));
      expect(cliDoc, isNot(contains('integrations/codex/skills/')));
      expect(cliDoc, contains('CHIYO_SESSION_TOKEN'));
      expect(cliDoc, contains('schemaVersion: 3'));
      expect(cliDoc, contains('chiyo credentials reveal request'));
    },
  );
}
