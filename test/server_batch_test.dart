import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localdrop/src/server_service.dart';

void main() {
  test('server relays batch metadata to pending requests and inbox', () async {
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

    Uri uri(String value) {
      final path = Uri.parse(value);
      return Uri(
        scheme: 'http',
        host: InternetAddress.loopbackIPv4.address,
        port: port,
        path: path.path.startsWith('/') ? path.path.substring(1) : path.path,
        query: path.hasQuery ? path.query : null,
      );
    }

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

    Future<Map<String, dynamic>> getJson(String path) async {
      final request = await client.getUrl(uri(path));
      request.headers.set('X-LocalDrop-Key', accessKey);
      return decode(await request.close());
    }

    for (final device in [
      ('sender', 'Sender', 'sender-token'),
      ('recipient', 'Recipient', 'recipient-token'),
    ]) {
      final response = await postJson('/api/server/heartbeat', {
        'id': device.$1,
        'name': device.$2,
        'port': 45821,
        'token': device.$3,
      });
      expect(response.statusCode, HttpStatus.ok);
      await response.drain<void>();
    }

    final manifest = ['first.txt', 'second.txt'];
    final request = await client.postUrl(uri('/api/server/request'));
    final body = utf8.encode(
      jsonEncode({
        'senderId': 'sender',
        'recipientId': 'recipient',
        'fileName': 'first.txt',
        'originalSize': 4,
        'transferSize': 4,
        'compressed': false,
        'batchId': 'batch-9',
        'batchIndex': 0,
        'batchTotal': 2,
        'batchFiles': manifest,
      }),
    );
    request
      ..headers.set('X-LocalDrop-Key', accessKey)
      ..headers.contentType = ContentType.json
      ..contentLength = body.length
      ..add(body);
    final approvalFuture = request.close();

    Map<String, dynamic>? pending;
    for (var attempt = 0; attempt < 50 && pending == null; attempt++) {
      final listed = await getJson('/api/server/requests?deviceId=recipient');
      final items = listed['requests'] as List<Object?>;
      if (items.isNotEmpty) {
        pending = items.first as Map<String, dynamic>;
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(pending, isNotNull);
    expect(pending!['batchId'], 'batch-9');
    expect(pending['batchIndex'], 0);
    expect(pending['batchTotal'], 2);
    expect(pending['batchFiles'], manifest);

    final decision = await postJson('/api/server/decision', {
      'id': pending['id'],
      'deviceId': 'recipient',
      'accept': true,
    });
    expect(decision.statusCode, HttpStatus.ok);
    await decision.drain<void>();

    final approved = await decode(
      await approvalFuture.timeout(const Duration(seconds: 3)),
    );
    final ticket = approved['ticket'] as String;
    final upload = await client.postUrl(
      uri(
        Uri(
          path: '/api/server/upload',
          queryParameters: {'ticket': ticket, 'senderId': 'sender'},
        ).toString(),
      ),
    );
    upload
      ..headers.set('X-LocalDrop-Key', accessKey)
      ..contentLength = 4
      ..add([1, 2, 3, 4]);
    final uploadResponse = await upload.close();
    expect(uploadResponse.statusCode, HttpStatus.ok);
    await uploadResponse.drain<void>();

    final inbox = await getJson('/api/server/inbox?deviceId=recipient');
    final transfer =
        (inbox['transfers'] as List<Object?>).single as Map<String, dynamic>;
    expect(transfer['batchId'], 'batch-9');
    expect(transfer['batchIndex'], 0);
    expect(transfer['batchTotal'], 2);

    final invalid = await postJson('/api/server/request', {
      'senderId': 'sender',
      'recipientId': 'recipient',
      'fileName': 'bad.txt',
      'originalSize': 4,
      'transferSize': 4,
      'compressed': false,
      'batchId': 'batch-9',
      'batchIndex': 2,
      'batchTotal': 2,
    });
    expect(invalid.statusCode, HttpStatus.badRequest);
    await invalid.drain<void>();
  });
}
