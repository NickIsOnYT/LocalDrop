import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// The direction of a completed transfer.
enum TransferDirection { sent, received }

/// How long completed transfers are kept in the history.
enum HistoryRetention {
  keepAll,
  latest10,
  latest25,
  latest50,
  latest100,
  latest250,
  oneDay,
  sevenDays,
  thirtyDays,
  ninetyDays,
}

extension HistoryRetentionDetails on HistoryRetention {
  String get label => switch (this) {
    HistoryRetention.keepAll => 'Keep all transfers',
    HistoryRetention.latest10 => 'Keep latest 10 transfers',
    HistoryRetention.latest25 => 'Keep latest 25 transfers',
    HistoryRetention.latest50 => 'Keep latest 50 transfers',
    HistoryRetention.latest100 => 'Keep latest 100 transfers',
    HistoryRetention.latest250 => 'Keep latest 250 transfers',
    HistoryRetention.oneDay => 'Clear after 1 day',
    HistoryRetention.sevenDays => 'Clear after 7 days',
    HistoryRetention.thirtyDays => 'Clear after 30 days',
    HistoryRetention.ninetyDays => 'Clear after 90 days',
  };

  int? get maxEntries => switch (this) {
    HistoryRetention.latest10 => 10,
    HistoryRetention.latest25 => 25,
    HistoryRetention.latest50 => 50,
    HistoryRetention.latest100 => 100,
    HistoryRetention.latest250 => 250,
    _ => null,
  };

  Duration? get maxAge => switch (this) {
    HistoryRetention.oneDay => const Duration(days: 1),
    HistoryRetention.sevenDays => const Duration(days: 7),
    HistoryRetention.thirtyDays => const Duration(days: 30),
    HistoryRetention.ninetyDays => const Duration(days: 90),
    _ => null,
  };
}

HistoryRetention historyRetentionFromName(Object? value) {
  if (value is String) {
    for (final option in HistoryRetention.values) {
      if (option.name == value) return option;
    }
  }
  return HistoryRetention.keepAll;
}

class TransferHistoryEntry {
  const TransferHistoryEntry({
    required this.id,
    required this.timestamp,
    required this.direction,
    required this.fileName,
    required this.peerName,
    required this.size,
  });

  final String id;
  final DateTime timestamp;
  final TransferDirection direction;
  final String fileName;
  final String peerName;
  final int size;

  Map<String, Object?> toJson() => {
    'id': id,
    'timestamp': timestamp.toIso8601String(),
    'direction': direction.name,
    'fileName': fileName,
    'peerName': peerName,
    'size': size,
  };

  static TransferHistoryEntry? tryFromJson(Object? value) {
    if (value is! Map) return null;
    final id = value['id'];
    final timestamp = value['timestamp'];
    final directionName = value['direction'];
    final fileName = value['fileName'];
    final peerName = value['peerName'];
    final size = value['size'];
    if (id is! String ||
        id.isEmpty ||
        timestamp is! String ||
        directionName is! String ||
        fileName is! String ||
        fileName.isEmpty ||
        peerName is! String ||
        size is! int ||
        size < 0) {
      return null;
    }
    final parsedTimestamp = DateTime.tryParse(timestamp);
    if (parsedTimestamp == null) return null;
    TransferDirection? direction;
    for (final candidate in TransferDirection.values) {
      if (candidate.name == directionName) {
        direction = candidate;
        break;
      }
    }
    if (direction == null) return null;
    return TransferHistoryEntry(
      id: id,
      timestamp: parsedTimestamp,
      direction: direction,
      fileName: fileName,
      peerName: peerName,
      size: size,
    );
  }
}

/// Removes entries that fall outside [retention].
///
/// [entries] must be ordered newest first.
List<TransferHistoryEntry> applyHistoryRetention(
  List<TransferHistoryEntry> entries,
  HistoryRetention retention, {
  DateTime? now,
}) {
  final maxAge = retention.maxAge;
  final cutoff = maxAge == null
      ? null
      : (now ?? DateTime.now()).subtract(maxAge);
  var kept = cutoff == null
      ? List<TransferHistoryEntry>.of(entries)
      : entries.where((entry) => !entry.timestamp.isBefore(cutoff)).toList();
  final maxEntries = retention.maxEntries;
  if (maxEntries != null && kept.length > maxEntries) {
    kept = kept.sublist(0, maxEntries);
  }
  return kept;
}

Future<File> transferHistoryFile() async {
  final support = await getApplicationSupportDirectory();
  final directory = Directory(
    '${support.path}${Platform.pathSeparator}LocalDrop',
  );
  await directory.create(recursive: true);
  return File(
    '${directory.path}${Platform.pathSeparator}transfer_history.json',
  );
}

Future<List<TransferHistoryEntry>> loadTransferHistory() async {
  final file = await transferHistoryFile();
  if (!await file.exists()) return const [];
  final decoded = jsonDecode(await file.readAsString());
  if (decoded is! Map<String, dynamic> || decoded['entries'] is! List) {
    throw const FormatException('The saved transfer history is invalid.');
  }
  final entries = <TransferHistoryEntry>[];
  for (final value in decoded['entries'] as List<Object?>) {
    final entry = TransferHistoryEntry.tryFromJson(value);
    if (entry != null) entries.add(entry);
  }
  entries.sort((a, b) => b.timestamp.compareTo(a.timestamp));
  return entries;
}

Future<void> saveTransferHistory(List<TransferHistoryEntry> entries) async {
  final file = await transferHistoryFile();
  await file.writeAsString(
    jsonEncode({
      'entries': entries.map((entry) => entry.toJson()).toList(growable: false),
    }),
    flush: true,
  );
}
