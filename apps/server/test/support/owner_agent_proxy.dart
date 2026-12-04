import 'dart:convert';
import 'dart:math';

import 'package:info_core/agent_server.dart';
import 'package:info_core/info_core.dart';
import 'package:info_remote/agent_connection.dart';
import 'package:info_remote/owner_client.dart';

String _randomSegment(int length) => base64Url
    .encode(List.generate(length, (_) => Random.secure().nextInt(256)))
    .replaceAll('=', '');

/// Loopback `AgentServer` proxying through an `OwnerClient` (`POST /v1/owner/agent/*`)
/// just like the running Desktop App in Server Sync mode.
final class OwnerAgentProxy {
  OwnerAgentProxy._(this._localService, this.server, this.profile, this.client);

  final InformationService _localService;
  final AgentServer server;
  final AgentConnectionProfile profile;
  final AgentConnection client;

  static Future<OwnerAgentProxy> start(
    OwnerClient Function() owner, {
    String? deviceId,
  }) async {
    final localService = InformationService.fictional();
    final token = '${_randomSegment(16)}.${_randomSegment(32)}';
    final serverId = owner().serverId;
    final resolvedDeviceId = deviceId ?? token.split('.').first;
    final server = await AgentServer.start(
      localService.agent,
      port: 0,
      connectionToken: token,
      libraryId: serverId,
      enableReusableCredentialUse: true,
      enableInformationFiles: true,
      enableCredentialBatches: true,
      upstreamHandler: (path, body) =>
          owner().forwardAgent(path, body, deviceId: resolvedDeviceId),
    );
    final profile = AgentConnectionProfile.local(
      port: server.port,
      deviceToken: token,
      libraryId: serverId,
    );
    return OwnerAgentProxy._(
      localService,
      server,
      profile,
      AgentConnection(profile),
    );
  }

  Future<void> close() async {
    client.close();
    await server.close();
    await _localService.close();
  }
}
