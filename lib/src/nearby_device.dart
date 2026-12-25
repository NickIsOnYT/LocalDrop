import 'dart:io';

/// The current LocalDrop wire protocol version.
const int localDropProtocolVersion = 2;

/// Discovery beacons keep protocol 1 so older clients still list this device.
const int localDropDiscoveryProtocol = 1;

/// Features supported by this LocalDrop version.
const Set<String> localDropFeatures = <String>{'folders', 'compression'};

/// A server address parsed from user input.
///
/// Accepts a bare IP address or hostname, `host:port`, bracketed IPv6, or a
/// full `http`/`https` URL. A full URL can also supply the port and TLS flag.
class ServerAddressInput {
  const ServerAddressInput({
    required this.host,
    this.port,
    this.useTls = false,
  });

  final String host;
  final int? port;
  final bool useTls;
}

ServerAddressInput? parseServerAddressInput(String input) {
  final value = input.trim();
  if (value.isEmpty || value.contains(RegExp(r'\s'))) return null;

  if (value.contains('://')) {
    final uri = Uri.tryParse(value);
    if (uri == null ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/')) {
      return null;
    }
    return ServerAddressInput(
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      useTls: uri.scheme.toLowerCase() == 'https',
    );
  }

  final address = InternetAddress.tryParse(value);
  if (address != null) {
    return ServerAddressInput(host: address.address);
  }

  final uri = Uri.tryParse('http://$value');
  if (uri == null ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      (uri.path.isNotEmpty && uri.path != '/')) {
    return null;
  }
  return ServerAddressInput(
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
  );
}

class NearbyDevice {
  const NearbyDevice({
    required this.id,
    required this.name,
    required this.address,
    required this.port,
    required this.token,
    required this.lastSeen,
    this.serverPresetId,
    this.serverDeviceId,
    this.serverAddress,
    this.serverPort,
    this.serverAccessKey,
    this.serverUsesTls = false,
    this.isRelay = false,
    this.protocol = 1,
    this.features = const <String>{},
  });

  final String id;
  final String name;
  final String address;
  final int port;
  final String token;
  final DateTime lastSeen;
  final String? serverPresetId;
  final String? serverDeviceId;
  final String? serverAddress;
  final int? serverPort;
  final String? serverAccessKey;
  final bool serverUsesTls;
  final bool isRelay;

  /// The highest LocalDrop protocol version advertised by the peer.
  final int protocol;

  /// Optional features advertised by the peer, such as `folders`.
  final Set<String> features;

  bool supportsFeature(String feature) {
    if (features.contains(feature)) return true;
    // Protocol 2 introduced folder and compression support.
    return protocol >= 2 && (feature == 'folders' || feature == 'compression');
  }

  NearbyDevice seenAt(DateTime time) => NearbyDevice(
    id: id,
    name: name,
    address: address,
    port: port,
    token: token,
    lastSeen: time,
    serverPresetId: serverPresetId,
    serverDeviceId: serverDeviceId,
    serverAddress: serverAddress,
    serverPort: serverPort,
    serverAccessKey: serverAccessKey,
    serverUsesTls: serverUsesTls,
    isRelay: isRelay,
    protocol: protocol,
    features: features,
  );
}

class ServerPreset {
  const ServerPreset({
    required this.id,
    required this.label,
    required this.address,
    required this.port,
    required this.accessKey,
    required this.useTls,
  });

  final String id;
  final String label;
  final String address;
  final int port;
  final String accessKey;
  final bool useTls;

  factory ServerPreset.fromJson(Object? value) {
    if (value is! Map<String, dynamic>) {
      throw const FormatException('A saved server preset is invalid.');
    }
    final id = value['id'];
    final label = value['label'];
    var address = value['address'];
    final port = value['port'];
    final accessKey = value['accessKey'];
    final useTls = value['useTls'];
    if (address is String && address.contains('://')) {
      final parsed = Uri.tryParse(address);
      if (parsed != null && parsed.host.isNotEmpty) address = parsed.host;
    }
    if (id is! String ||
        id.isEmpty ||
        label is! String ||
        label.isEmpty ||
        address is! String ||
        address.isEmpty ||
        port is! int ||
        port < 1 ||
        port > 65535 ||
        accessKey is! String ||
        accessKey.isEmpty ||
        useTls is! bool) {
      throw const FormatException('A saved server preset is invalid.');
    }
    return ServerPreset(
      id: id,
      label: label,
      address: address,
      port: port,
      accessKey: accessKey,
      useTls: useTls,
    );
  }

