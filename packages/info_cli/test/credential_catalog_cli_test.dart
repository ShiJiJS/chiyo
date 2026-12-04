import 'dart:io';
import 'package:info_cli/chiyo_cli.dart';
import 'package:info_core/agent_server.dart';
import 'package:info_core/info_core.dart';
import 'package:info_remote/app_endpoint.dart';
import 'package:test/test.dart';

void main() {
  test(
    'chiyo CLI discovers only opted-in credential metadata and keeps secrets and notes hidden',
    () async {
      final service = InformationService(
        repository: MemoryInformationRepository(),
      );
      final owner = service.owner;
      final c = await owner.createStringCredential(
        name: 'Public token',
        publicPurpose: 'Repository API',
        privateNote: 'PRIVATE-NOTE-731',
        secret: 'FICTIONAL-SECRET-731',
      );
      await owner.updateCredentialMetadata(
        c.id,
        1,
        name: c.name,
        publicPurpose: c.publicPurpose,
        privateNote: c.privateNote,
        suggestedBinding: c.suggestedBinding,
        discoverable: true,
      );
      await owner.createFileCredential(
        name: 'Hidden key',
        publicPurpose: 'SSH',
        fileName: 'private.key',
        bytes: [1, 2, 3],
      );
      const token =
          'AAAAAAAAAAAAAAAAAAAAAA.BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB';
      const library = 'synthetic-catalog-library';
      final server = await AgentServer.start(
        service.agent,
        port: 0,
        connectionToken: token,
        libraryId: library,
      );
      final root = await Directory.systemTemp.createTemp('credential-cli-');
      addTearDown(() async {
        await server.close();
        await service.close();
        await root.delete(recursive: true);
      });
      await AppEndpointStore('${root.path}/endpoint').publish(
        AppEndpoint(
          port: server.port,
          pid: pid,
          token: token,
          libraryId: library,
        ),
      );
      final env = {
        'CHIYO_CONNECTION_DIRECTORY': '${root.path}/endpoint',
        'CHIYO_STATE_DIR': '${root.path}/state',
      };
      final opened = await ChiyoCli(environment: env).run([
        'chat',
        'start',
        '--agent',
        'Catalog Agent',
        '--label',
        'Catalog discovery',
        '--json',
      ]);
      expect(opened.exitCode, 0, reason: opened.render());
      final sessionToken =
          (opened.output['data'] as Map)['sessionToken'] as String;
      final page = await ChiyoCli(
        environment: {...env, 'CHIYO_SESSION_TOKEN': sessionToken},
      ).run(['credentials', 'list', '--limit', '1', '--json']);
      expect(page.exitCode, 0, reason: page.render());
      final rows = (page.output['data'] as Map)['credentials'] as List;
      expect(rows.single['credentialId'], c.id);
      for (final hidden in [
        token,
        sessionToken,
        'FICTIONAL-SECRET-731',
        'PRIVATE-NOTE-731',
        'private.key',
      ]) {
        expect(page.render(), isNot(contains(hidden)));
      }
      final badLimit = await ChiyoCli(
        environment: {...env, 'CHIYO_SESSION_TOKEN': sessionToken},
      ).run(['credentials', 'list', '--limit', '0', '--json']);
      expect(badLimit.exitCode, 2);
    },
  );
}
