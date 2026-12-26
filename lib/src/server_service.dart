import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'transfer_history.dart';

class ServerClient {
  const ServerClient({
    required this.id,
    required this.name,
    required this.address,
    required this.port,
    required this.connectedAt,
  });

  final String id;
  final String name;
  final String address;
  final int port;
  final DateTime connectedAt;
}

class LocalDropServerService {
  LocalDropServerService({this.onTransferLogged});

  final void Function(TransferHistoryEntry entry)? onTransferLogged;

  static const _clientTimeout = Duration(seconds: 15);
  static const _requestTimeout = Duration(minutes: 2);
  static const _transferTimeout = Duration(hours: 2);
  static const _maxMetadataBytes = 2 * 1024 * 1024;
  static const _maxTransferBytes = 10 * 1024 * 1024 * 1024;

  final Map<String, _ConnectedClient> _clients = {};
  final Map<String, _PendingRequest> _requests = {};
  final Map<String, _PendingRequest> _approvedTickets = {};
  final Map<String, _RelayTransfer> _transfers = {};
  final StreamController<List<ServerClient>> _clientsController =
      StreamController<List<ServerClient>>.broadcast();

  HttpServer? _server;
  Timer? _cleanupTimer;
  bool _relayMode = true;
  bool _allowInternet = false;
  String _accessKey = '';
  String? _lastError;
  int _historyIdCounter = 0;

  Stream<List<ServerClient>> get clients => _clientsController.stream;
  bool get isRunning => _server != null;
  int? get boundPort => _server?.port;
  String? get lastError => _lastError;

  Future<void> start({
    required int port,
    required bool relayMode,
    required bool allowInternet,
    required String accessKey,
    String? certificatePath,
    String? privateKeyPath,
  }) async {
    if (isRunning) return;
    if (port < 1 || port > 65535) {
      throw const FormatException(
        'The server port must be between 1 and 65535.',
      );
    }
    if (accessKey.length < 32) {
      throw const FormatException('The server access key is invalid.');
    }
    if (allowInternet &&
        (certificatePath == null ||
            privateKeyPath == null ||
            certificatePath.isEmpty ||
            privateKeyPath.isEmpty)) {
      throw const FormatException(
        'Choose a TLS certificate and private key before enabling Internet access.',
      );
    }

    _relayMode = relayMode;
    _allowInternet = allowInternet;
    _accessKey = accessKey;

    try {
      if (allowInternet) {
        final context = SecurityContext()
          ..useCertificateChain(certificatePath!)
          ..usePrivateKey(privateKeyPath!);
        _server = await HttpServer.bindSecure(
          InternetAddress.anyIPv4,
          port,
          context,
        );
      } else {
        _server = await HttpServer.bind(InternetAddress.anyIPv4, port);
      }

      _server!.listen(
        _handleRequest,
        onError: (Object error, StackTrace stackTrace) {
          _lastError = error.toString();
        },
      );
      _lastError = null;
      _cleanupTimer = Timer.periodic(
        const Duration(seconds: 5),
        (_) => _cleanupExpired(),
      );
      _publishClients();
    } catch (_) {
      await stop();
      rethrow;
    }
  }

  void setRelayMode(bool enabled) {
    _relayMode = enabled;
  }

  Future<void> stop() async {
    _cleanupTimer?.cancel();
    _cleanupTimer = null;
    final server = _server;
    _server = null;
    await server?.close(force: true);

    for (final request in _requests.values) {
      if (!request.decision.isCompleted) request.decision.complete(false);
    }
    _requests.clear();
    _approvedTickets.clear();
    for (final transfer in _transfers.values) {
      await _deleteTransferFile(transfer);
    }
    _transfers.clear();
    _clients.clear();
    _publishClients();
  }

