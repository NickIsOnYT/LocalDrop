import 'package:flutter_test/flutter_test.dart';
import 'package:localdrop/src/transfer_history.dart';
import 'package:localdrop/src/transfer_history_screen.dart';
import 'package:material_ui/material_ui.dart';

TransferHistoryEntry _entry({
  required String id,
  required TransferDirection direction,
  required String fileName,
  required String peerName,
  required int size,
  TransferHistoryStatus status = TransferHistoryStatus.completed,
}) {
  return TransferHistoryEntry(
    id: id,
    timestamp: DateTime.now(),
    direction: direction,
    fileName: fileName,
    peerName: peerName,
    size: size,
    status: status,
  );
}

void main() {
  testWidgets('history screen shows the empty state and clear button', (
    tester,
  ) async {
    final entries = ValueNotifier<List<TransferHistoryEntry>>(const []);
    addTearDown(entries.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: TransferHistoryScreen(
          entries: entries,
          onClear: () {},
          onRemoveEntry: (_) {},
          historyEnabled: true,
          maxEntries: null,
        ),
      ),
    );

    expect(find.text('Transfer history'), findsOneWidget);
    expect(find.text('No transfers yet'), findsOneWidget);
    expect(find.text('Keeping all transfers.'), findsOneWidget);
    final clearButton = find.widgetWithText(TextButton, 'Clear');
    expect(clearButton, findsOneWidget);
    expect(tester.widget<TextButton>(clearButton).onPressed, isNull);
  });

  testWidgets('history screen lists transfers and clears them', (tester) async {
    final entries = ValueNotifier<List<TransferHistoryEntry>>([
      _entry(
        id: '1',
        direction: TransferDirection.sent,
        fileName: 'report.pdf',
        peerName: 'NickPC',
        size: 2048,
      ),
      _entry(
        id: '2',
        direction: TransferDirection.received,
        fileName: 'photo.png',
        peerName: 'Pixel',
        size: 4096,
        status: TransferHistoryStatus.conflicted,
      ),
    ]);
    addTearDown(entries.dispose);
    var cleared = false;
    String? removedId;

    await tester.pumpWidget(
      MaterialApp(
        home: TransferHistoryScreen(
          entries: entries,
          onClear: () => cleared = true,
          onRemoveEntry: (id) => removedId = id,
          historyEnabled: true,
          maxEntries: 25,
        ),
      ),
    );

    expect(find.text('report.pdf'), findsOneWidget);
    expect(find.text('To NickPC'), findsOneWidget);
    expect(find.text('photo.png'), findsOneWidget);
    expect(find.text('From Pixel'), findsOneWidget);
    expect(find.text('Name conflict'), findsOneWidget);

    await tester.tap(find.byTooltip('Remove from history').first);
    expect(removedId, '1');

    await tester.tap(find.widgetWithText(TextButton, 'Clear'));
    expect(cleared, isTrue);
  });
}
