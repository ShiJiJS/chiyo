import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:info_core/agent_server.dart';
import 'package:info_core/info_core.dart';
import 'package:info_remote/agent_connection.dart';
import 'package:info_remote/app_endpoint.dart';
import 'package:info_remote/owner_client.dart';
import 'package:info_server/mounted_database_key_store.dart';
import 'package:info_server/online_server.dart';
import 'package:info_server/owner_authentication.dart';
import 'package:info_server/server_configuration.dart';
import 'package:info_storage/info_storage.dart';
import 'package:info_workspace/host_transport.dart';
import 'package:info_workspace/workspace_source.dart';
import 'tls_fixture.dart';

class DeviceCredentialFixture {
  DeviceCredentialFixture(
    this.root,
    this.tls,
    this.trust,
    this.token,
    this.certificate,
    this.clock,
  );
  final Directory root;
  final SecurityContext tls, trust;
  final String token, certificate;
  final DateTime Function()? clock;
  late EncryptedInformationRepository repo;
  late OnlineInformationRuntime runtime;
  late OnlineServer server;
  late OwnerClient owner;
  OwnerClient? proxyOwner;
  final appServers = <AgentServer>[];
  final endpoints = <AppEndpoint>[];
  final profiles = <AgentConnectionProfile>[];
  final agents = <AgentConnection>[];
  final _localServices = <InformationService>[];
  HttpServer? proxy;
  HttpClient? upstream;
  int claimPosts = 0;
  bool replicationEnabled = false;
  bool connectionSetup = false;
  String? connectionPassword;
  DatabaseKeyStore? _testKeys;
  DatabaseKeyStore get databaseKeys =>
      _testKeys ?? MountedDatabaseKeyStore('${root.path}/secrets/database.key');
  Future<void> importHostTrust(List<int> bytes) async {
    final upload = await owner.request('POST', '/v1/owner/ssh-hosts/inputs', {
      'version': 1,
      'operationId': 'fixture-ssh-trust',
      'name': 'synthetic-known_hosts',
      'bytes': base64Encode(bytes),
    });
    final file = hostFileFromJson(upload['file']);
    final preview = await owner.request(
      'GET',
      '/v1/owner/ssh-hosts/previews/${file.selectionId}',
    );
    final change = WorkspaceHostImportChange(
      'fixture-import-ssh-trust',
      hostImportPreviewFromJson(preview['preview']),
    );
    final receipt = hostImportReceiptFromJson(
      await owner.request(
        'POST',
        '/v1/owner/ssh-hosts/imports',
        hostImportChangeToJson(change),
      ),
    );
    if (!receipt.matches(change))
      throw StateError('Synthetic SSH trust receipt mismatch');
  }