  Future<void> _handleRequest(HttpRequest request) async {
    if (!_allowInternet &&
        !_isPrivateAddress(request.connectionInfo?.remoteAddress)) {
      await _writeError(
        request.response,
        HttpStatus.forbidden,
        'This server only accepts connections from private networks.',
      );
      return;
    }
    if (request.headers.value('X-LocalDrop-Key') != _accessKey) {
      await _writeError(
        request.response,
        HttpStatus.forbidden,
        'The server access key is incorrect.',
      );
      return;
    }

    switch ('${request.method} ${request.uri.path}') {
      case 'GET /api/server/status':
        await _handleStatus(request);
        return;
      case 'POST /api/server/heartbeat':
        await _handleHeartbeat(request);
        return;
      case 'GET /api/server/requests':
        await _handleListRequests(request);
        return;
      case 'POST /api/server/request':
        await _handleSendRequest(request);
        return;
      case 'POST /api/server/decision':
        await _handleDecision(request);
        return;
      case 'POST /api/server/upload':
        await _handleUpload(request);
        return;
      case 'GET /api/server/inbox':
        await _handleInbox(request);
        return;
      case 'GET /api/server/download':
        await _handleDownload(request);
        return;
      case 'POST /api/server/finish':
        await _handleFinish(request);
        return;
      default:
        await _writeError(request.response, HttpStatus.notFound, 'Not found.');
    }
  }

  /// Reports whether this server is reachable and which features it supports.
  /// The access key is validated by [_handleRequest], so a successful response
  /// also confirms that a preset's key is correct.
  Future<void> _handleStatus(HttpRequest request) async {
    await _writeJson(request.response, {
      'protocol': 2,
      'features': const ['folders', 'compression'],
      'mode': _relayMode ? 'relay' : 'discovery',
    });
  }

  Future<void> _handleHeartbeat(HttpRequest request) async {
    final body = await _readJson(request);
    if (body == null) return;

    final id = body['id'];
    final name = body['name'];
    final port = body['port'];
    final token = body['token'];
    final remoteAddress = request.connectionInfo?.remoteAddress.address;
    if (id is! String ||
        id.isEmpty ||
        id.length > 128 ||
        name is! String ||
        name.trim().isEmpty ||
        name.length > 128 ||
        port is! int ||
        port < 1 ||
        port > 65535 ||
        token is! String ||
        token.isEmpty ||
        remoteAddress == null) {
      await _writeError(
        request.response,
        HttpStatus.badRequest,
        'Device registration is invalid.',
      );
      return;
    }

    final protocol = body['protocol'] is int && (body['protocol'] as int) >= 1
        ? body['protocol'] as int
        : 1;
    final features = <String>{};
    final rawFeatures = body['features'];
    if (rawFeatures is List) {
      for (final feature in rawFeatures) {
        if (feature is String && feature.isNotEmpty) features.add(feature);
      }
    }

    _clients[id] = _ConnectedClient(
      id: id,
      name: name.trim(),
      address: remoteAddress,
      port: port,
      token: token,
      lastSeen: DateTime.now(),
      protocol: protocol,
      features: features,
    );
    // A relaunched client gets a fresh id, but keeps its address and name.
    // Drop the old registration so it cannot see itself as another device.
    _clients.removeWhere(
      (clientId, client) =>
          clientId != id &&
          client.address == remoteAddress &&
          client.name == name.trim(),
    );
    _publishClients();

    final responseClients = _clients.values
        .where((client) => client.id != id)
        .map(
          (client) => {
            'id': client.id,
            'name': client.name,
            'address': client.address,
            'port': client.port,
            'token': client.token,
            'protocol': client.protocol,
            'features': client.features.toList(),
          },
        )
        .toList();
    await _writeJson(request.response, {
      'protocol': 2,
      'features': const ['folders', 'compression'],
      'mode': _relayMode ? 'relay' : 'discovery',
      'clients': responseClients,
    });
  }

  Future<void> _handleListRequests(HttpRequest request) async {
    final deviceId = request.uri.queryParameters['deviceId'];
    if (deviceId == null || !_clients.containsKey(deviceId)) {
      await _writeError(
        request.response,
        HttpStatus.badRequest,
        'A connected device ID is required.',
      );
      return;
    }
    final pending = _requests.values
        .where((item) => item.recipientId == deviceId && !item.approved)
        .map(
          (item) => {
            'id': item.id,
            'senderId': item.senderId,
            'senderName': item.senderName,
            'fileName': item.fileName,
            'relativePath': item.relativePath,
            'originalSize': item.originalSize,
            'batchId': ?item.batchId,
            'batchIndex': ?item.batchIndex,
            'batchTotal': ?item.batchTotal,
            'batchFiles': ?item.batchFiles,
          },
        )
        .toList();
    await _writeJson(request.response, {'requests': pending});
  }

