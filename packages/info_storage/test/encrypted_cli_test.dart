import 'dart:convert';
import 'dart:io';
import 'package:info_core/agent_server.dart';
import 'package:info_core/info_core.dart';
import 'package:info_storage/info_storage.dart';
import 'package:test/test.dart';
import 'support/ordinary_file_cli.dart';

void main() {
  test(
    'real CLI obtains only approved persisted fields through the local service',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'encrypted-cli-test-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final keys = WindowsDatabaseKeyStore('${directory.path}/test.dpapi');
      var store = await EncryptedInformationRepository.open(
        directory.path,
        keys,
      );
      final owner = InformationService(repository: store).owner;
      final template = await owner.createTemplate('Server', '', [
        const TemplateFieldInput('Address', 'Host name'),
        const TemplateFieldInput(
          'Notes',
          'Operational notes',
          kind: FieldKind.textNote,
        ),
      ]);
      final item = await owner.createInformationFromTemplate(
        template.id,
        1,
        'Fictional server',
        '',
        {
          template.fields.first.id: 'fictional-reopened.invalid',
          template.fields.last.id: 'not-approved-fictional',
        },
      );
      await store.close();
      store = await EncryptedInformationRepository.open(directory.path, keys);
      addTearDown(store.close);
      final service = InformationService(repository: store);
      final server = await AgentServer.start(service.agent, port: 0);
      addTearDown(server.close);
      final cli = await OrdinaryFileCli.start(server.port);
      addTearDown(() async {
        await cli.close();
        await service.close();
      });
      Future<Map<String, dynamic>> command(Map<String, dynamic> input) =>
          cli.command(input);

      final catalog = await command({'command': 'catalog'});
      expect(catalog.toString(), isNot(contains('fictional-reopened.invalid')));
      final listed = (catalog['items'] as List).single as Map<String, dynamic>;
      final publicFields = (listed['fields'] as List)
          .cast<Map<String, dynamic>>();
      expect(publicFields.last['kind'], 'textNote');
      await command({
        'command': 'session',
        'chatLabel': 'encrypted fixture',
        'externalChatId': 'synthetic-encrypted-cli',
      });
      final ref = FieldRef(
        listed['id'] as String,
        publicFields.first['id'] as String,
      );
      final request = await command({
        'command': 'request',
        'purpose': 'test',
        'fields': [ref.toJson()],
      });
      expect(request['status'], 'pending', reason: jsonEncode(request));
      final id = request['requestId'] as String;
      service.owner.approve(id, [ref]);
      await command({'command': 'claim', 'requestId': id});
      expect(
        (await command({
          'command': 'read',
          'requestId': id,
          ...ref.toJson(),
        }))['value'],
        'fictional-reopened.invalid',
      );
      expect(
        (await command({
          'command': 'read',
          'requestId': id,
          'itemId': item.id,
          'fieldId': item.fields.last.id,
        }))['status'],
        'unauthorized',
      );
    },
    skip: !Platform.isWindows,
  );
}
