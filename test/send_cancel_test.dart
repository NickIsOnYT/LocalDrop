import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localdrop/src/local_share_service.dart';
import 'package:localdrop/src/nearby_device.dart';

void main() {
  LocalShareService buildService() => LocalShareService(
    deviceName: 'Test sender',
    onIncomingTransfer: (_) async => false,
    onIncomingProgress: (_) {},
    onIncomingTransferEnded: (_) {},
    onTransferReceived: (_) {},
    saveDirectory: () => null,
  );

  test('cancelling a send aborts the upload', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final subscription = server.listen((request) async {
      final response = request.response;
      try {
        if (request.uri.path == '/api/request') {
          response.statusCode = HttpStatus.ok;
          response.write('test-ticket');
          await response.close();
          return;
        }
        if (request.uri.path == '/api/upload') {
          await for (final _ in request) {
            await Future<void>.delayed(const Duration(milliseconds: 15));
          }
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

    final directory = await Directory.systemTemp.createTemp('localdrop-test');
    final file = File('${directory.path}${Platform.pathSeparator}payload.bin');
    await file.writeAsBytes(List<int>.filled(8 * 1024 * 1024, 7));
    final service = buildService();
    final cancellation = TransferCancellation();
    var cancelled = false;
    final progress = <TransferProgress>[];

    try {
      await expectLater(
        service.sendFile(
          file,
          NearbyDevice(
            id: 'receiver',
            name: 'Receiver',
            address: InternetAddress.loopbackIPv4.address,
            port: server.port,
            token: 'token',
            lastSeen: DateTime.now(),
          ),
          cancellation: cancellation,
          onProgress: (update) {
            progress.add(update);
            if (!cancelled && (update.sent > 0)) {
              cancelled = true;
              cancellation.cancel();
            }
          },
        ),
        throwsA(isA<TransferCancelledException>()),
      );
    } finally {
      await service.dispose();
      await subscription.cancel();
      await server.close(force: true);
      await directory.delete(recursive: true);
    }

    expect(cancelled, isTrue);
    expect(progress, isNotEmpty);
    expect(progress.last.fraction, lessThan(1));
  });

  test('cancelling waits for approval ends the send immediately', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final subscription = server.listen((request) {
      // Leave /api/request open so the sender stays in the approval phase.
      if (request.uri.path != '/api/request') {
        request.response.statusCode = HttpStatus.notFound;
        unawaited(request.response.close());
      }
    });

    final directory = await Directory.systemTemp.createTemp('localdrop-test');
    final file = File('${directory.path}${Platform.pathSeparator}payload.bin');
    await file.writeAsBytes(List<int>.filled(1024, 7));
    final service = buildService();
    final cancellation = TransferCancellation();
    var reachedApproval = false;

    try {
      final send = service.sendFile(
        file,
        NearbyDevice(
          id: 'receiver',
          name: 'Receiver',
          address: InternetAddress.loopbackIPv4.address,
          port: server.port,
          token: 'token',
          lastSeen: DateTime.now(),
        ),
        cancellation: cancellation,
        onProgress: (update) {
          if (update.phase == TransferPhase.awaitingApproval &&
              !reachedApproval) {
            reachedApproval = true;
            Timer(const Duration(milliseconds: 100), cancellation.cancel);
          }
        },
      );
      await expectLater(
        send.timeout(const Duration(seconds: 3)),
        throwsA(isA<TransferCancelledException>()),
      );
    } finally {
      await service.dispose();
      await subscription.cancel();
      await server.close(force: true);
      await directory.delete(recursive: true);
    }

    expect(reachedApproval, isTrue);
  });
}