  Future<void> _handleSendRequest(HttpRequest request) async {
    if (!_relayMode) {
      await _writeError(
        request.response,
        HttpStatus.conflict,
        'This server is in discovery-only mode.',
      );
      return;
    }
    final body = await _readJson(request);
    if (body == null) return;

    final senderId = body['senderId'];
    final recipientId = body['recipientId'];
    final fileNameValue = body['fileName'];
    final relativePath = body['relativePath'];
    final originalSize = body['originalSize'];
    final transferSize = body['transferSize'];
    final compressed = body['compressed'];
    final rawBatchId = body['batchId'];
    final rawBatchIndex = body['batchIndex'];
    final rawBatchTotal = body['batchTotal'];
    final rawBatchFiles = body['batchFiles'];
    final sender = senderId is String ? _clients[senderId] : null;
    final recipient = recipientId is String ? _clients[recipientId] : null;
    if (sender == null ||
        recipient == null ||
        senderId == recipientId ||
        originalSize is! int ||
        transferSize is! int ||
        originalSize < 0 ||
        transferSize < 0 ||
        originalSize > _maxTransferBytes ||
        transferSize > _maxTransferBytes ||
        compressed is! bool ||
        fileNameValue is! String ||
        fileNameValue.isEmpty ||
        fileNameValue.length > 255 ||
        (relativePath != null &&
            (relativePath is! String || relativePath.length > 1024))) {
      await _writeError(
        request.response,
        HttpStatus.badRequest,
        'The transfer request is invalid or a device is offline.',
      );
      return;
    }

    String? batchId;
    int? batchIndex;
    int? batchTotal;
    List<String>? batchFiles;
    final hasBatchMetadata =
        rawBatchId != null ||
        rawBatchIndex != null ||
        rawBatchTotal != null ||
        rawBatchFiles != null;
    if (hasBatchMetadata) {
      if (rawBatchId is! String ||
          rawBatchId.trim().isEmpty ||
          rawBatchId.length > 128 ||
          rawBatchIndex is! int ||
          rawBatchTotal is! int ||
          rawBatchIndex < 0 ||
          rawBatchTotal < 1 ||
          rawBatchTotal > 100000 ||
          rawBatchIndex >= rawBatchTotal) {
        await _writeError(
          request.response,
          HttpStatus.badRequest,
          'The transfer batch metadata is invalid.',
        );
        return;
      }
      batchId = rawBatchId.trim();
      batchIndex = rawBatchIndex;
      batchTotal = rawBatchTotal;
      if (rawBatchFiles != null) {
        if (rawBatchFiles is! List ||
            rawBatchFiles.isEmpty ||
            rawBatchFiles.length > 100000) {
          await _writeError(
            request.response,
            HttpStatus.badRequest,
            'The transfer batch file list is invalid.',
          );
          return;
        }
        final files = <String>[];
        for (final entry in rawBatchFiles) {
          if (entry is! String) {
            await _writeError(
              request.response,
              HttpStatus.badRequest,
              'The transfer batch file list is invalid.',
            );
            return;
          }
          final cleaned = entry.replaceAll(RegExp(r'[\x00-\x1F]'), ' ').trim();
          if (cleaned.isEmpty) {
            await _writeError(
              request.response,
              HttpStatus.badRequest,
              'The transfer batch file list is invalid.',
            );
            return;
          }
          files.add(
            cleaned.length > 1024
                ? '${cleaned.substring(0, 1021)}...'
                : cleaned,
          );
        }
        batchFiles = files;
      }
    }

    if (relativePath is String &&
        relativePath.isNotEmpty &&
        !recipient.supportsFeature('folders')) {
      await _writeError(
        request.response,
        HttpStatus.conflict,
        'The recipient is using an older version of LocalDrop and cannot '
        'receive folder transfers.',
      );
      return;
    }
    if (compressed && !recipient.supportsFeature('compression')) {
      await _writeError(
        request.response,
        HttpStatus.conflict,
        'The recipient is using an older version of LocalDrop and does not '
        'support compressed transfers.',
      );
      return;
    }

    final item = _PendingRequest(
      id: _randomHex(16),
      ticket: _randomHex(24),
      senderId: sender.id,
      senderName: sender.name,
      recipientId: recipient.id,
      recipientName: recipient.name,
      fileName: fileNameValue,
      relativePath: relativePath is String ? relativePath : null,
      originalSize: originalSize,
      transferSize: transferSize,
      compressed: compressed,
      expiresAt: DateTime.now().add(_requestTimeout),
      batchId: batchId,
      batchIndex: batchIndex,
      batchTotal: batchTotal,
      batchFiles: batchFiles,
    );
    _requests[item.id] = item;

    final approved = await item.decision.future.timeout(
      _requestTimeout,
      onTimeout: () => false,
    );
    _requests.remove(item.id);
    if (!approved) {
      await _writeError(
        request.response,
        HttpStatus.forbidden,
        'The recipient declined or did not respond in time.',
      );
      return;
    }

    item.approved = true;
    _approvedTickets[item.ticket] = item;
    await _writeJson(request.response, {'ticket': item.ticket});
  }

