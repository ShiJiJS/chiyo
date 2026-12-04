import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:info_cli/chiyo_cli.dart';
import 'package:info_core/info_core.dart';
import 'package:info_desktop/desktop_bootstrap.dart';
import 'package:info_desktop/local_library_sync.dart';
import 'package:info_desktop/main.dart';
import 'package:info_desktop/platform/local_library.dart';
import 'package:info_desktop/storage_desktop_launcher.dart';
import 'package:info_remote/app_endpoint.dart';
import 'package:info_remote/connection_profile.dart';
import 'package:info_remote/local_library_configuration.dart';
import 'package:info_storage/info_storage.dart';
import '../../server/test/support/device_credential_fixture.dart';
import 'support/desktop_platform_fixture.dart';
import 'support/online_ui_harness.dart';

class _Http extends HttpOverrides {}

class _Keys implements DatabaseKeyStore {
  List<int>? key;
  @override
  Future<List<int>?> read() async => key;
  @override
  Future<void> create(List<int> value) async => key = List.of(value);
}

void main() {
  final previous = HttpOverrides.current;
  setUpAll(() => HttpOverrides.global = _Http());
  tearDownAll(() => HttpOverrides.global = previous);

  testWidgets(
    'App hub keeps one loopback AppEndpoint while OwnerWorkspaceHost switches between Server Sync Mode and Local Mode',
    (t) async {
      t.view.physicalSize = const Size(1500, 1000);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final ui = OnlineUiHarness(t);
      final server = await ui.resolve(
        () => DeviceCredentialFixture.create(replication: true),
      );
      final root = await ui.resolve(
        () => Directory.systemTemp.createTemp('chiyo-hub-mode-switch-'),
      );
      final keys = _Keys();
      DesktopBootstrap? boot;
      try {
        final item = await ui.resolve(
          () => server.runtime.run(
            () => server.runtime.service.owner.createInformation('模式切换资料', '', [
              const FieldInput('字段', '', 'SYNTHETIC_HUB_MODE_VALUE'),
            ]),
          ),
        );
        final config = await ui.resolve(
          () => LocalLibraryConfiguration.open(root.path),
        );
        final prep = await ui.resolve(
          () => openLocalLibrary(config, keyStore: keys),
        );
        await ui.resolve(
          () => LocalLibrarySync(
            configuration: config,
            owner: prep.service.owner,
            replication: prep.replication!,
          ).connect(
            ConnectionProfile(
              address: server.owner.address.toString(),
              token: server.token,
              certificate: server.certificate,
              serverId: server.owner.serverId,
            ),
          ),
        );
        await ui.resolve(prep.service.close);
        await ui.resolve(prep.close);

        await t.pumpWidget(
          StorageDesktopLauncher(
            profiles: PrivateConnectionProfileStore(root.path),
            platform: NativeDesktopFixture(),
            openLocal: (c, _) => openLocalLibrary(c, keyStore: keys),
            localBuilder: (value) {
              boot = value;
              return DesktopLauncher(bootstrap: value, useWorkspace: true);
            },
          ),
        );
        await ui.until(
          () => find.textContaining('服务器同步 ·').evaluate().isNotEmpty,
        );

        final env = {
          'CHIYO_CONNECTION_DIRECTORY': root.path,
          'CHIYO_STATE_DIR': '${root.path}/cli-state',
        };
        final firstEndpoint = (await ui.resolve(
          () => AppEndpointStore(root.path).read(),
        ))!;

        final serverStart = await ui.resolve(
          () => ChiyoCli(environment: env).run([
            'chat',
            'start',
            '--agent',
            'Hub Switch Agent',
            '--label',
            'Server chat',
            '--json',
          ]),
        );
        expect(serverStart.exitCode, 0, reason: serverStart.render());
        final serverData = serverStart.output['data'] as Map;
        expect(serverData['mode'], 'server');
        expect(serverData['approvalLocation'], 'server');
        final serverToken = serverData['sessionToken'] as String;

        final serverReq = await ui.resolve(
          () => ChiyoCli(
            environment: {...env, 'CHIYO_SESSION_TOKEN': serverToken},
          ).run([
            'access',
            'request',
            '--item',
            item.id,
            '--field',
            item.fields.single.id,
            '--purpose',
            'Route to server',
            '--json',
          ]),
        );
        expect(serverReq.exitCode, 0, reason: serverReq.render());
        expect(server.runtime.service.owner.queryInbox(limit: 10).pendingCount, 1);
        expect(boot!.library!.service.owner.queryInbox(limit: 10).pendingCount, 0);

        await ui.tap('workspace-nav-settings');
        await ui.tap('settings-section-connection');
        await ui.tap('connection-mode-local');
        await ui.until(
          () => ui.key('workspace-storage-mode').evaluate().isNotEmpty,
        );

        final localEndpoint = (await ui.resolve(
          () => AppEndpointStore(root.path).read(),
        ))!;
        expect(localEndpoint.port, firstEndpoint.port);
        expect(localEndpoint.token, firstEndpoint.token);

        final localStart = await ui.resolve(
          () => ChiyoCli(environment: env).run([
            'chat',
            'start',
            '--agent',
            'Hub Switch Agent',
            '--label',
            'Local chat',
            '--json',
          ]),
        );
        expect(localStart.exitCode, 0, reason: localStart.render());
        final localData = localStart.output['data'] as Map;
        expect(localData['mode'], 'local');
        expect(localData['approvalLocation'], 'local-app');
        final localToken = localData['sessionToken'] as String;

        final localReq = await ui.resolve(
          () => ChiyoCli(
            environment: {...env, 'CHIYO_SESSION_TOKEN': localToken},
          ).run([
            'access',
            'request',
            '--item',
            item.id,
            '--field',
            item.fields.single.id,
            '--purpose',
            'Route locally',
            '--json',
          ]),
        );
        expect(localReq.exitCode, 0, reason: localReq.render());
        expect(boot!.library!.service.owner.queryInbox(limit: 10).pendingCount, 1);
        expect(server.runtime.service.owner.queryInbox(limit: 10).pendingCount, 1);

        await ui.tap('workspace-nav-settings');
        await ui.tap('settings-section-connection');
        await ui.tap('connection-mode-server');
        await ui.tap('connection-save');
        await ui.until(
          () => find.textContaining('服务器同步 ·').evaluate().isNotEmpty,
        );

        final backStart = await ui.resolve(
          () => ChiyoCli(environment: env).run([
            'chat',
            'start',
            '--agent',
            'Hub Switch Agent',
            '--label',
            'Back to server',
            '--json',
          ]),
        );
        expect(backStart.exitCode, 0, reason: backStart.render());
        expect((backStart.output['data'] as Map)['mode'], 'server');
        expect(t.takeException(), isNull);
      } finally {
        await t.pumpWidget(const SizedBox.shrink());
        if (boot != null) await ui.resolve(boot!.close);
        await ui.resolve(server.dispose);
        await ui.resolve(() => root.delete(recursive: true));
      }
    },
  );
}
