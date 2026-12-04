import 'dart:io';

import 'package:info_remote/owner_client.dart';

/// Resolves Chiyo's managed CLI state root (`chiyo-intents` and `device-files`).
/// Supports `CHIYO_STATE_DIR` override for isolated automated tests.
Directory resolveChiyoCliStateDirectory({Map<String, String>? environment}) {
  final env = environment ?? Platform.environment;
  final override = env['CHIYO_STATE_DIR'];
  if (override != null && override.isNotEmpty) {
    final dir = Directory(override);
    if (!dir.isAbsolute) throw const RemoteFailure('invalid_profile');
    return dir.absolute;
  }
  if (Platform.isWindows) {
    final base = env['LOCALAPPDATA'];
    if (base == null || base.isEmpty) {
      throw const RemoteFailure('profile_store_unavailable');
    }
    return Directory('$base/Chiyo/cli-state').absolute;
  }
  if (Platform.isMacOS) {
    final home = env['HOME'];
    if (home == null || home.isEmpty) {
      throw const RemoteFailure('profile_store_unavailable');
    }
    return Directory(
      '$home/Library/Application Support/Chiyo/cli-state',
    ).absolute;
  }
  final xdg = env['XDG_STATE_HOME'];
  if (xdg != null && xdg.isNotEmpty) {
    return Directory('$xdg/chiyo').absolute;
  }
  final home = env['HOME'];
  if (home == null || home.isEmpty) {
    throw const RemoteFailure('profile_store_unavailable');
  }
  return Directory('$home/.local/state/chiyo').absolute;
}
