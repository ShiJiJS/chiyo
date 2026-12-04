import 'dart:io';

import 'agent_connection.dart';
import 'automatic_connection.dart';
import 'owner_client.dart';
import 'private_connection_files.dart';

/// Loopback endpoint published by the running local Chiyo Desktop App.
/// The CLI only talks to this local App hub and never directly to a remote NAS.
final class AppEndpoint {
  AppEndpoint({
    required this.port,
    required this.pid,
    required this.token,
    required this.libraryId,
  }) {
    if (port < 1 ||
        port > 65535 ||
        pid < 1 ||
        !RegExp(r'^[A-Za-z0-9_-]{22}\.[A-Za-z0-9_-]{43}$').hasMatch(token) ||
        !RegExp(r'^[A-Za-z0-9_-]{16,128}$').hasMatch(libraryId)) {
      throw const RemoteFailure('invalid_profile');
    }
  }

  final int port;
  final int pid;
  final String token;
  final String libraryId;

  Uri get address => Uri(scheme: 'http', host: '127.0.0.1', port: port);

  AgentConnectionProfile toLocalProfile() => AgentConnectionProfile.local(
    port: port,
    deviceToken: token,
    libraryId: libraryId,
  );

  Map<String, Object?> toJson() => {
    'version': 1,
    'port': port,
    'pid': pid,
    'token': token,
    'libraryId': libraryId,
  };

  factory AppEndpoint.fromJson(Map<String, dynamic> json) {
    try {
      if (json.length != 5 ||
          json['version'] != 1 ||
          json.keys.any(
            (k) => !const {
              'version',
              'port',
              'pid',
              'token',
              'libraryId',
            }.contains(k),
          ) ||
          json['port'] is! int ||
          json['pid'] is! int ||
          json['token'] is! String ||
          json['libraryId'] is! String) {
        throw const RemoteFailure('invalid_profile');
      }
      return AppEndpoint(
        port: json['port'] as int,
        pid: json['pid'] as int,
        token: json['token'] as String,
        libraryId: json['libraryId'] as String,
      );
    } on RemoteFailure {
      rethrow;
    } on Object {
      throw const RemoteFailure('invalid_profile');
    }
  }
}

/// Manages the local App's private loopback endpoint descriptor.
final class AppEndpointStore {
  const AppEndpointStore(this.directory);
  final String directory;

  File get file => File('$directory/app-endpoint.json').absolute;

  Future<AppEndpoint?> read() async {
    final data = await PrivateConnectionFiles.read(file, maxBytes: 16384);
    if (data == null) return null;
    return AppEndpoint.fromJson(data);
  }

  Future<void> publish(AppEndpoint endpoint) async {
    await PrivateConnectionFiles.write(file, endpoint.toJson());
  }

  Future<void> clearIfOwned(AppEndpoint endpoint) async {
    try {
      final current = await read();
      if (current != null &&
          current.pid == endpoint.pid &&
          current.token == endpoint.token &&
          await file.exists()) {
        await file.delete();
      }
    } on Object {
      /* Do not fail shutdown or remove an endpoint owned by another instance. */
    }
  }
}

/// Discovers the running local Chiyo Desktop App endpoint from explicit test
/// overrides (`CHIYO_APP_ENDPOINT` or `CHIYO_CONNECTION_DIRECTORY`) or standard
/// platform directories. Returns `null` when no endpoint file is present.
Future<AppEndpoint?> discoverAppEndpoint({
  Map<String, String>? environment,
}) async {
  final env = environment ?? Platform.environment;
  final explicit = env['CHIYO_APP_ENDPOINT'];
  if (explicit != null) {
    final file = File(explicit);
    if (!file.isAbsolute) throw const RemoteFailure('invalid_profile');
    final data = await PrivateConnectionFiles.read(file, maxBytes: 16384);
    if (data == null) return null;
    return AppEndpoint.fromJson(data);
  }
  final roots = automaticConnectionDirectories(environment: env);
  for (final root in roots) {
    final endpoint = await AppEndpointStore(root).read();
    if (endpoint != null) return endpoint;
  }
  return null;
}
