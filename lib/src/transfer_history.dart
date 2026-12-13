import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// The direction of a transfer.
enum TransferDirection { sent, received }

/// Whether a transfer finished, was cancelled, or stopped by a name conflict.
enum TransferHistoryStatus { completed, cancelled, conflicted }

/// The largest history limit a user can enter in Settings.
const int maxHistoryEntries = 10000;

/// The default number of entries kept when the user turns on the limit.
const int defaultHistoryEntries = 100;

/// A completed transfer, used by both the client and the server.
class TransferHistoryEntry {
  const TransferHistoryEntry({
    required this.id,
    required this.timestamp,
    required this.direction,
    required this.fileName,
    required this.peerName,
    required this.size,
    this.status = TransferHistoryStatus.completed,
  });

  final String id;
  final DateTime timestamp;
  final TransferDirection direction;
  final String fileName;
  final String peerName;
  final int size;
  final TransferHistoryStatus status;

  Map<String, Object?> toJson() => {
    'id': id,
    'timestamp': timestamp.toIso8601String(),
    'direction': direction.name,
    'fileName': fileName,
    'peerName': peerName,
    'size': size,
    'status': status.name,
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
    final statusName = value['status'];
    var status = TransferHistoryStatus.completed;
    if (statusName is String) {
      for (final candidate in TransferHistoryStatus.values) {
        if (candidate.name == statusName) {
          status = candidate;
          break;
        }
      }
    }
    return TransferHistoryEntry(
      id: id,
      timestamp: parsedTimestamp,
      direction: direction,
      fileName: fileName,
      peerName: peerName,
      size: size,
      status: status,
    );
  }
}

/// Whether transfer history recording is enabled in saved settings.
bool historyEnabledFromSettings(Map<String, dynamic> settings) =>
    settings['historyEnabled'] != false;

/// Reads the client history limit from saved settings.
///
/// Older releases stored a `HistoryRetention`-style name such as `latest25`
/// or `sevenDays`. The count presets are migrated to the equivalent number;
/// age-based settings are migrated to "keep all" because the age options were
/// removed.
int? historyLimitFromSettings(Map<String, dynamic> settings) {
  final direct = settings['historyMaxEntries'];
  if (direct is int) {
    if (direct <= 0) return null;
    return direct.clamp(1, maxHistoryEntries);
  }
  final legacy = settings['historyRetention'];
  if (legacy is String) {
    const migrated = {
      'latest10': 10,
      'latest25': 25,
      'latest50': 50,
      'latest100': 100,
      'latest250': 250,
    };
    final value = migrated[legacy];
    if (value != null) return value;
  }
  return null;
}

/// Removes history entries beyond [maxEntries].
///
/// [entries] must be ordered newest first. A null limit keeps everything.
List<TransferHistoryEntry> applyHistoryRetention(
  List<TransferHistoryEntry> entries,
  int? maxEntries,
) {
  if (maxEntries == null || entries.length <= maxEntries) {
    return List<TransferHistoryEntry>.of(entries);
  }
  return entries.sublist(0, maxEntries);
}

String formatHistoryBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

String formatHistoryTime(DateTime timestamp) {
  final difference = DateTime.now().difference(timestamp);
  if (difference.inSeconds < 60) return 'Just now';
  if (difference.inMinutes < 60) return '${difference.inMinutes} min ago';
  if (difference.inHours < 24) return '${difference.inHours} h ago';
  if (difference.inDays == 1) return 'Yesterday';
  if (difference.inDays < 7) return '${difference.inDays} days ago';
  final local = timestamp.toLocal();
  final month = local.month.toString().padLeft(2, '0');
  final day = local.day.toString().padLeft(2, '0');
  return '${local.year}-$month-$day';
}

Future<File> _historyFile(String directoryName, String fileName) async {
  final support = await getApplicationSupportDirectory();
  final directory = Directory(
    '${support.path}${Platform.pathSeparator}$directoryName',
  );
  await directory.create(recursive: true);
  return File('${directory.path}${Platform.pathSeparator}$fileName');
}

Future<File> transferHistoryFile() =>
    _historyFile('LocalDrop', 'transfer_history.json');

Future<File> serverTransferHistoryFile() =>
    _historyFile('LocalDropServer', 'transfer_history.json');

Future<List<TransferHistoryEntry>> _loadHistoryFile(File file) async {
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

Future<void> _saveHistoryFile(
  File file,
  List<TransferHistoryEntry> entries,
) async {
  await file.writeAsString(
    jsonEncode({
      'entries': entries.map((entry) => entry.toJson()).toList(growable: false),
    }),
    flush: true,
  );
}

Future<List<TransferHistoryEntry>> loadTransferHistory() async =>
    _loadHistoryFile(await transferHistoryFile());

Future<void> saveTransferHistory(List<TransferHistoryEntry> entries) async =>
    _saveHistoryFile(await transferHistoryFile(), entries);

Future<List<TransferHistoryEntry>> loadServerTransferHistory() async =>
    _loadHistoryFile(await serverTransferHistoryFile());

Future<void> saveServerTransferHistory(
  List<TransferHistoryEntry> entries,
) async => _saveHistoryFile(await serverTransferHistoryFile(), entries);