  Future<void> _handleDecision(HttpRequest request) async {
    final body = await _readJson(request);
    if (body == null) return;

    final id = body['id'];
    final deviceId = body['deviceId'];
    final accept = body['accept'];
    final item = id is String ? _requests[id] : null;
    if (item == null ||
        item.recipientId != deviceId ||
        accept is! bool ||
        item.decision.isCompleted) {
      await _writeError(
        request.response,
        HttpStatus.badRequest,
        'This transfer request is no longer available.',
      );
      return;
    }
    item.decision.complete(accept);
    await _writeJson(request.response, {'accepted': accept});
  }

  Future<void> _handleUpload(HttpRequest request) async {
    final ticket = request.uri.queryParameters['ticket'];
    final senderId = request.uri.queryParameters['senderId'];
    final item = ticket == null ? null : _approvedTickets[ticket];
    if (item == null ||
        senderId != item.senderId ||
        request.contentLength != item.transferSize ||
        item.expiresAt.isBefore(DateTime.now())) {
      await _writeError(
        request.response,
        HttpStatus.forbidden,
        'This upload is not approved or does not match the request.',
      );
      return;
    }

    final file = File(
      '${Directory.systemTemp.path}${Platform.pathSeparator}'
      'localdrop-relay-${_randomHex(16)}.tmp',
    );
    var received = 0;
    try {
      final sink = file.openWrite();
      await for (final chunk in request) {
        received += chunk.length;
        if (received > item.transferSize) {
          throw const FormatException('The upload exceeds the approved size.');
        }
        sink.add(chunk);
      }
      await sink.close();
      if (received != item.transferSize) {
        throw const FormatException('The upload ended unexpectedly.');
      }
    } catch (error) {
      if (await file.exists()) await file.delete();
      await _writeError(
        request.response,
        HttpStatus.badRequest,
        'The upload could not be staged: $error',
      );
      return;
    }

    _approvedTickets.remove(ticket);
    _requests.remove(item.id);
    _transfers[item.ticket] = _RelayTransfer(
      id: item.ticket,
      recipientId: item.recipientId,
      recipientName: item.recipientName,
      fileName: item.fileName,
      relativePath: item.relativePath,
      originalSize: item.originalSize,
      transferSize: item.transferSize,
      compressed: item.compressed,
      senderName: item.senderName,
      file: file,
      createdAt: DateTime.now(),
      batchId: item.batchId,
      batchIndex: item.batchIndex,
      batchTotal: item.batchTotal,
    );
    _logTransfer(
      direction: TransferDirection.received,
      fileName: item.relativePath ?? item.fileName,
      peerName: item.senderName,
      size: item.originalSize,
    );
    await _writeJson(request.response, {'received': true});
  }

  Future<void> _handleInbox(HttpRequest request) async {
    final deviceId = request.uri.queryParameters['deviceId'];
    if (deviceId == null || !_clients.containsKey(deviceId)) {
      await _writeError(
        request.response,
        HttpStatus.badRequest,
        'A connected device ID is required.',
      );
      return;
    }
    final inbox = _transfers.values
        .where((item) => item.recipientId == deviceId)
        .map(
          (item) => {
            'id': item.id,
            'fileName': item.fileName,
            'relativePath': item.relativePath,
            'originalSize': item.originalSize,
            'transferSize': item.transferSize,
            'compressed': item.compressed,
            'senderName': item.senderName,
            'batchId': ?item.batchId,
            'batchIndex': ?item.batchIndex,
            'batchTotal': ?item.batchTotal,
          },
        )
        .toList();
    await _writeJson(request.response, {'transfers': inbox});
  }

