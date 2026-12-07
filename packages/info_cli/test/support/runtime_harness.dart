import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:info_cli/agent_client.dart';
import 'package:info_core/info_core.dart';
import 'package:info_core/agent_server.dart';

class RuntimeHarness {
  RuntimeHarness._(
    this.service,
    this.server,
    this.client,
    this.credential,
    this.executablePath,
  );
  final InformationService service;
  final AgentServer server;
  final AgentClient client;
  final ManagedCredential credential;
  final String executablePath;
  static Future<RuntimeHarness> create({
    CredentialProcessStarter? starter,
    String? executablePath,
    List<int>? fileBytes,
    bool inspectTool = false,
    InformationRepository? repository,
    DateTime Function()? clock,
    bool enableReusableCredentialUse = true,
  }) async {
    final exe = File(executablePath ?? Platform.resolvedExecutable);
    final stat = await exe.stat();
    final digest = 'sha256:${sha256.convert(await exe.readAsBytes())}';
    final service = InformationService(
      repository: repository ?? MemoryInformationRepository(),
      clock: clock,
      credentialExecutableInspector: inspectTool
          ? inspectCredentialExecutable
          : (path, receiver) async => ExecutableIdentity(
              path,
              stat.size,
              stat.modified.microsecondsSinceEpoch,
              digest,
            ),
    );
    final server = await AgentServer.start(
      service.agent,
      port: 0,
      enableReusableCredentialUse: enableReusableCredentialUse,
    );
    final client = AgentClient(server.port, credentialProcessStarter: starter);
    var c = fileBytes == null
        ? await service.owner.createStringCredential(
            name: 'Synthetic',
            publicPurpose: '',
            secret: 'synthetic-token',
          )
        : await service.owner.createFileCredential(
            name: 'Synthetic file',
            publicPurpose: '',
            fileName: 'credentials.ini',
            bytes: fileBytes,
          );
    c = await service.owner.updateCredentialMetadata(
      c.id,
      c.revision,
      name: c.name,
      publicPurpose: '',
      privateNote: '',
      suggestedBinding: 'GH_TOKEN',
      discoverable: true,
    );
    await client.execute({
      'command': 'session',
      'chatLabel': 'Controlled runtime',
    });
    return RuntimeHarness._(service, server, client, c, exe.path);
  }

  String get defaultReceiver =>
      credential.form == CredentialForm.file ? 'program_file' : 'program_env';

  Map<String, Object?> launchPlan({
    String? cwd,
    List<Object?>? argv,
    String? receiver,
  }) {
    final selectedReceiver = receiver ?? defaultReceiver;
    return {
      'receiver': selectedReceiver,
      'executable': executablePath,
      'argv':
          argv ??
          (selectedReceiver == 'program_file'
              ? const [
                  {'file': 'token'},
                ]
              : const ['api', 'user']),
      'cwd': cwd ?? Directory.current.path,
      'env': {
        if (selectedReceiver == 'program_file')
          'AWS_SHARED_CREDENTIALS_FILE': {'file': 'token'}
        else if (selectedReceiver == 'program_env')
          'GH_TOKEN': {'secret': 'token'},
      },
    };
  }

  Map<String, Object?> runInput(
    String requestId, {
    String operationId = 'op-1',
    String? cwd,
    List<Object?>? argv,
    String? receiver,
  }) => {
    'protocolVersion': 2,
    'command': 'run-use',
    'requestId': requestId,
    'operationId': operationId,
    'launch': launchPlan(cwd: cwd, argv: argv, receiver: receiver),
  };

  Future<String> approve({
    String? cwd,
    List<Object?>? argv,
    String? receiver,
    int protocolVersion = 2,
    Duration? lifetime = const Duration(minutes: 15),
  }) async {
    final r = await client.execute({
      'command': 'request-use',
      'protocolVersion': protocolVersion,
      'purpose': 'Controlled runtime test',
      'credentials': [
        {'alias': 'token', 'credentialId': credential.id, 'version': 1},
      ],
      'launch': launchPlan(cwd: cwd, argv: argv, receiver: receiver),
    });
    if (r['status'] != 'pending') {
      throw StateError('Controlled plan was rejected');
    }
    final id = r['requestId'] as String;
    await service.owner.decideCredentialUse(
      id,
      approveCredential: true,
      lifetime: lifetime,
    );
    return id;
  }

  Future<void> close() async {
    await client.drainCredentialExecutions();
    for (final execution in service.owner.credentialExecutions.where(
      (e) => e.materialLease != null && e.cleanupState != 'complete',
    )) {
      try {
        await service.owner.cleanupCredentialExecution(execution.id);
      } on CredentialUseFailure {
        /* Preserve any active or unknown test resource. */
      }
    }
    client.close();
    await server.close();
    await service.close();
  }

  /// A target exit is earlier than the end of its whole Windows Job. Poll the
  /// original operation and cleanup endpoint; never start a replacement task.
  Future<Map<String, dynamic>> waitForMaterialCleanup(
    String executionId, {
    String expectedExecutionState = 'exited',
  }) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (true) {
      final status = await client.execute({
        'command': 'execution-status',
        'executionId': executionId,
      });
      if (status['executionState'] != expectedExecutionState) {
        throw StateError('Receiver changed its established result: $status');
      }
      if ({'complete', 'not_needed'}.contains(status['cleanupState'])) {
        return status;
      }
      if (!DateTime.now().isBefore(deadline)) {
        throw StateError('Receiver material did not settle: $status');
      }
      final result = await client.execute({
        'command': 'cleanup-use',
        'executionId': executionId,
      });
      if (result['errorCode'] != null &&
          !{'cleanup_busy', 'cleanup_failed'}.contains(result['errorCode'])) {
        throw StateError('Unexpected material identity failure: $result');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }
}
