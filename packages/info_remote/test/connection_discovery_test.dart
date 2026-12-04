import 'dart:io';

import 'package:info_remote/app_endpoint.dart';
import 'package:info_remote/automatic_connection.dart';
import 'package:info_remote/owner_client.dart';
import 'package:info_remote/private_connection_files.dart';
import 'package:test/test.dart';

void main() {
  test(
    'AppEndpoint discovery reads local App endpoint, rejects invalid files, and clears only when owned',
    () async {
      final root = await Directory.systemTemp.createTemp('chiyo-endpoint-');
      addTearDown(() => root.delete(recursive: true));
      final env = {'CHIYO_CONNECTION_DIRECTORY': root.path};

      expect(await discoverAppEndpoint(environment: env), isNull);

      final store = AppEndpointStore(root.path);
      final endpoint = AppEndpoint(
        port: 47125,
        pid: pid,
        token: '${'a' * 22}.${'b' * 43}',
        libraryId: 'local-synthetic-library',
      );
      await store.publish(endpoint);

      final discovered = (await discoverAppEndpoint(environment: env))!;
      expect(discovered.port, 47125);
      expect(discovered.pid, pid);
      expect(discovered.token, endpoint.token);
      expect(discovered.libraryId, endpoint.libraryId);
      expect(discovered.toLocalProfile().isLocal, isTrue);

      final overrideEnv = {'CHIYO_APP_ENDPOINT': store.file.path};
      expect((await discoverAppEndpoint(environment: overrideEnv))!.port, 47125);

      // An unrelated owner's endpoint cannot be deleted by clearIfOwned.
      final other = AppEndpoint(
        port: 47126,
        pid: pid + 1,
        token: '${'c' * 22}.${'d' * 43}',
        libraryId: 'local-synthetic-library',
      );
      await store.clearIfOwned(other);
      expect(await store.read(), isNotNull);

      await store.clearIfOwned(endpoint);
      expect(await store.read(), isNull);

      await PrivateConnectionFiles.write(store.file, {
        'version': 1,
        'port': 0,
        'pid': pid,
        'token': endpoint.token,
        'libraryId': endpoint.libraryId,
      });
      await expectLater(
        discoverAppEndpoint(environment: env),
        throwsA(isA<RemoteFailure>()),
      );

      // Validate explicit CHIYO_CONNECTION_DIRECTORY must be absolute.
      await expectLater(
        () => automaticConnectionDirectories(
          environment: {'CHIYO_CONNECTION_DIRECTORY': 'relative/path'},
        ),
        throwsA(isA<RemoteFailure>()),
      );
    },
  );
}