  Map<String, Object> toJson() => {
    'id': id,
    'label': label,
    'address': address,
    'port': port,
    'accessKey': accessKey,
    'useTls': useTls,
  };
}

/// The default action to take when a received file already exists.
enum DuplicateFileDefaultAction { ask, rename, overwrite, cancel }

class IncomingTransfer {
  const IncomingTransfer({
    required this.fileName,
    required this.size,
    required this.senderAddress,
    this.senderName,
    this.relativePath,
    this.batchId,
    this.batchIndex,
    this.batchTotal,
    this.batchFiles,
  });

  final String fileName;
  final int size;
  final String senderAddress;
  final String? senderName;

  /// The sender's relative path, including the shared folder name.
  final String? relativePath;

  /// Identifies a multi-file send from the same sender.
  final String? batchId;
  final int? batchIndex;
  final int? batchTotal;

  /// Display names for every file in the batch, when the sender shared them.
  final List<String>? batchFiles;
}

class ReceivedFile {
  const ReceivedFile({
    required this.fileName,
    required this.path,
    this.folder,
    this.senderName,
    this.senderAddress,
    this.relativePath,
    this.size = 0,
    this.batchId,
    this.batchIndex,
    this.batchTotal,
  });

  final String fileName;
  final String path;

  /// The folder that contains [path], when the platform can report one.
  final String? folder;

  /// The name the sender gave the device, when it was provided.
  final String? senderName;

  /// The sender's network address, used when no name was provided.
  final String? senderAddress;

  /// The sender's relative path, including the shared folder name.
  final String? relativePath;

  /// The original size of the received file in bytes.
  final int size;

  /// Batch metadata for multi-file sends.
  final String? batchId;
  final int? batchIndex;
  final int? batchTotal;
}

/// What to do when a received file has the same name as an existing file.
enum IncomingFileConflictAction { overwrite, rename, cancel }

/// Details about a received file whose name already exists on disk.
class IncomingFileConflict {
  const IncomingFileConflict({
    required this.fileName,
    required this.suggestedName,
    required this.size,
    this.folderLabel,
    this.senderName,
  });

  final String fileName;
  final String suggestedName;
  final int size;
  final String? folderLabel;
  final String? senderName;
}

/// The user's answer to an [IncomingFileConflict].
class IncomingFileConflictChoice {
  const IncomingFileConflictChoice(this.action, {this.fileName});

  const IncomingFileConflictChoice.overwrite()
    : action = IncomingFileConflictAction.overwrite,
      fileName = null;

  IncomingFileConflictChoice.rename(String name)
    : action = IncomingFileConflictAction.rename,
      fileName = name;

  const IncomingFileConflictChoice.cancel()
    : action = IncomingFileConflictAction.cancel,
      fileName = null;

  final IncomingFileConflictAction action;
  final String? fileName;
}

/// Thrown when the user cancels a receive because of a file-name conflict.
class IncomingFileConflictCancelled implements Exception {
  const IncomingFileConflictCancelled();

  @override
  String toString() => 'The incoming file was cancelled.';
}

String safeIncomingFileName(String input) {
  final baseName = input.split(RegExp(r'[/\\]')).last;
  var safeName = baseName
      .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_')
      .trim()
      .replaceAll(RegExp(r'[. ]+$'), '');

  if (safeName.isEmpty || safeName == '.' || safeName == '..') {
    safeName = 'shared-file';
  }

  final stem = safeName.split('.').first.toUpperCase();
  if (RegExp(r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$').hasMatch(stem)) {
    safeName = '_$safeName';
  }

  return safeName;
}

/// Turns a sender-provided relative path into a safe local path.
///
/// Empty, `.` and `..` segments are dropped so a transfer cannot escape the
/// selected save folder. Each remaining segment is sanitized like a file name.
String safeIncomingRelativePath(String input) {
  final segments = <String>[];
  for (final raw in input.split(RegExp(r'[/\\]'))) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed == '.' || trimmed == '..') continue;
    final safe = safeIncomingFileName(trimmed);
    if (safe.isEmpty) continue;
    segments.add(safe);
    if (segments.length >= 32) break;
  }
  if (segments.isEmpty) return safeIncomingFileName(input);
  final path = segments.join(Platform.pathSeparator);
  return path.length > 512 ? safeIncomingFileName(segments.last) : path;
}
