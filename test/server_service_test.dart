import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:localdrop/src/server_service.dart';
import 'package:localdrop/src/transfer_history.dart';

void main() {
  test('server authenticates devices and relays approved files', () async {
    final logged = <TransferHistoryEntry>[];
    final service = LocalDropServerService(onTransferLogged: logged.add);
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
      Map<String, Object> body, {
      String key = '',
    }) async {
      final request = await client.postUrl(uri(path));
      final bytes = utf8.encode(jsonEncode(body));
      request
        ..headers.set('X-LocalDrop-Key', key)
        ..headers.contentType = ContentType.json
        ..contentLength = bytes.length
        ..add(bytes);
      return request.close();
    }

    Future<Map<String, dynamic>> decode(HttpClientResponse response) async =>
        jsonDecode(await utf8.decoder.bind(response).join())
            as Map<String, dynamic>;

    final unauthorized = await postJson('/api/server/heartbeat', const {
      'id': 'sender',
      'name': 'Sender',
      'port': 45821,
      'token': 'sender-token',
    });
    expect(unauthorized.statusCode, HttpStatus.forbidden);
    await unauthorized.drain<void>();

    for (final device in [
      ('sender', 'Sender', 'sender-token'),
      ('recipient', 'Recipient', 'recipient-token'),
    ]) {
      final response = await postJson('/api/server/heartbeat', {
        'id': device.$1,
        'name': device.$2,
        'port': 45821,
        'token': device.$3,
      }, key: accessKey);
      expect(response.statusCode, HttpStatus.ok);
      await response.drain<void>();
    }

    final senderRequest = await client.postUrl(uri('/api/server/request'));
    final senderBody = utf8.encode(
      jsonEncode({
        'senderId': 'sender',
        'recipientId': 'recipient',
        'fileName': 'sample.txt',
        'originalSize': 4,
        'transferSize': 4,
        'compressed': false,
      }),
    );
    senderRequest
      ..headers.set('X-LocalDrop-Key', accessKey)
      ..headers.contentType = ContentType.json
      ..contentLength = senderBody.length
      ..add(senderBody);
    final approvalFuture = senderRequest.close();

    Map<String, dynamic>? pendingRequest;
    for (var attempt = 0; attempt < 50 && pendingRequest == null; attempt++) {
      final requests = await client.getUrl(
        uri('/api/server/requests?deviceId=recipient'),
      );
      requests.headers.set('X-LocalDrop-Key', accessKey);
      final listed = await decode(await requests.close());
      final items = listed['requests'] as List<Object?>;
      if (items.isNotEmpty) {
        pendingRequest = items.first as Map<String, dynamic>;
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(pendingRequest, isNotNull);

    final decision = await postJson('/api/server/decision', {
      'id': pendingRequest!['id'] as String,
      'deviceId': 'recipient',
      'accept': true,
    }, key: accessKey);
    expect(decision.statusCode, HttpStatus.ok);
    await decision.drain<void>();

    final approved = await decode(
      await approvalFuture.timeout(const Duration(seconds: 3)),
    );
    final ticket = approved['ticket'] as String;
    final uploadUri = Uri(
      path: '/api/server/upload',
      queryParameters: {'ticket': ticket, 'senderId': 'sender'},
    );
    final uploadRequest = await client.postUrl(uri(uploadUri.toString()));
    uploadRequest
      ..headers.set('X-LocalDrop-Key', accessKey)
      ..contentLength = 4
      ..add([1, 2, 3, 4]);
    final uploaded = await uploadRequest.close();
    expect(uploaded.statusCode, HttpStatus.ok);
    await uploaded.drain<void>();
    expect(logged, hasLength(1));
    expect(logged.single.direction, TransferDirection.received);
    expect(logged.single.fileName, 'sample.txt');
    expect(logged.single.peerName, 'Sender');

    final inboxRequest = await client.getUrl(
      uri('/api/server/inbox?deviceId=recipient'),
    );
    inboxRequest.headers.set('X-LocalDrop-Key', accessKey);
    final inbox = await decode(await inboxRequest.close());
    final transfer =
        (inbox['transfers'] as List<Object?>).single as Map<String, dynamic>;
    expect(transfer['fileName'], 'sample.txt');

    final downloadUri = Uri(
      path: '/api/server/download',
      queryParameters: {'id': ticket, 'deviceId': 'recipient'},
    );
    final downloadRequest = await client.getUrl(uri(downloadUri.toString()));
    downloadRequest.headers.set('X-LocalDrop-Key', accessKey);
    final download = await downloadRequest.close();
    expect(
      await download.fold<List<int>>(
        [],
        (bytes, chunk) => bytes..addAll(chunk),
      ),
      [1, 2, 3, 4],
    );

    final finished = await postJson('/api/server/finish', {
      'id': ticket,
      'deviceId': 'recipient',
    }, key: accessKey);
    expect(finished.statusCode, HttpStatus.ok);
    await finished.drain<void>();
    expect(logged, hasLength(2));
    expect(logged.last.direction, TransferDirection.sent);
    expect(logged.last.fileName, 'sample.txt');
    expect(logged.last.peerName, 'Recipient');
    expect(logged.last.status, TransferHistoryStatus.completed);

    // A relayed transfer that the recipient stops on a name conflict is still
    // recorded, marked as conflicted.
    final retryRequest = await client.postUrl(uri('/api/server/request'));
    final retryBody = utf8.encode(
      jsonEncode({
        'senderId': 'sender',
        'recipientId': 'recipient',
        'fileName': 'collision.txt',
        'originalSize': 4,
        'transferSize': 4,
        'compressed': false,
      }),
    );
    retryRequest
      ..headers.set('X-LocalDrop-Key', accessKey)
      ..headers.contentType = ContentType.json
      ..contentLength = retryBody.length
      ..add(retryBody);
    final retryApproval = retryRequest.close();

    Map<String, dynamic>? retryPending;
    for (var attempt = 0; attempt < 50 && retryPending == null; attempt++) {
      final requests = await client.getUrl(
        uri('/api/server/requests?deviceId=recipient'),
      );
      requests.headers.set('X-LocalDrop-Key', accessKey);
      final listed = await decode(await requests.close());
      final items = listed['requests'] as List<Object?>;
      if (items.isNotEmpty) {
        retryPending = items.first as Map<String, dynamic>;
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(retryPending, isNotNull);

    final retryDecision = await postJson('/api/server/decision', {
      'id': retryPending!['id'] as String,
      'deviceId': 'recipient',
      'accept': true,
    }, key: accessKey);
    expect(retryDecision.statusCode, HttpStatus.ok);
    await retryDecision.drain<void>();

    final retryApproved = await decode(
      await retryApproval.timeout(const Duration(seconds: 3)),
    );
    final retryTicket = retryApproved['ticket'] as String;
    final retryUploadUri = Uri(
      path: '/api/server/upload',
      queryParameters: {'ticket': retryTicket, 'senderId': 'sender'},
    );
    final retryUpload = await client.postUrl(uri(retryUploadUri.toString()));
    retryUpload
      ..headers.set('X-LocalDrop-Key', accessKey)
      ..contentLength = 4
      ..add([1, 2, 3, 4]);
    final retryUploaded = await retryUpload.close();
    expect(retryUploaded.statusCode, HttpStatus.ok);
    await retryUploaded.drain<void>();
    expect(logged, hasLength(3));

    final cancelled = await postJson('/api/server/finish', {
      'id': retryTicket,
      'deviceId': 'recipient',
      'cancelled': true,
      'reason': 'conflict',
    }, key: accessKey);
    expect(cancelled.statusCode, HttpStatus.ok);
    await cancelled.drain<void>();
    expect(logged, hasLength(4));
    expect(logged.last.direction, TransferDirection.sent);
    expect(logged.last.fileName, 'collision.txt');
    expect(logged.last.peerName, 'Recipient');
    expect(logged.last.status, TransferHistoryStatus.conflicted);

    service.setRelayMode(false);
    final heartbeat = await postJson('/api/server/heartbeat', const {
      'id': 'sender',
      'name': 'Sender',
      'port': 45821,
      'token': 'sender-token',
    }, key: accessKey);
    expect((await decode(heartbeat))['mode'], 'discovery');

    final discoverySend = await postJson('/api/server/request', const {
      'senderId': 'sender',
      'recipientId': 'recipient',
      'fileName': 'sample.txt',
      'originalSize': 4,
      'transferSize': 4,
      'compressed': false,
    }, key: accessKey);
    expect(discoverySend.statusCode, HttpStatus.conflict);
    await discoverySend.drain<void>();
  });
}
