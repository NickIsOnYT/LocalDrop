import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import 'transfer_history.dart';

class TransferHistoryScreen extends StatelessWidget {
  const TransferHistoryScreen({
    super.key,
    required this.entries,
    required this.onClear,
    required this.onRemoveEntry,
    required this.historyEnabled,
    required this.maxEntries,
  });

  final ValueListenable<List<TransferHistoryEntry>> entries;
  final VoidCallback onClear;
  final void Function(String id) onRemoveEntry;
  final bool historyEnabled;
  final int? maxEntries;

  String get _retentionLabel {
    if (!historyEnabled) return 'History is turned off in Settings.';
    if (maxEntries == null) return 'Keeping all transfers.';
    return maxEntries == 1
        ? 'Keeping the latest transfer.'
        : 'Keeping the latest $maxEntries transfers.';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Transfer history'),
        actions: [
          ValueListenableBuilder<List<TransferHistoryEntry>>(
            valueListenable: entries,
            builder: (context, value, child) => TextButton.icon(
              onPressed: value.isEmpty ? null : onClear,
              icon: const Icon(Icons.delete_sweep_outlined, size: 19),
              label: const Text('Clear'),
              style: TextButton.styleFrom(
                foregroundColor: const Color(0xFFFF8B80),
                disabledForegroundColor: const Color(0xFF5A6065),
              ),
            ),
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 900),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 16, 24, 4),
                  child: Text(
                    _retentionLabel,
                    style: const TextStyle(
                      color: Color(0xFFADB3B7),
                      fontSize: 12,
                    ),
                  ),
                ),
                Expanded(
                  child: ValueListenableBuilder<List<TransferHistoryEntry>>(
                    valueListenable: entries,
                    builder: (context, value, child) {
                      if (value.isEmpty) {
                        return _EmptyHistory(historyEnabled: historyEnabled);
                      }
                      return ListView.separated(
                        padding: const EdgeInsets.fromLTRB(24, 8, 24, 28),
                        itemCount: value.length,
                        separatorBuilder: (context, index) =>
                            const SizedBox(height: 8),
                        itemBuilder: (context, index) => _HistoryRow(
                          entry: value[index],
                          onRemove: () => onRemoveEntry(value[index].id),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _EmptyHistory extends StatelessWidget {
  const _EmptyHistory({required this.historyEnabled});

  final bool historyEnabled;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.history_rounded,
              size: 44,
              color: Color(0xFFADB3B7),
            ),
            const SizedBox(height: 14),
            Text(
              historyEnabled ? 'No transfers yet' : 'History is turned off',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 6),
            Text(
              historyEnabled
                  ? 'Files you send and receive will appear here.'
                  : 'Turn history back on in Settings to record new transfers.',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Color(0xFFADB3B7), fontSize: 13),
            ),
          ],
        ),
      ),
    );
  }
}

class _HistoryRow extends StatelessWidget {
  const _HistoryRow({required this.entry, required this.onRemove});

  final TransferHistoryEntry entry;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final sent = entry.direction == TransferDirection.sent;
    final unfinished = entry.status != TransferHistoryStatus.completed;
    final color = unfinished
        ? const Color(0xFFFFB86B)
        : sent
        ? const Color(0xFFB7E27A)
        : const Color(0xFF82B1FF);
    final statusLabel = switch (entry.status) {
      TransferHistoryStatus.completed => null,
      TransferHistoryStatus.cancelled => 'Cancelled',
      TransferHistoryStatus.conflicted => 'Name conflict',
    };
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF1A1D20),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFF303438)),
      ),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(11),
            ),
            child: Icon(
              sent ? Icons.arrow_upward_rounded : Icons.arrow_downward_rounded,
              color: color,
              size: 21,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  entry.fileName,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 4),
                Text(
                  '${sent ? 'To' : 'From'} ${entry.peerName}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Color(0xFFADB3B7),
                    fontSize: 12,
                  ),
                ),
                if (statusLabel != null) ...[
                  const SizedBox(height: 4),
                  Text(
                    statusLabel,
                    style: const TextStyle(
                      color: Color(0xFFFFB86B),
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 12),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                formatHistoryBytes(entry.size),
                style: const TextStyle(color: Color(0xFFADB3B7), fontSize: 12),
              ),
              const SizedBox(height: 4),
              Text(
                formatHistoryTime(entry.timestamp),
                style: const TextStyle(color: Color(0xFF7E8589), fontSize: 11),
              ),
            ],
          ),
          const SizedBox(width: 4),
          IconButton(
            onPressed: onRemove,
            tooltip: 'Remove from history',
            visualDensity: VisualDensity.compact,
            icon: const Icon(
              Icons.close_rounded,
              size: 18,
              color: Color(0xFF7E8589),
            ),
          ),
        ],
      ),
    );
  }
}