  static Future<DeviceCredentialFixture> create({
    bool loseFirstClaim = false,
    String? loseFirstPath,
    bool replication = false,
    bool connectionSetup = false,
    String? connectionPassword,
    DateTime Function()? clock,
  }) async {
    final root = await Directory.systemTemp.createTemp(
      'device-credential-operation-',
    );
    // Windows client tests use an isolated, real DPAPI key provider. The
    // production NAS mounted-key provider remains restricted to POSIX hosts.
    final DatabaseKeyStore? testKeys = Platform.isWindows
        ? WindowsDatabaseKeyStore(
            '${root.path}/fixture-key.dpapi',
            privateFile: true,
          )
        : null;
    if (testKeys == null) await initializeServerSecrets('${root.path}/secrets');
    final files = await createTlsFixture(root);
    final tls = SecurityContext()
      ..useCertificateChain(files.certificate)
      ..usePrivateKey(files.privateKey);
    final trust = SecurityContext(withTrustedRoots: false)
      ..setTrustedCertificates(files.ca);
    final token = base64Url
        .encode(
          testKeys == null
              ? await File('${root.path}/secrets/owner.token').readAsBytes()
              : List.generate(32, (_) => Random.secure().nextInt(256)),
        )
        .replaceAll('=', '');
    final f = DeviceCredentialFixture(
      root,
      tls,
      trust,
      token,
      await File(files.ca).readAsString(),
      clock,
    );
    f.replicationEnabled = replication;
    f.connectionSetup = connectionSetup || connectionPassword != null;
    f.connectionPassword = connectionPassword;
    f._testKeys = testKeys;
    await f.open();
    if (loseFirstClaim || loseFirstPath != null) {
      await f._proxy(loseFirstPath);
      f.proxyOwner = await OwnerClient.connect(
        address: Uri.parse('https://127.0.0.1:${f.proxy!.port}'),
        token: token,
        trust: trust,
      );
    }
    String randomSegment(int length) => base64Url
        .encode(List.generate(length, (_) => Random.secure().nextInt(256)))
        .replaceAll('=', '');
    for (var i = 0; i < 2; i++) {
      final localService = InformationService.fictional();
      f._localServices.add(localService);
      final appToken = '${randomSegment(16)}.${randomSegment(32)}';
      final deviceId = appToken.split('.').first;
      final appServer = await AgentServer.start(
        localService.agent,
        port: 0,
        connectionToken: appToken,
        libraryId: f.owner.serverId,
        enableReusableCredentialUse: true,
        enableFocusedFill: true,
        enableInformationFiles: true,
        enableCredentialBatches: true,
        modeInfo: () => (
          mode: 'server',
          approvalLocation: 'server',
          libraryId: f.owner.serverId,
        ),
        upstreamHandler: (path, body) => (f.proxyOwner ?? f.owner).forwardAgent(
          path,
          body,
          deviceId: deviceId,
        ),
      );
      f.appServers.add(appServer);
      final endpoint = AppEndpoint(
        port: appServer.port,
        pid: pid,
        token: appToken,
        libraryId: f.owner.serverId,
      );
      f.endpoints.add(endpoint);
      final profile = endpoint.toLocalProfile();
      f.profiles.add(profile);
      f.agents.add(AgentConnection(profile));
    }
    return f;
  }

  Future<void> publishEndpoint(Directory directory, {int index = 0}) =>
      AppEndpointStore(directory.path).publish(endpoints[index]);

