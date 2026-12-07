import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:localdrop/src/local_share_service.dart';
import 'package:localdrop/src/nearby_device.dart';
import 'package:localdrop/src/server_service.dart';

void main() {
  test('client connects to a server running on this machine', () async {
    final server = LocalDropServerService();
    final reserved = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = reserved.port;
    await reserved.close();
    final accessKey = List.filled(32, 'a').join();

    final service = LocalShareService(
      deviceName: 'Same machine client',
      onIncomingTransfer: (_) async => false,
      onIncomingProgress: (_) {},
      onIncomingTransferEnded: (_) {},
      onTransferReceived: (_) {},
      saveDirectory: () => null,
    );
    addTearDown(() async {
      await service.dispose();
      await server.dispose();
    });

    await server.start(
      port: port,
      relayMode: true,
      allowInternet: false,
      accessKey: accessKey,
    );

    Future<void> waitForConnection(ServerPreset preset) async {
      service.configureServer(enabled: true, preset: preset);
      for (var attempt = 0; attempt < 100; attempt++) {
        if (service.serverConnected) return;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      fail('The client did not connect to ${preset.address}.');
    }

    await waitForConnection(
      ServerPreset(
        id: 'loopback',
        label: 'Loopback',
        address: 'localhost',
        port: port,
        accessKey: accessKey,
        useTls: false,
      ),
    );
    expect(service.serverSupportsFolders, isTrue);

    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
    );
    final localAddresses = interfaces
        .expand((interface) => interface.addresses)
        .where((address) => !address.isLoopback)
        .map((address) => address.address)
        .toList();
    final localAddress = localAddresses.isEmpty ? null : localAddresses.first;
    if (localAddress != null) {
      await waitForConnection(
        ServerPreset(
          id: 'lan',
          label: 'LAN address',
          address: localAddress,
          port: port,
          accessKey: accessKey,
          useTls: false,
        ),
      );
      expect(service.serverSupportsFolders, isTrue);
    }
  });

  test(
    'local discovery pauses while a server is connected and resumes offline',
    () async {
      final server = LocalDropServerService();
      final reserved = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = reserved.port;
      await reserved.close();
      final accessKey = List.filled(32, 'a').join();

      final service = LocalShareService(
        deviceName: 'Discovery fallback client',
        onIncomingTransfer: (_) async => false,
        onIncomingProgress: (_) {},
        onIncomingTransferEnded: (_) {},
        onTransferReceived: (_) {},
        saveDirectory: () => null,
      );
      addTearDown(() async {
        await service.dispose();
        await server.dispose();
      });

      await server.start(
        port: port,
        relayMode: true,
        allowInternet: false,
        accessKey: accessKey,
      );

      Future<void> waitUntil(
        bool Function() condition,
        String description,
      ) async {
        for (var attempt = 0; attempt < 120; attempt++) {
          if (condition()) return;
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        fail('Timed out waiting for $description.');
      }

      expect(service.localDiscoveryActive, isTrue);

      service.configureServer(
        enabled: true,
        preset: ServerPreset(
          id: 'loopback',
          label: 'Loopback',
          address: 'localhost',
          port: port,
          accessKey: accessKey,
          useTls: false,
        ),
      );

      // Discovery is paused as soon as a server is selected, before the first
      // heartbeat completes.
      expect(service.localDiscoveryActive, isFalse);
      await waitUntil(() => service.serverConnected, 'server connection');
      expect(service.localDiscoveryActive, isFalse);

      await server.dispose();
      await waitUntil(
        () => service.localDiscoveryActive,
        'local discovery fallback',
      );
      expect(service.serverConnected, isFalse);
      expect(service.serverError, isNotNull);
    },
  );

  test(
    'server preset checks report online, bad keys and offline servers',
    () async {
      final server = LocalDropServerService();
      final reserved = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = reserved.port;
      await reserved.close();
      final accessKey = List.filled(32, 'a').join();

      final service = LocalShareService(
        deviceName: 'Preset checker',
        onIncomingTransfer: (_) async => false,
        onIncomingProgress: (_) {},
        onIncomingTransferEnded: (_) {},
        onTransferReceived: (_) {},
        saveDirectory: () => null,
      );
      addTearDown(() async {
        await service.dispose();
        await server.dispose();
      });

      await server.start(
        port: port,
        relayMode: true,
        allowInternet: false,
        accessKey: accessKey,
      );

      ServerPreset preset(String key) => ServerPreset(
        id: 'loopback',
        label: 'Loopback',
        address: 'localhost',
        port: port,
        accessKey: key,
        useTls: false,
      );

      final online = await service.checkServerPreset(preset(accessKey));
      expect(online.state, ServerPresetState.online);
      expect(online.supportsFolders, isTrue);

      final rejected = await service.checkServerPreset(
        preset(List.filled(32, 'b').join()),
      );
      expect(rejected.state, ServerPresetState.keyRejected);
      expect(rejected.supportsFolders, isFalse);

      await server.dispose();
      final offline = await service.checkServerPreset(preset(accessKey));
      expect(offline.state, ServerPresetState.offline);
    },
  );
}
