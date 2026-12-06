import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

const MethodChannel _channel = MethodChannel('localdrop/platform');

/// A single item (or group of items) read from the system clipboard.
sealed class ClipboardPayload {
  const ClipboardPayload();
}

final class ClipboardText extends ClipboardPayload {
  const ClipboardText(this.text);

  final String text;
}

final class ClipboardFiles extends ClipboardPayload {
  const ClipboardFiles(this.paths, {this.temporary = false});

  final List<String> paths;

  /// True when the paths were copied into this app's temporary directory.
  final bool temporary;
}

final class ClipboardImage extends ClipboardPayload {
  const ClipboardImage(this.bytes, {this.name = 'clipboard.png'});

  final Uint8List bytes;
  final String name;
}

/// Reads text, images, files, or folders from the system clipboard.
///
/// Windows and Android use the native `localdrop/platform` channel. Other
/// platforms fall back to text-only clipboard access.
Future<ClipboardPayload?> readClipboard() async {
  try {
    final map = await _channel.invokeMapMethod<String, Object?>('getClipboard');
    final payload = _payloadFromMap(map);
    if (payload != null) return payload;
  } on MissingPluginException {
    // Fall through to the Flutter text clipboard.
  } on PlatformException {
    // Fall through to the Flutter text clipboard.
  }

  try {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text;
    if (text != null && text.isNotEmpty) return ClipboardText(text);
  } on Object {
    // No usable clipboard data.
  }
  return null;
}

ClipboardPayload? _payloadFromMap(Map<String, Object?>? map) {
  if (map == null) return null;
  switch (map['type']) {
    case 'text':
      final text = map['text'];
      if (text is String && text.isNotEmpty) return ClipboardText(text);
    case 'files':
      final values = map['files'];
      if (values is List) {
        final paths = values
            .whereType<String>()
            .where((path) => path.trim().isNotEmpty)
            .toList(growable: false);
        if (paths.isNotEmpty) {
          return ClipboardFiles(paths, temporary: map['temporary'] == true);
        }
      }
    case 'image':
      final bytes = map['bytes'];
      final name = map['name'];
      final data = bytes is Uint8List
          ? bytes
          : bytes is List
          ? Uint8List.fromList(bytes.whereType<int>().toList())
          : null;
      if (data != null && data.isNotEmpty) {
        return ClipboardImage(
          data,
          name: name is String && name.trim().isNotEmpty
              ? name.trim()
              : 'clipboard.png',
        );
      }
  }
  return null;
}

/// Writes clipboard text to a temporary file that can be sent as a normal file.
Future<File> writeClipboardText(String text) async {
  final directory = await clipboardTempDirectory();
  final file = await _uniqueFile(directory, 'Clipboard text', '.txt');
  await file.writeAsString(text, flush: true);
  return file;
}

/// Writes clipboard image bytes to a temporary file that can be sent.
Future<File> writeClipboardImage(ClipboardImage image) async {
  final directory = await clipboardTempDirectory();
  final extension = _imageExtension(image.name);
  final file = await _uniqueFile(directory, 'Clipboard image', extension);
  await file.writeAsBytes(image.bytes, flush: true);
  return file;
}

Future<File> _uniqueFile(
  Directory directory,
  String baseName,
  String extension,
) async {
  var file = File(
    '${directory.path}${Platform.pathSeparator}$baseName$extension',
  );
  for (var suffix = 2; await file.exists(); suffix++) {
    file = File(
      '${directory.path}${Platform.pathSeparator}$baseName ($suffix)$extension',
    );
  }
  return file;
}

Future<Directory> clipboardTempDirectory() async {
  final temporary = await getTemporaryDirectory();
  final directory = Directory(
    '${temporary.path}${Platform.pathSeparator}localdrop_clipboard',
  );
  if (!await directory.exists()) {
    await directory.create(recursive: true);
  }
  return directory;
}

/// Removes temporary files left by earlier clipboard pastes.
Future<void> clearClipboardTempFiles() async {
  try {
    final temporary = await getTemporaryDirectory();
    final directory = Directory(
      '${temporary.path}${Platform.pathSeparator}localdrop_clipboard',
    );
    if (!await directory.exists()) return;
    await for (final entity in directory.list(followLinks: false)) {
      try {
        await entity.delete(recursive: true);
      } on FileSystemException {
        // A file may still be in use; it will be cleaned up next time.
      }
    }
  } on FileSystemException {
    // Clipboard cleanup is best-effort.
  }
}

String _imageExtension(String name) {
  final dot = name.lastIndexOf('.');
  if (dot <= 0 || dot == name.length - 1) return '.png';
  final extension = name.substring(dot).toLowerCase();
  return RegExp(r'^\.[a-z0-9]{1,8}$').hasMatch(extension) ? extension : '.png';
}