  Future<void> _proxy([String? loseFirstPath]) async {
    upstream = HttpClient(context: trust);
    proxy = await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0, tls);
    proxy!.listen((request) async {
      try {
        final next = await upstream!.openUrl(
          request.method,
          Uri.parse(
            'https://127.0.0.1:${server.port}',
          ).resolve(request.uri.toString()),
        );
        for (final key in [
          'authorization',
          'content-type',
          'x-chiyo-server-id',
          'x-chiyo-device-id',
        ]) {
          final value = request.headers.value(key);
          if (value != null) next.headers.set(key, value);
        }
        await next.addStream(request);
        final response = await next.close();
        final bytes = await response.fold<List<int>>(
          [],
          (a, b) => a..addAll(b),
        );
        final targetPath = loseFirstPath == null
            ? '/v1/owner/agent/credential-use/device/operation'
            : (loseFirstPath.startsWith('/v1/agent/')
                  ? '/v1/owner/agent/${loseFirstPath.substring('/v1/agent/'.length)}'
                  : loseFirstPath);
        final claiming = request.uri.path == targetPath;
        if (claiming) claimPosts++;
        if (claiming && claimPosts == 1) {
          (await request.response.detachSocket(writeHeaders: false)).destroy();
          return;
        }
        request.response.statusCode = response.statusCode;
        request.response.headers.contentType = ContentType.json;
        request.response.headers.set(
          'x-chiyo-server-id',
          'synthetic-device-credential-operations',
        );
        request.response.add(bytes);
        await request.response.close();
      } on Object {
        try {
          await request.response.close();
        } on Object {
          /* disconnected */
        }
      }
    });
  }

  Future<Map<String, dynamic>> tokenOperation() async {
    final c = await runtime.run(() async {
      final raw = await runtime.service.owner.createStringCredential(
        name: 'Synthetic lost claim',
        publicPurpose: '',
        secret: 'SYNTHETIC_LOST_CLAIM_TOKEN',
      );
      return runtime.service.owner.updateCredentialMetadata(
        raw.id,
        raw.revision,
        name: raw.name,
        publicPurpose: '',
        privateNote: '',
        suggestedBinding: 'material',
        discoverable: true,
      );
    });
    final chat = await agents.first.call('/session/lifecycle', {
      'chatLabel': 'Synthetic lost claim chat',
    });
    final session = chat['sessionSecret'] as String;
    final input = CredentialUseInput.fromJson({
      'protocolVersion': 2,
      'command': 'request-use',
      'purpose': 'Synthetic loss',
      'credentials': [
        {'alias': 'material', 'credentialId': c.id, 'version': 1},
      ],
      'launch': {
        'receiver': 'program_env',
        'executable': '/execution-device/gh',
        'argv': ['api', 'user'],
        'cwd': '/execution-device/work',
        'env': {
          'GH_TOKEN': {'secret': 'material'},
        },
      },
    });
    final prepared = DeviceCredentialLaunch.fromPrivateJson({
      'version': 1,
      'planHash': input.launch.planHash,
      'executable': {
        'path': input.launch.path,
        'byteLength': 100,
        'modifiedMicros': 1,
        'sha256': 'sha256:${'a' * 64}',
      },
      'cwd': input.launch.cwd,
    });
    final r = await runtime.run(
      () => runtime.service.agent.requestDeviceCredentialUse(
        profiles.first.deviceToken.split('.').first,
        session,
        input,
        prepared,
      ),
    );
    await runtime.run(
      () => runtime.service.owner.decideCredentialUse(
        r.id,
        approveCredential: true,
      ),
    );
    return {
      'protocolVersion': 2,
      'command': 'run-use',
      'requestId': r.id,
      'operationId': 'lost-once',
      'launch': input.launch.toJson(),
      'sessionSecret': session,
      'deviceLaunch': prepared.toPrivateJson(),
      'deviceJob': 'macos:AgentInfoRuntime-${'c' * 32}',
    };
  }

  Future<void> open([int port = 0]) async {
    final authentication = connectionSetup
        ? await OwnerAuthentication.open('${root.path}/data', token)
        : null;
    if (connectionPassword != null && authentication?.configured == false) {
      await authentication!.initialize(
        connectionPassword!,
        peer: 'fixture',
        ownerToken: token,
      );
    }
    repo = await EncryptedInformationRepository.openOnline(
      '${root.path}/data',
      databaseKeys,
      clock: clock,
    );
    runtime = await OnlineInformationRuntime.open(
      repository: repo,
      clock: clock,
    );
    server = await OnlineServer.start(
      runtime: runtime,
      tls: tls,
      ownerToken: token,
      ownerAuthentication: authentication,
      serverId: 'synthetic-device-credential-operations',
      port: port,
      backups: repo.backups,
      backupDirectory: Directory('${root.path}/backup-transfers'),
      policyState: repo,
      replication: replicationEnabled ? LibraryReplication(repo) : null,
      replicationDirectory: replicationEnabled
          ? Directory('${root.path}/replication-transfers')
          : null,
    );
    owner = await OwnerClient.connect(
      address: Uri.parse('https://127.0.0.1:${server.port}'),
      token: token,
      trust: trust,
    );
  }

  Future<void> close() async {
    for (final a in agents) {
      a.close();
    }
    owner.close();
    await server.close();
    await runtime.close();
    await repo.close();
  }

  Future<void> reopen() async {
    final port = server.port;
    await close();
    await open(port);
    if (proxy != null) {
      proxyOwner?.close();
      proxyOwner = await OwnerClient.connect(
        address: Uri.parse('https://127.0.0.1:${proxy!.port}'),
        token: token,
        trust: trust,
      );
    }
    agents.clear();
    agents.addAll(profiles.map(AgentConnection.new));
  }

  Future<void> dispose() async {
    await close();
    proxyOwner?.close();
    for (final s in appServers) {
      await s.close();
    }
    for (final s in _localServices) {
      await s.close();
    }
    await proxy?.close(force: true);
    upstream?.close(force: true);
    await root.delete(recursive: true);
  }
}
