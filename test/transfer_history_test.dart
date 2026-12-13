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
    expect(parsed.status, TransferHistoryStatus.completed);
  });

  test('cancelled and conflicted statuses survive a JSON round trip', () {
    final base = _entry(0, DateTime.utc(2026, 12, 12, 10, 30));
    for (final status in [
      TransferHistoryStatus.cancelled,
      TransferHistoryStatus.conflicted,
    ]) {
      final entry = TransferHistoryEntry(
        id: base.id,
        timestamp: base.timestamp,
        direction: base.direction,
        fileName: base.fileName,
        peerName: base.peerName,
        size: base.size,
        status: status,
      );
      expect(TransferHistoryEntry.tryFromJson(entry.toJson())?.status, status);
    }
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

    final retained = applyHistoryRetention(entries, 25);

    expect(retained, hasLength(25));
    expect(retained.first.id, '0');
    expect(retained.last.id, '24');
  });

  test('no limit leaves the history untouched', () {
    final now = DateTime.utc(2026, 12, 12, 12);
    final entries = [
      _entry(0, now),
      _entry(1, now.subtract(const Duration(days: 400))),
    ];

    final retained = applyHistoryRetention(entries, null);

    expect(retained, hasLength(2));
  });

  test('saved settings migrate to a numeric limit', () {
    expect(historyLimitFromSettings({'historyMaxEntries': 25}), 25);
    expect(historyLimitFromSettings({'historyRetention': 'latest50'}), 50);
    expect(historyLimitFromSettings({'historyRetention': 'sevenDays'}), isNull);
    expect(historyLimitFromSettings({}), isNull);
    expect(historyLimitFromSettings({'historyMaxEntries': 0}), isNull);
    expect(
      historyLimitFromSettings({'historyMaxEntries': 999999}),
      maxHistoryEntries,
    );
  });

  test('history can be disabled in settings', () {
    expect(historyEnabledFromSettings({'historyEnabled': false}), isFalse);
    expect(historyEnabledFromSettings({'historyEnabled': true}), isTrue);
    expect(historyEnabledFromSettings({}), isTrue);
  });
}
