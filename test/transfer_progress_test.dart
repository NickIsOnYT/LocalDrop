import 'package:flutter_test/flutter_test.dart';
import 'package:localdrop/src/local_share_service.dart';

void main() {
  group('TransferProgress', () {
    test('reports a fraction only while sending', () {
      const sending = TransferProgress(
        phase: TransferPhase.sending,
        sent: 25,
        total: 100,
      );
      expect(sending.fraction, 0.25);

      const waiting = TransferProgress(phase: TransferPhase.awaitingApproval);
      expect(waiting.fraction, isNull);
    });

    test('treats an empty sending transfer as complete', () {
      const empty = TransferProgress(phase: TransferPhase.sending);
      expect(empty.fraction, 1);
    });
  });
}
