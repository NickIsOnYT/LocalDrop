import 'package:flutter_test/flutter_test.dart';
import 'package:localdrop/src/transfer_history.dart';

TransferHistoryEntry _entry(int index, DateTime timestamp) {
  return TransferHistoryEntry(
    id: '$index',
    timestamp: timestamp,
    direction: index.isEven
        ? TransferDirection.sent
        : TransferDirection.received,
    fileName: 'file-$index.txt',
    peerName: 'Device $index',
    size: index * 10,
  );
}

void main() {
  test('history entries survive a JSON round trip', () {
    final timestamp = DateTime.utc(2026, 12, 12, 10, 30);
    final entry = _entry(3, timestamp);
    final parsed = TransferHistoryEntry.tryFromJson(entry.toJson());

    expect(parsed, isNotNull);
    expect(parsed!.id, entry.id);
    expect(parsed.timestamp, timestamp);
    expect(parsed.direction, TransferDirection.received);
    expect(parsed.fileName, entry.fileName);
    expect(parsed.peerName, entry.peerName);
    expect(parsed.size, entry.size);
  });

  test('invalid history entries are ignored', () {
    expect(TransferHistoryEntry.tryFromJson(null), isNull);
    expect(TransferHistoryEntry.tryFromJson(<String, Object?>{}), isNull);
    expect(
      TransferHistoryEntry.tryFromJson({
        'id': '1',
        'timestamp': 'not a date',
        'direction': 'sent',
        'fileName': 'file.txt',
        'peerName': 'Device',
        'size': 1,
      }),
      isNull,
    );
    expect(
      TransferHistoryEntry.tryFromJson({
        'id': '1',
        'timestamp': '2026-12-12T10:30:00.000Z',
        'direction': 'sideways',
        'fileName': 'file.txt',
        'peerName': 'Device',
        'size': 1,
      }),
      isNull,
    );
  });

  test('entry limits keep the newest transfers', () {
    final now = DateTime.utc(2026, 12, 12, 12);
    final entries = [
      for (var index = 0; index < 30; index++)
        _entry(index, now.subtract(Duration(minutes: index))),
    ];

    final retained = applyHistoryRetention(
      entries,
      HistoryRetention.latest25,
      now: now,
    );

    expect(retained, hasLength(25));
    expect(retained.first.id, '0');
    expect(retained.last.id, '24');
  });

  test('age limits remove old transfers', () {
    final now = DateTime.utc(2026, 12, 12, 12);
    final entries = [
      _entry(0, now.subtract(const Duration(hours: 1))),
      _entry(1, now.subtract(const Duration(days: 2))),
      _entry(2, now.subtract(const Duration(days: 10))),
    ];

    final retained = applyHistoryRetention(
      entries,
      HistoryRetention.sevenDays,
      now: now,
    );

    expect(retained.map((entry) => entry.id), ['0', '1']);
  });

  test('keep all leaves the history untouched', () {
    final now = DateTime.utc(2026, 12, 12, 12);
    final entries = [
      _entry(0, now),
      _entry(1, now.subtract(const Duration(days: 400))),
    ];

    final retained = applyHistoryRetention(
      entries,
      HistoryRetention.keepAll,
      now: now,
    );

    expect(retained, hasLength(2));
  });

  test('retention names fall back to keep all', () {
    expect(
      historyRetentionFromName(HistoryRetention.latest50.name),
      HistoryRetention.latest50,
    );
    expect(historyRetentionFromName('unknown'), HistoryRetention.keepAll);
    expect(historyRetentionFromName(null), HistoryRetention.keepAll);
  });
}
