import 'package:info_core/agent_server.dart';
import 'package:info_core/info_core.dart';
import 'device_credential_routes.dart';

/// Authenticated Owner-to-Agent bridge. Only the desktop App's authenticated
/// Owner connection may invoke `/v1/owner/agent/*`; external CLI processes never
/// connect to the server directly.
final class AgentGateway {
  AgentGateway(this._protocol, {AgentAccess? deviceCredentials})
    : _deviceCredentials = deviceCredentials == null
          ? null
          : DeviceCredentialRoutes(deviceCredentials);

  final AgentProtocol _protocol;
  final DeviceCredentialRoutes? _deviceCredentials;
  Future<void> _commands = Future.value();

  static const _metadata = {
    '/capabilities',
    '/catalog',
    '/credentials/catalog',
    '/directories/catalog',
    '/plugins/catalog',
    '/templates/catalog',
    '/templates/read',
  };
  static const _open = {'/session', '/session/lifecycle', '/session/start'};
  static const _cleanup = {
    '/information-file/watch',
    '/information-file/discard',
  };
  static const _session = {
    '/requests/list',
    '/requests/show',
    '/proposals/list',
    '/proposals/check',
    '/operations/list',
    '/operations/show',
    '/session/check',
    '/session/close',
    '/session/end',
    '/read',
    '/credential-reveal/request',
    '/credential-reveal/read',
    '/request',
    '/request/status',
    '/cancel',
    '/status',
    '/claim',
    '/import/submit',
    '/import/revise',
    '/import/status',
    '/update/submit',
    '/update/revise',
    '/update/status',
    '/delete/submit',
    '/delete/status',
    '/organization/request',
    '/organization/status',
    '/organization/tasks',
    '/organization/metadata',
    '/organization/submit',
    '/import-file/submit',
    '/import-file/status',
    '/information-file/fetch',
    '/information-file/status',
    '/information-file/release',
    '/information-file/download',
    '/information-file/complete',
    '/information-file/cleanup',
    ...DeviceCredentialRoutes.sessionPaths,
  };

  Future<Map<String, Object?>> dispatch(
    String deviceId,
    String path,
    Map<String, dynamic> body,
  ) {
    // Serialize session creation and binding before another command can use it.
    // Owner approval remains in the core's existing transaction path.
    final result = _commands.then((_) => _dispatch(deviceId, path, body));
    _commands = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<Map<String, Object?>> _dispatch(
    String deviceId,
    String path,
    Map<String, dynamic> body,
  ) async {
    if (!_metadata.contains(path) &&
        !_open.contains(path) &&
        !_cleanup.contains(path) &&
        !_session.contains(path) &&
        !DeviceCredentialRoutes.proofPaths.contains(path)) {
      throw const AccessFailure('unsupported_capability');
    }

    final Map<String, Object?> result;
    if (DeviceCredentialRoutes.handles(path)) {
      final routes = _deviceCredentials;
      if (routes == null) throw const AccessFailure('unsupported_capability');
      result = await routes.dispatch(deviceId, path, body);
    } else {
      result = await _protocol.dispatch(path, body);
    }

    if (path == '/capabilities') {
      return {
        ...result,
        'capabilities': [
          'information-request-operations.v1',
          if ((result['capabilities'] as List).contains(
            'agent-record-queries.v1',
          ))
            'agent-record-queries.v1',
          if ((result['capabilities'] as List).contains(
            'credential-catalog-search.v1',
          ))
            'credential-catalog-search.v1',
          'submission-metadata.v1',
          if ((result['capabilities'] as List).contains('credential-reveal.v1'))
            'credential-reveal.v1',
          if ((result['capabilities'] as List).contains(
            'credential-reveal-operations.v1',
          ))
            'credential-reveal-operations.v1',
          if ((result['capabilities'] as List).contains(
            'credential-account.v1',
          ))
            'credential-account.v1',
          'information-directory-discovery.v1',
          if (_deviceCredentials != null) ...[
            if (_deviceCredentials.credentialBatchesAvailable)
              'credential-batches.v3',
            if (_deviceCredentials.credentialBatchesAvailable)
              RequestPresentation.capability,
            if (_deviceCredentials.credentialBatchesAvailable)
              'ssh-interactive-sessions.v1',
            if (_deviceCredentials.credentialBatchesAvailable)
              'credential-native-fill.v2',
            if (_deviceCredentials.credentialProgramsAvailable)
              'credential-programs.v3',
            'credential-device-execution.v1',
            if (_deviceCredentials.focusedFillAvailable)
              'credential-device-focused-fill.v1',
            if ((result['capabilities'] as List).contains(
              'credential-use-reuse.v1',
            ))
              'credential-use-reuse.v1',
            if ((result['capabilities'] as List).contains(
              'credential-ssh-session-validity.v1',
            ))
              'credential-ssh-session-validity.v1',
          ],
          'information-import-operations.v1',
          'import-proposal-title.v1',
          'information-update-operations.v1',
          if ((result['capabilities'] as List).contains(
            'information-delete-operations.v1',
          ))
            'information-delete-operations.v1',
          if ((result['capabilities'] as List).contains(
            'information-proposal-precheck.v1',
          ))
            'information-proposal-precheck.v1',
          if ((result['capabilities'] as List).contains('credential-import.v1'))
            'credential-import.v1',
          if ((result['capabilities'] as List).contains(
            'information-attachments.v1',
          )) ...[
            'information-attachments.v1',
            'information-device-delivery.v1',
            'information-file-cleanup-watch.v1',
          ],
          if ((result['capabilities'] as List).contains(
            'information-file-upload.v1',
          )) ...[
            'information-file-upload.v1',
            'information-file-update.v1',
          ],
          if ((result['capabilities'] as List).contains(
            'information-import-admission.v1',
          ))
            'information-import-admission.v1',
          if ((result['capabilities'] as List).contains(
            'information-template-discovery.v1',
          ))
            'information-template-discovery.v1',
        ],
      };
    }
    return result;
  }
}
