import 'dart:io';
import 'dart:math';

import 'owner_client.dart';
import 'private_connection_files.dart';

String _identity() => List.generate(
  16,
  (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
).join();

/// Atomic owner configuration pointer (local mode vs server sync profile).
/// CLI no longer reads server credentials or connects directly to a server.
final class AutomaticConnectionStore {
  const AutomaticConnectionStore(this.directory);
  final String directory;

  Future<String?> _generation() async {
    final value = await PrivateConnectionFiles.read(
      File('$directory/active.json'),
    );
    if (value == null) return null;
    if (value.length != 2 ||
        value['version'] != 1 ||
        value['generation'] is! String ||
        !RegExp(r'^[a-f0-9]{32}$').hasMatch(value['generation'] as String)) {
      throw const RemoteFailure('invalid_profile');
    }
    final generation = value['generation'] as String;
    for (final path in [
      '$directory/connections',
      '$directory/connections/$generation',
    ]) {
      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.directory) {
        throw const RemoteFailure('invalid_profile');
      }
    }
    return generation;
  }

  Future<Map<String, dynamic>?> readOwner() async {
    final generation = await _generation();
    if (generation == null) return null;
    final value = await PrivateConnectionFiles.read(
      File('$directory/connections/$generation/connection.json'),
    );
    if (value == null) throw const RemoteFailure('invalid_profile');
    return value;
  }

  Future<void> publishOwner(Map<String, Object?> owner) async {
    final generation = _identity();
    final folder = Directory('$directory/connections/$generation');
    var published = false;
    try {
      await PrivateConnectionFiles.write(
        File('${folder.path}/connection.json'),
        owner,
      );
      await PrivateConnectionFiles.write(File('$directory/active.json'), {
        'version': 1,
        'generation': generation,
      });
      published = true;
    } finally {
      if (!published && await folder.exists()) {
        await folder.delete(recursive: true);
      }
    }
  }
}

/// Known configuration roots only; shared by desktop configuration and local
/// App endpoint discovery. An explicit named root stays isolated.
List<String> automaticConnectionDirectories({
  Map<String, String>? environment,
}) {
  final env = environment ?? Platform.environment;
  final override = env['CHIYO_CONNECTION_DIRECTORY'];
  final List<String> roots;
  if (override != null) {
    if (!Directory(override).isAbsolute) {
      throw const RemoteFailure('invalid_profile');
    }
    roots = [override];
  } else if (Platform.isMacOS) {
    final home = env['HOME'];
    if (home == null || home.isEmpty) return const [];
    const container = '/Library/Containers/com.example.infoDesktop/Data';
    roots = home.endsWith(container)
        ? ['$home/Library/Application Support/Chiyo/online']
        : [
            '$home$container/Library/Application Support/Chiyo/online',
            '$home/Library/Application Support/Chiyo/online',
          ];
  } else if (Platform.isWindows) {
    final base = env['APPDATA'];
    if (base == null || base.isEmpty) return const [];
    roots = ['$base/Chiyo/online'];
  } else {
    return const [];
  }
  return roots;
}
