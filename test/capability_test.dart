import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:localdrop/src/nearby_device.dart';
import 'package:localdrop/src/server_service.dart';

void main() {
  test('nearby devices report folder and compression support', () {
    NearbyDevice device({required int protocol, Set<String>? features}) =>
        NearbyDevice(
          id: 'device',
          name: 'Device',
          address: '127.0.0.1',
          port: 45821,
          token: 'token',
          lastSeen: DateTime.now(),
          protocol: protocol,
          features: features ?? const <String>{},
        );

    expect(device(protocol: 1).supportsFeature('folders'), isFalse);
    expect(device(protocol: 1).supportsFeature('compression'), isFalse);
    expect(device(protocol: 2).supportsFeature('folders'), isTrue);
    expect(device(protocol: 2).supportsFeature('compression'), isTrue);
    expect(
      device(protocol: 1, features: {'folders'}).supportsFeature('folders'),
      isTrue,
    );
  });

  test(
    'server advertises device capabilities and rejects unsuitable sends',
    () async {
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

      Uri uri(String value) => Uri(
        scheme: 'http',
        host: InternetAddress.loopbackIPv4.address,
        port: port,
        path: value,
      );

      Future<HttpClientResponse> postJson(
        String path,
        Map<String, Object?> body,
      ) async {
        final request = await client.postUrl(uri(path));
        final bytes = utf8.encode(jsonEncode(body));
        request
          ..headers.set('X-LocalDrop-Key', accessKey)
          ..headers.contentType = ContentType.json
          ..contentLength = bytes.length
          ..add(bytes);
        return request.close();
      }

      Future<Map<String, dynamic>> decode(HttpClientResponse response) async =>
          jsonDecode(await utf8.decoder.bind(response).join())
              as Map<String, dynamic>;

      Future<void> heartbeat(Map<String, Object?> body) async {
        final response = await postJson('/api/server/heartbeat', body);
        expect(response.statusCode, HttpStatus.ok);
        await response.drain<void>();
      }

      await heartbeat(const {
        'id': 'legacy',
        'name': 'Legacy device',
        'port': 45821,
        'token': 'legacy-token',
      });
      await heartbeat(const {
        'id': 'modern',
        'name': 'Modern device',
        'port': 45821,
        'token': 'modern-token',
        'protocol': localDropProtocolVersion,
        'features': ['folders', 'compression'],
      });

      final senderHeartbeat = await postJson('/api/server/heartbeat', const {
        'id': 'sender',
        'name': 'Sender',
        'port': 45821,
        'token': 'sender-token',
        'protocol': localDropProtocolVersion,
        'features': ['folders', 'compression'],
      });
      final senderResponse = await decode(senderHeartbeat);
      expect(senderResponse['protocol'], localDropProtocolVersion);
      final clients = senderResponse['clients'] as List<Object?>;
      final legacy = clients.cast<Map<String, dynamic>>().firstWhere(
        (item) => item['id'] == 'legacy',
      );
      final modern = clients.cast<Map<String, dynamic>>().firstWhere(
        (item) => item['id'] == 'modern',
      );
      expect(legacy['protocol'], 1);
      expect(legacy['features'], isEmpty);
      expect(modern['protocol'], localDropProtocolVersion);
      expect(
        modern['features'],
        containsAll(<String>['folders', 'compression']),
      );

      final rejected = await postJson('/api/server/request', const {
        'senderId': 'sender',
        'recipientId': 'legacy',
        'fileName': 'photo.jpg',
        'relativePath': 'Photos/photo.jpg',
        'originalSize': 4,
        'transferSize': 4,
        'compressed': false,
      });
      expect(rejected.statusCode, HttpStatus.conflict);
      expect(
        await utf8.decoder.bind(rejected).join(),
        contains('older version of LocalDrop'),
      );
    },
  );
}