  Future<void> _handleDownload(HttpRequest request) async {
    final id = request.uri.queryParameters['id'];
    final deviceId = request.uri.queryParameters['deviceId'];
    final transfer = id == null ? null : _transfers[id];
    if (transfer == null ||
        transfer.recipientId != deviceId ||
        !await transfer.file.exists()) {
      await _writeError(
        request.response,
        HttpStatus.notFound,
        'The relayed file is no longer available.',
      );
      return;
    }
    request.response
      ..statusCode = HttpStatus.ok
      ..contentLength = transfer.transferSize
      ..headers.contentType = ContentType.binary;
    await request.response.addStream(transfer.file.openRead());
    await request.response.close();
  }

  Future<void> _handleFinish(HttpRequest request) async {
    final body = await _readJson(request);
    if (body == null) return;
    final id = body['id'];
    final deviceId = body['deviceId'];
    final cancelled = body['cancelled'] == true;
    final reason = body['reason'];
    final transfer = id is String ? _transfers[id] : null;
    if (transfer == null || transfer.recipientId != deviceId) {
      await _writeError(
        request.response,
        HttpStatus.notFound,
        'The relayed transfer is no longer available.',
      );
      return;
    }
    _transfers.remove(id);
    await _deleteTransferFile(transfer);
    if (cancelled) {
      _logTransfer(
        direction: TransferDirection.sent,
        fileName: transfer.relativePath ?? transfer.fileName,
        peerName: transfer.recipientName,
        size: transfer.originalSize,
        status: reason == 'conflict'
            ? TransferHistoryStatus.conflicted
            : TransferHistoryStatus.cancelled,
      );
    } else {
      _logTransfer(
        direction: TransferDirection.sent,
        fileName: transfer.relativePath ?? transfer.fileName,
        peerName: transfer.recipientName,
        size: transfer.originalSize,
      );
    }
    await _writeJson(request.response, {'finished': true});
  }

  Future<Map<String, dynamic>?> _readJson(HttpRequest request) async {
    if (request.contentLength > _maxMetadataBytes) {
      await _writeError(
        request.response,
        HttpStatus.requestEntityTooLarge,
        'The request metadata is too large.',
      );
      return null;
    }
    try {
      final decoded = jsonDecode(await utf8.decoder.bind(request).join());
      if (decoded is Map<String, dynamic>) return decoded;
    } on FormatException {
      await _writeError(
        request.response,
        HttpStatus.badRequest,
        'The request metadata is invalid.',
      );
      return null;
    }
    await _writeError(
      request.response,
      HttpStatus.badRequest,
      'The request metadata must be an object.',
    );
    return null;
  }

  Future<void> _writeJson(HttpResponse response, Object value) async {
    response
      ..statusCode = HttpStatus.ok
      ..headers.contentType = ContentType.json;
    response.write(jsonEncode(value));
    await response.close();
  }

  Future<void> _writeError(
    HttpResponse response,
    int statusCode,
    String message,
  ) async {
    response
      ..statusCode = statusCode
      ..headers.contentType = ContentType.text;
    response.write(message);
    await response.close();
  }

  void _cleanupExpired() {
    final now = DateTime.now();
    _clients.removeWhere(
      (_, client) => now.difference(client.lastSeen) > _clientTimeout,
    );
    for (final item in _requests.values.toList()) {
      if (!item.expiresAt.isBefore(now)) continue;
      _requests.remove(item.id);
      if (!item.decision.isCompleted) item.decision.complete(false);
    }
    for (final entry in _approvedTickets.entries.toList()) {
      if (!entry.value.expiresAt.isBefore(now)) continue;
      _approvedTickets.remove(entry.key);
    }
    for (final transfer in _transfers.values.toList()) {
      if (now.difference(transfer.createdAt) <= _transferTimeout) continue;
      _transfers.remove(transfer.id);
      unawaited(_deleteTransferFile(transfer));
    }
    _publishClients();
  }

