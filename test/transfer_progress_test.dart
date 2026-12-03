import 'package:flutter_test/flutter_test.dart';
import 'package:localdrop/src/local_share_service.dart';

void main() {
  group('TransferProgress', () {
    test('reports a fraction while sending or receiving', () {
      const sending = TransferProgress(
        phase: TransferPhase.sending,
        sent: 25,
        total: 100,
      );
      expect(sending.fraction, 0.25);

      const receiving = TransferProgress(
        phase: TransferPhase.receiving,
        sent: 50,
        total: 200,
      );
      expect(receiving.fraction, 0.25);

      const waiting = TransferProgress(phase: TransferPhase.awaitingApproval);
      expect(waiting.fraction, isNull);
    });

    test('treats an empty transfer as complete', () {
      const empty = TransferProgress(phase: TransferPhase.sending);
      expect(empty.fraction, 1);

      const emptyReceive = TransferProgress(phase: TransferPhase.receiving);
      expect(emptyReceive.fraction, 1);
    });
  });

  group('TransferCancellation', () {
    test('notifies listeners once when cancelled', () {
      final cancellation = TransferCancellation();
      var calls = 0;
      cancellation.addListener(() => calls++);

      cancellation.cancel();
      cancellation.cancel();

      expect(cancellation.isCancelled, isTrue);
      expect(calls, 1);
    });

    test('throws after cancellation', () {
      final cancellation = TransferCancellation()..cancel();
      expect(
        () => cancellation.throwIfCancelled(),
        throwsA(isA<TransferCancelledException>()),
      );
    });
  });
}
