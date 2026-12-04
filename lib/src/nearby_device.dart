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
    final address = value['address'];
    final port = value['port'];
    final accessKey = value['accessKey'];
    final useTls = value['useTls'];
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

class IncomingTransfer {
  const IncomingTransfer({
    required this.fileName,
    required this.size,
    required this.senderAddress,
    this.senderName,
  });

  final String fileName;
  final int size;
  final String senderAddress;
  final String? senderName;
}

class ReceivedFile {
  const ReceivedFile({required this.fileName, required this.path, this.folder});

  final String fileName;
  final String path;

  /// The folder that contains [path], when the platform can report one.
  final String? folder;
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
