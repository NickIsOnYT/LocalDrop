import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localdrop/src/local_share_service.dart';
import 'package:localdrop/src/nearby_device.dart';
import 'package:localdrop/src/server_service.dart';

void main() {
  test('client ignores its own device in server heartbeat responses', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final subscription = server.listen((request) async {
      final response = request.response;
      try {
        if (request.uri.path == '/api/server/heartbeat') {
          final body = jsonDecode(
            await utf8.decoder.bind(request).join(),
          ) as Map<String, dynamic>;
          response.headers.contentType = ContentType.json;
          response.write(
            jsonEncode({
              'protocol': 2,
              'features': const ['folders', 'compression'],
              'mode': 'discovery',
              'clients': [
                {
                  'id': body['id'],
                  'name': body['name'],
                  'address': InternetAddress.loopbackIPv4.address,
                  'port': 45821,
                  'token': body['token'],
                  'protocol': 2,
                  'features': const <String>[],
                },
                {
                  'id': 'other-device',
                  'name': 'Other device',
                  'address': InternetAddress.loopbackIPv4.address,
                  'port': 45821,
                  'token': 'other-token',
                  'protocol': 2,
                  'features': const <String>[],
                },
              ],
            }),
          );
        } else {
          response.statusCode = HttpStatus.notFound;
        }
      } on Object {
        response.statusCode = HttpStatus.badRequest;
      }
      await response.close();
    });

    final service = LocalShareService(
      deviceName: 'Phone',
      onIncomingTransfer: (_) async => false,
      onIncomingProgress: (_) {},
      onIncomingTransferEnded: (_) {},
      onTransferReceived: (_) {},
      saveDirectory: () => null,
    );
    final published = <List<NearbyDevice>>[];
    final devicesSubscription = service.devices.listen(published.add);
    try {
      service.configureServer(
        enabled: true,
        preset: ServerPreset(
          id: 'loopback',
          label: 'Loopback',
          address: InternetAddress.loopbackIPv4.address,
          port: server.port,
          accessKey: List.filled(32, 'a').join(),
          useTls: false,
        ),
      );
      for (var attempt = 0; attempt < 100; attempt++) {
        if (service.serverConnected && published.isNotEmpty) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(service.serverConnected, isTrue);
      final devices = published.last;
      expect(devices.map((device) => device.name), ['Other device']);
    } finally {
      await devicesSubscription.cancel();
      await service.dispose();
      await subscription.cancel();
      await server.close(force: true);
    }
  });

  test('server drops a stale registration from the same device', () async {
    final service = LocalDropServerService();
    final reserved = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = reserved.port;
    await reserved.close();
    final accessKey = List.filled(32, 'a').join();
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await service.dispose();
    });

    await service.start(
      port: port,
      relayMode: true,
      allowInternet: false,
      accessKey: accessKey,
    );

    Future<List<Object?>> heartbeat(
      String id,
      String name,
      String token,
    ) async {
      final request = await client.postUrl(
        Uri(
          scheme: 'http',
          host: InternetAddress.loopbackIPv4.address,
          port: port,
          path: '/api/server/heartbeat',
        ),
      );
      final bytes = utf8.encode(
        jsonEncode({'id': id, 'name': name, 'port': 45821, 'token': token}),
      );
      request
        ..headers.set('X-LocalDrop-Key', accessKey)
        ..headers.contentType = ContentType.json
        ..contentLength = bytes.length
        ..add(bytes);
      final response = await request.close();
      expect(response.statusCode, HttpStatus.ok);
      final decoded = jsonDecode(
        await utf8.decoder.bind(response).join(),
      ) as Map<String, dynamic>;
      return decoded['clients'] as List<Object?>;
    }

    await heartbeat('phone-old', 'Phone', 'phone-token-old');
    final clients = await heartbeat('desktop', 'Desktop', 'desktop-token');
    expect(
      clients.whereType<Map<String, dynamic>>().map((client) => client['id']),
      ['phone-old'],
    );

    final relaunched = await heartbeat('phone-new', 'Phone', 'phone-token-new');
    expect(
      relaunched.whereType<Map<String, dynamic>>().map(
        (client) => client['id'],
      ),
      unorderedEquals(['desktop']),
    );
  });
}