  void _logTransfer({
    required TransferDirection direction,
    required String fileName,
    required String peerName,
    required int size,
    TransferHistoryStatus status = TransferHistoryStatus.completed,
  }) {
    final callback = onTransferLogged;
    if (callback == null) return;
    final timestamp = DateTime.now();
    callback(
      TransferHistoryEntry(
        id:
            'server-${timestamp.microsecondsSinceEpoch}-'
            '${_historyIdCounter++}',
        timestamp: timestamp,
        direction: direction,
        fileName: fileName.trim().isEmpty ? 'Unknown file' : fileName.trim(),
        peerName: peerName.trim().isEmpty ? 'Unknown device' : peerName.trim(),
        size: size,
        status: status,
      ),
    );
  }

  void _publishClients() {
    if (_clientsController.isClosed) return;
    final clients =
        _clients.values
            .map(
              (client) => ServerClient(
                id: client.id,
                name: client.name,
                address: client.address,
                port: client.port,
                connectedAt: client.lastSeen,
              ),
            )
            .toList()
          ..sort(
            (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
          );
    _clientsController.add(List.unmodifiable(clients));
  }

  Future<void> _deleteTransferFile(_RelayTransfer transfer) async {
    if (await transfer.file.exists()) await transfer.file.delete();
  }

  bool _isPrivateAddress(InternetAddress? address) {
    if (address == null) return false;
    if (address.isLoopback || address.isLinkLocal) return true;
    if (address.type != InternetAddressType.IPv4) return false;
    final bytes = address.rawAddress;
    return bytes[0] == 10 ||
        (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
        (bytes[0] == 192 && bytes[1] == 168);
  }

  Future<void> dispose() async {
    await stop();
    await _clientsController.close();
  }

  static String _randomHex(int byteCount) {
    final random = Random.secure();
    return List<int>.generate(
      byteCount,
      (_) => random.nextInt(256),
    ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }
}

class _ConnectedClient {
  const _ConnectedClient({
    required this.id,
    required this.name,
    required this.address,
    required this.port,
    required this.token,
    required this.lastSeen,
    this.protocol = 1,
    this.features = const <String>{},
  });

  final String id;
  final String name;
  final String address;
  final int port;
  final String token;
  final DateTime lastSeen;
  final int protocol;
  final Set<String> features;

  bool supportsFeature(String feature) {
    if (features.contains(feature)) return true;
    return protocol >= 2 && (feature == 'folders' || feature == 'compression');
  }
}

class _PendingRequest {
  _PendingRequest({
    required this.id,
    required this.ticket,
    required this.senderId,
    required this.senderName,
    required this.recipientId,
    required this.recipientName,
    required this.fileName,
    required this.relativePath,
    required this.originalSize,
    required this.transferSize,
    required this.compressed,
    required this.expiresAt,
    this.batchId,
    this.batchIndex,
    this.batchTotal,
    this.batchFiles,
  });

  final String id;
  final String ticket;
  final String senderId;
  final String senderName;
  final String recipientId;
  final String recipientName;
  final String fileName;
  final String? relativePath;
  final int originalSize;
  final int transferSize;
  final bool compressed;
  final DateTime expiresAt;
  final String? batchId;
  final int? batchIndex;
  final int? batchTotal;
  final List<String>? batchFiles;
  final Completer<bool> decision = Completer<bool>();
  bool approved = false;
}

class _RelayTransfer {
  const _RelayTransfer({
    required this.id,
    required this.recipientId,
    required this.recipientName,
    required this.fileName,
    required this.relativePath,
    required this.originalSize,
    required this.transferSize,
    required this.compressed,
    required this.senderName,
    required this.file,
    required this.createdAt,
    this.batchId,
    this.batchIndex,
    this.batchTotal,
  });

  final String id;
  final String recipientId;
  final String recipientName;
  final String fileName;
  final String? relativePath;
  final int originalSize;
  final int transferSize;
  final bool compressed;
  final String senderName;
  final File file;
  final DateTime createdAt;
  final String? batchId;
  final int? batchIndex;
  final int? batchTotal;
}
