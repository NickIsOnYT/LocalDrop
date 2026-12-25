import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localdrop/src/local_share_service.dart';
import 'package:localdrop/src/nearby_device.dart';

void main() {
  test(
    'multi-file sends announce a batch manifest and tag each approval',
    () async {
      final batchRequests = <Map<String, dynamic>>[];
      final approvals = <Map<String, String>>[];
      var uploads = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final subscription = server.listen((request) async {
        final response = request.response;
        try {
          if (request.uri.path == '/api/batch') {
            final body = await utf8.decoder.bind(request).join();
            batchRequests.add(jsonDecode(body) as Map<String, dynamic>);
            response.statusCode = HttpStatus.ok;
          } else if (request.uri.path == '/api/request') {
            await request.drain<void>();
            approvals.add({
              'id': request.headers.value('X-LocalDrop-Batch-Id') ?? '',
              'index': request.headers.value('X-LocalDrop-Batch-Index') ?? '',
              'total': request.headers.value('X-LocalDrop-Batch-Total') ?? '',
            });
            response.statusCode = HttpStatus.ok;
            response.write('ticket');
          } else if (request.uri.path == '/api/upload') {
            await request.drain<void>();
            uploads++;
            response.statusCode = HttpStatus.ok;
            response.write('File received.');
          } else {
            response.statusCode = HttpStatus.notFound;
          }
        } on Object {
          response.statusCode = HttpStatus.badRequest;
        }
        await response.close();
      });
      final directory = await Directory.systemTemp.createTemp(
        'localdrop-batch',
      );
      final first = File('${directory.path}${Platform.pathSeparator}one.txt');
      final second = File('${directory.path}${Platform.pathSeparator}two.txt');
      await first.writeAsString('one');
      await second.writeAsString('two');
      final service = LocalShareService(
        deviceName: 'Batch sender',
        onIncomingTransfer: (_) async => false,
        onIncomingProgress: (_) {},
        onIncomingTransferEnded: (_) {},
        onTransferReceived: (_) {},
        saveDirectory: () => null,
      );
      final device = NearbyDevice(
        id: 'receiver',
        name: 'Receiver',
        address: InternetAddress.loopbackIPv4.address,
        port: server.port,
        token: 'token',
        lastSeen: DateTime.now(),
        protocol: 2,
      );
      try {
        await service.announceTransferBatch(
          device,
          batchId: 'batch-1',
          files: ['one.txt', 'two.txt'],
        );
        await service.sendFile(
          first,
          device,
          batchId: 'batch-1',
          batchIndex: 0,
          batchTotal: 2,
          batchFiles: ['one.txt', 'two.txt'],
        );
        await service.sendFile(
          second,
          device,
          batchId: 'batch-1',
          batchIndex: 1,
          batchTotal: 2,
          batchFiles: ['one.txt', 'two.txt'],
        );
      } finally {
        await service.dispose();
        await subscription.cancel();
        await server.close(force: true);
        await directory.delete(recursive: true);
      }

      expect(batchRequests, hasLength(1));
      expect(batchRequests.single['batchId'], 'batch-1');
      expect(batchRequests.single['total'], 2);
      expect(batchRequests.single['files'], ['one.txt', 'two.txt']);
      expect(approvals, hasLength(2));
      expect(approvals[0]['id'], 'batch-1');
      expect(approvals[0]['index'], '0');
      expect(approvals[0]['total'], '2');
      expect(approvals[1]['id'], 'batch-1');
      expect(approvals[1]['index'], '1');
      expect(approvals[1]['total'], '2');
      expect(uploads, 2);
    },
  );
}
