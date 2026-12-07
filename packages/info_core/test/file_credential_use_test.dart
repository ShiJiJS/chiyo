import 'dart:convert';
import 'dart:io';
import 'package:info_core/info_core.dart';
import 'package:test/test.dart';

const syntheticAwsFile =
    '[default]\naws_access_key_id = TEST_ACCESS_ONLY\naws_secret_access_key = SYNTHETIC_NOT_A_REAL_SECRET\n';

Future<(InformationService, String, ManagedCredential)> fileSession({
  String content = syntheticAwsFile,
  MemoryInformationRepository? repository,
}) async {
  final service = InformationService(
    repository: repository ?? MemoryInformationRepository(),
    credentialExecutableInspector: (path, receiver) async =>
        ExecutableIdentity(path, 1, 1, 'sha256:controlled'),
  );
  var credential = await service.owner.createFileCredential(
    name: 'Local test AWS',
    publicPurpose: 'Controlled file use',
    fileName: 'credentials.ini',
    bytes: utf8.encode(content),
  );
  credential = await service.owner.updateCredentialMetadata(
    credential.id,
    credential.revision,
    name: credential.name,
    publicPurpose: credential.publicPurpose,
    privateNote: '',
    suggestedBinding: 'aws_key',
    discoverable: true,
  );
  return (
    service,
    service.agent.openSession('File credential test'),
    credential,
  );
}

CredentialUseInput awsInput(
  ManagedCredential c, {
  int protocolVersion = 2,
  List<Object?>? argv,
  Map<String, Object?>? env,
  String? cwd,
}) => CredentialUseInput.fromJson({
  if (protocolVersion != 1) 'protocolVersion': protocolVersion,
  'command': 'request-use',
  'purpose': 'Run an approved local file operation',
  'credentials': [
    {'alias': 'aws_key', 'credentialId': c.id, 'version': c.version},
  ],
  'launch': {
    'receiver': 'program_file',
    'executable': Platform.resolvedExecutable,
    'argv':
        argv ??
        [
          'ssm',
          'put-parameter',
          '--name',
          '/test/value',
          '--value',
          '{{file:aws_key}}',
          '--type',
          'String',
          '--region',
          'us-east-1',
        ],
    'cwd': cwd ?? Directory.current.path,
    'env':
        env ??
        {
          'AWS_SHARED_CREDENTIALS_FILE': {'file': 'aws_key'},
        },
  },
});

void main() {
  test(
    'owner approves one immutable program file plan without expanding shell placeholders',
    () async {
      final (service, session, c) = await fileSession();
      addTearDown(service.close);
      final directory = await Directory.systemTemp.createTemp('受控 工作目录 ');
      addTearDown(() => directory.delete());
      final request = await service.agent.requestCredentialUse(
        session,
        awsInput(c, cwd: directory.path),
      );
      expect(request.plan.argv[5].value, '{{file:aws_key}}');
      expect(request.plan.argv[5].kind, LaunchValueKind.literal);
      expect(
        request.plan.env['AWS_SHARED_CREDENTIALS_FILE']!.kind,
        LaunchValueKind.file,
      );
      expect(
        CredentialUseRequest.fromJson(request.toJson()).plan.planHash,
        request.plan.planHash,
      );
      expect(
        jsonEncode(request.toJson()),
        isNot(contains('SYNTHETIC_NOT_A_REAL_SECRET')),
      );
      await service.owner.decideCredentialUse(
        request.id,
        approveCredential: true,
      );
      final op = CredentialOperationInput.fromJson({
        'protocolVersion': 2,
        'command': 'run-use',
        'requestId': request.id,
        'operationId': 'file-op-1',
        'launch': request.toRequestInputJson()['launch'],
      });
      final claim = await service.agent.beginCredentialUseOperation(
        session,
        op,
      );
      final material = claim.material!;
      addTearDown(() async {
        await service.agent.reportCredentialExecution(
          CredentialExecutionReport(
            executionId: material.executionId,
            executionCapability: material.executionCapability,
            state: 'prepare_failed',
            errorCode: 'material_prepare_failed',
            finishedAt: DateTime.now().toUtc(),
          ),
        );
        await service.owner.cleanupCredentialExecution(material.executionId);
      });
      expect(material.credentialMaterial.bytes, utf8.encode(syntheticAwsFile));
      expect(material.approvedPlan.planHash, request.plan.planHash);
      final duplicate = await service.agent.beginCredentialUseOperation(
        session,
        op,
      );
      expect(duplicate.newlyClaimed, isFalse);
      expect(duplicate.material, isNull);
    },
    skip: !Platform.isWindows,
  );
}
