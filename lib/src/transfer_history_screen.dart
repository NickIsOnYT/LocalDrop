import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import 'transfer_history.dart';

class TransferHistoryScreen extends StatelessWidget {
  const TransferHistoryScreen({
    super.key,
    required this.entries,
    required this.onClear,
    required this.retentionLabel,
  });

  final ValueListenable<List<TransferHistoryEntry>> entries;
  final VoidCallback onClear;
  final String retentionLabel;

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
                    'Auto-clear: $retentionLabel',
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
                      if (value.isEmpty) return const _EmptyHistory();
                      return ListView.separated(
                        padding: const EdgeInsets.fromLTRB(24, 8, 24, 28),
                        itemCount: value.length,
                        separatorBuilder: (context, index) =>
                            const SizedBox(height: 8),
                        itemBuilder: (context, index) =>
                            _HistoryRow(entry: value[index]),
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
  const _EmptyHistory();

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
              'No transfers yet',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 6),
            const Text(
              'Files you send and receive will appear here.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Color(0xFFADB3B7), fontSize: 13),
            ),
          ],
        ),
      ),
    );
  }
}

class _HistoryRow extends StatelessWidget {
  const _HistoryRow({required this.entry});

  final TransferHistoryEntry entry;

  @override
  Widget build(BuildContext context) {
    final sent = entry.direction == TransferDirection.sent;
    final color = sent ? const Color(0xFFB7E27A) : const Color(0xFF82B1FF);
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
              ],
            ),
          ),
          const SizedBox(width: 12),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                _formatHistoryBytes(entry.size),
                style: const TextStyle(color: Color(0xFFADB3B7), fontSize: 12),
              ),
              const SizedBox(height: 4),
              Text(
                _formatHistoryTime(entry.timestamp),
                style: const TextStyle(color: Color(0xFF7E8589), fontSize: 11),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

String _formatHistoryBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

String _formatHistoryTime(DateTime timestamp) {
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
