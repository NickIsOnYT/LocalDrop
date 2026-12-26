import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'nearby_device.dart';

enum TransferPhase {
  preparing,
  compressing,
  awaitingApproval,
  sending,
  receiving,
}

class TransferProgress {
  const TransferProgress({required this.phase, this.sent = 0, this.total = 0});

  final TransferPhase phase;
  final int sent;
  final int total;

  double? get fraction {
    if (phase != TransferPhase.sending && phase != TransferPhase.receiving) {
      return null;
    }
    if (total <= 0) return 1;
    return (sent / total).clamp(0, 1).toDouble();
  }
}

enum ServerPresetState { online, offline, keyRejected }

class ServerPresetStatus {
  const ServerPresetStatus(
    this.state, {
    this.supportsFolders = false,
    this.message,
  });

  final ServerPresetState state;
  final bool supportsFolders;
  final String? message;
}

class TransferCancelledException implements Exception {
  const TransferCancelledException();

  @override
  String toString() => 'The transfer was cancelled.';
}

/// Thrown to the sender when the recipient stops an incoming transfer.
class RecipientCancelledTransfer implements Exception {
  const RecipientCancelledTransfer({this.conflict = false});

  final bool conflict;

  @override
  String toString() => conflict
      ? 'The recipient cancelled the transfer because the file already exists.'
      : 'The recipient cancelled the transfer.';
}

/// Lets the UI stop a transfer that is already in progress.
class TransferCancellation {
  bool _cancelled = false;
  final List<void Function()> _listeners = [];

  bool get isCancelled => _cancelled;

  void addListener(void Function() listener) {
    if (_cancelled) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  void removeListener(void Function() listener) {
    _listeners.remove(listener);
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final listeners = List<void Function()>.of(_listeners);
    _listeners.clear();
    for (final listener in listeners) {
      try {
        listener();
      } on Object {
        // Cancellation must still reach the remaining listeners.
      }
    }
  }

  void throwIfCancelled() {
    if (_cancelled) throw const TransferCancelledException();
  }
}

class IncomingTransferProgress {
  const IncomingTransferProgress({
    required this.fileName,
    required this.progress,
    required this.cancellation,
    this.batchId,
    this.batchIndex,
    this.batchTotal,
  });

  final String fileName;
  final TransferProgress progress;
  final TransferCancellation cancellation;
  final String? batchId;
  final int? batchIndex;
  final int? batchTotal;
}

class LocalShareService {
  LocalShareService({
    required String deviceName,
    required this.onIncomingTransfer,
    required this.onIncomingProgress,
    required this.onIncomingTransferEnded,
    required this.onTransferReceived,
    this.onIncomingTransferFailed,
    this.onFileConflict = _autoRenameConflict,
    required this.saveDirectory,
  }) : _deviceName = deviceName, // ignore: prefer_initializing_formals
       _deviceId = _randomHex(16),
       _token = _randomHex(24);

  static const int _discoveryPort = 45822;
  static const int _defaultTransferPort = 45821;
  static const Duration _deviceTimeout = Duration(seconds: 3);
  static const Duration _approvalTimeout = Duration(minutes: 2);
  static const Duration _probeTimeout = Duration(seconds: 4);
  static const MethodChannel _platformChannel = MethodChannel(
    'localdrop/platform',
  );

  String _deviceName;
  String get deviceName => _deviceName;

  int _preferredTransferPort = _defaultTransferPort;
  int _transferPort = _defaultTransferPort;
  bool _discoveryRecoveryInProgress = false;
  bool _serverRecoveryInProgress = false;
  bool _healthCheckInProgress = false;
  bool _started = false;
  DateTime _lastDiscoveryRecoveryAt = DateTime.fromMillisecondsSinceEpoch(0);
  String _interfaceSignature = '';
  List<InternetAddress> _broadcastAddresses = [
    InternetAddress('255.255.255.255'),
  ];
  DateTime _lastBeaconAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime? _lastDatagramAt;

  /// The TCP port the transfer server is actually listening on.
  int get transferPort => _transferPort;

  void setDeviceName(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty || trimmed == _deviceName) return;
    _deviceName = trimmed;
    _broadcastPresence();
    unawaited(_pollServer());
  }

  /// Changes the transfer port and restarts the listener so it takes effect.
  /// A value of `0` asks the OS for a free port.
  Future<void> setTransferPort(int port) async {
    if (port < 0 || port > 65535 || port == _preferredTransferPort) return;
    _preferredTransferPort = port;
    if (!isRunning) return;
    await restart();
  }

  Future<void> restart({int? port}) async {
    if (port != null && port >= 0 && port <= 65535) {
      _preferredTransferPort = port;
    }
    await _closeNetworkResources();
    await start();
  }

  final Future<bool> Function(IncomingTransfer transfer) onIncomingTransfer;
  final void Function(IncomingTransferProgress progress) onIncomingProgress;
  final void Function(String fileName) onIncomingTransferEnded;
  final void Function(ReceivedFile file) onTransferReceived;

  /// Called when a transfer stops before the file could be saved.
  final void Function(
    String fileName, {
    required int size,
    String? senderName,
    required bool conflict,
    String? batchId,
    int? batchIndex,
  })?
  onIncomingTransferFailed;
  final Future<IncomingFileConflictChoice> Function(
    IncomingFileConflict conflict,
  )
  onFileConflict;
  final String? Function() saveDirectory;
  final String _deviceId;
  final String _token;
  final HttpClient _httpClient = HttpClient()
    ..connectionTimeout = const Duration(seconds: 10);
  final HttpClient _probeClient = HttpClient()
    ..connectionTimeout = const Duration(seconds: 4);
  final Map<String, NearbyDevice> _knownDevices = {};
  final Map<String, NearbyDevice> _serverDevices = {};
  final Map<String, _PendingUpload> _pendingUploads = {};
  final Map<String, List<String>> _incomingBatchManifests = {};
  final Set<String> _activeServerRequests = {};
  final Set<String> _activeRelayTransfers = {};
  final Set<String> _completedRelayTransfers = {};
  final StreamController<List<NearbyDevice>> _devicesController =
      StreamController<List<NearbyDevice>>.broadcast();

  HttpServer? _server;
  RawDatagramSocket? _discoverySocket;
  Timer? _beaconTimer;
  Timer? _cleanupTimer;
  Timer? _healthTimer;
  Timer? _serverTimer;
  ServerPreset? _serverPreset;
  bool _serverEnabled = false;
  bool _serverPollInProgress = false;
  String _serverMode = 'discovery';
  bool _serverConnected = false;
  bool _localDiscoveryActive = true;
  bool _serverSupportsFolders = false;
  final Map<String, String> _resolvedServerHosts = {};
  bool _disposed = false;
  String? _lastError;
  String? _discoveryError;
  String? _serverError;

  Stream<List<NearbyDevice>> get devices => _devicesController.stream;
  String? get lastError => _lastError;
  String? get discoveryError => _discoveryError;
  String? get serverError => _serverError;
  bool get serverConnected => _serverConnected;
  bool get serverSupportsFolders => _serverSupportsFolders;
  bool get localDiscoveryActive => _localDiscoveryActive;
  bool get isRunning => _server != null && _discoverySocket != null;
  bool get hasServer => _server != null;

  Future<void> start({int? port}) async {
    if (isRunning) return;
    if (port != null && port >= 0 && port <= 65535) {
      _preferredTransferPort = port;
    }

    try {
      final server = await _bindServer();
      _server = server;
      _transferPort = server.port;
      _attachServer(server);
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        _discoveryPort,
        reuseAddress: true,
      );
      _discoverySocket = socket;
      _attachDiscoverySocket(socket);

      _lastError = null;
      _discoveryError = null;
      _lastDatagramAt = DateTime.now();
      _interfaceSignature = await _networkSignature();
      _broadcastAddresses = await _currentBroadcastAddresses();
      _beaconTimer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => _broadcastPresence(),
      );
      _cleanupTimer = Timer.periodic(
        const Duration(seconds: 1),
        (_) => _removeStaleDevices(),
      );
      _healthTimer = Timer.periodic(
        const Duration(seconds: 8),
        (_) => unawaited(_checkHealth()),
      );
      _started = true;
      _broadcastPresence();
    } catch (error) {
      await _closeNetworkResources();
      _setError(error);
      rethrow;
    }
  }

  Future<HttpServer> _bindServer() async {
    try {
      return await HttpServer.bind(
        InternetAddress.anyIPv4,
        _preferredTransferPort,
      );
    } on SocketException {
      // Another program (or a second copy of this app) may already be using
      // the preferred port. Let the OS choose one instead of failing to start
      // discovery and transfers entirely.
      return await HttpServer.bind(InternetAddress.anyIPv4, 0);
    }
  }

  void _attachServer(HttpServer server) {
    server.listen(
      _handleRequest,
      onError: (Object error, StackTrace stackTrace) {
        _setError(error);
        if (identical(_server, server)) {
          _server = null;
          _scheduleServerRecovery();
        }
      },
      onDone: () {
        if (identical(_server, server)) {
          _server = null;
          _scheduleServerRecovery();
        }
      },
    );
  }

  void _scheduleServerRecovery() {
    unawaited(Future<void>.delayed(const Duration(seconds: 1), _recoverServer));
  }

  Future<void> _recoverServer() async {
    if (_disposed || !_started || _serverRecoveryInProgress) return;
    _serverRecoveryInProgress = true;
    try {
      final previous = _server;
      _server = null;
      await previous?.close(force: true);
      final server = await _bindServer();
      _server = server;
      _transferPort = server.port;
      _attachServer(server);
      _lastError = null;
      _broadcastPresence();
    } on Object catch (error) {
      _setError(error);
    } finally {
      _serverRecoveryInProgress = false;
    }
  }

  /// Sends an immediate presence beacon, for example after the window hides.
  void refreshPresence() {
    _broadcastPresence();
  }

  /// Re-checks the network and rebinds discovery when the app resumes, the
  /// window is restored, or the adapter changed while the app was idle.
  Future<void> ensureDiscovery() async {
    if (_disposed || !_started) return;
    if (_localDiscoveryActive) {
      final changed = await _refreshNetworkState();
      if (!changed) {
        final needsRebind =
            _discoverySocket == null ||
            _lastDatagramAt == null ||
            DateTime.now().difference(_lastDatagramAt!) >
                const Duration(seconds: 8);
        if (needsRebind) {
          await _recoverDiscoverySocket();
        } else {
          _broadcastPresence();
        }
      }
    }
    if (_server == null) await _recoverServer();
  }

  void configureServer({required bool enabled, ServerPreset? preset}) {
    _serverTimer?.cancel();
    _serverTimer = null;
    _serverPreset = preset;
    _serverEnabled = enabled && preset != null;
    _serverDevices.clear();
    _serverError = null;
    _serverConnected = false;
    _serverSupportsFolders = false;
    _resolvedServerHosts.clear();
    _setLocalDiscoveryActive(!_serverEnabled);
    _publishDevices();
    if (!_serverEnabled) return;

    unawaited(_pollServer());
    _serverTimer = Timer.periodic(
      const Duration(seconds: 3),
      (_) => unawaited(_pollServer()),
    );
  }

  /// Enables or pauses local network discovery.
  ///
  /// While a server is selected, local discovery is paused so only devices
  /// reported by the server are shown. If the server becomes unreachable,
  /// discovery is re-enabled until the server is available again.
  void _setLocalDiscoveryActive(bool active) {
    if (_localDiscoveryActive == active) return;
    _localDiscoveryActive = active;
    _discoveryError = null;
    if (active) {
      _lastDatagramAt = DateTime.now();
      if (_started) {
        unawaited(_refreshNetworkState().then((_) => _broadcastPresence()));
      }
    } else {
      _knownDevices.clear();
      _publishDevices();
    }
  }

  /// Checks whether a server preset is reachable and its access key is valid,
  /// without registering this device as a client.
  Future<ServerPresetStatus> checkServerPreset(ServerPreset preset) async {
    if (_disposed) {
      return const ServerPresetStatus(ServerPresetState.offline);
    }
    try {
      final uri = _serverUri(
        preset,
        '/api/server/status',
        host: await _resolveServerHost(preset),
      );
      final request = await _probeClient.getUrl(uri).timeout(_probeTimeout);
      request.headers.set('X-LocalDrop-Key', preset.accessKey);
      final response = await request.close().timeout(_probeTimeout);
      final body = await _responseBody(response).timeout(_probeTimeout);

      if (response.statusCode == HttpStatus.forbidden ||
          response.statusCode == HttpStatus.unauthorized) {
        return const ServerPresetStatus(ServerPresetState.keyRejected);
      }
      if (response.statusCode == HttpStatus.notFound) {
        // Servers older than this release do not expose the status endpoint,
        // but reaching the authenticated handler still proves a valid key.
        return const ServerPresetStatus(ServerPresetState.online);
      }
      if (response.statusCode != HttpStatus.ok) {
        return ServerPresetStatus(
          ServerPresetState.offline,
          message: 'The server returned HTTP ${response.statusCode}.',
        );
      }

      var supportsFolders = false;
      try {
        final decoded = jsonDecode(body);
        if (decoded is Map<String, dynamic>) {
          final protocol = decoded['protocol'];
          final features = decoded['features'];
          supportsFolders =
              (protocol is int && protocol >= 2) ||
              (features is List && features.contains('folders'));
        }
      } on FormatException {
        // A reachable server with an unexpected body is still online.
      }
      return ServerPresetStatus(
        ServerPresetState.online,
        supportsFolders: supportsFolders,
      );
    } on Object catch (error) {
      return ServerPresetStatus(
        ServerPresetState.offline,
        message: error.toString(),
      );
    }
  }

  /// Shares the file-name manifest for an upcoming multi-file send.
  ///
  /// Newer receivers use this to show the full queue and to group their success
  /// notification. Older receivers answer 404/405, which is harmless.
  Future<void> announceTransferBatch(
    NearbyDevice device, {
    required String batchId,
    required List<String> files,
  }) async {
    if (device.isRelay || files.isEmpty) return;
    final uri = Uri(
      scheme: 'http',
      host: device.address,
      port: device.port,
      path: '/api/batch',
    );
    try {
      final body = utf8.encode(
        jsonEncode({'batchId': batchId, 'total': files.length, 'files': files}),
      );
      final request = await _httpClient
          .postUrl(uri)
          .timeout(const Duration(seconds: 5));
      request
        ..headers.set('X-LocalDrop-Token', device.token)
        ..headers.contentType = ContentType.json
        ..contentLength = body.length
        ..add(body);
      final response = await request.close().timeout(
        const Duration(seconds: 5),
      );
      await _responseBody(response);
    } on Object {
      // Older receivers and abrupt disconnects are handled by the normal
      // per-file approval/upload flow.
    }
  }

  Future<void> sendFile(
    File file,
    NearbyDevice device, {
    String? relativePath,
    bool compress = false,
    TransferCancellation? cancellation,
    void Function(TransferProgress progress)? onProgress,
    String? batchId,
    int? batchIndex,
    int? batchTotal,
    List<String>? batchFiles,
  }) async {
    final currentDevice = device.serverPresetId == null
        ? device
        : _serverDevices[device.id];
    if (currentDevice == null) {
      throw const HttpException(
        'The selected server device is no longer connected.',
      );
    }
    if (relativePath != null && relativePath.isNotEmpty) {
      final supportsFolders =
          currentDevice.supportsFeature('folders') &&
          !(currentDevice.isRelay &&
              _serverConnected &&
              !_serverSupportsFolders);
      if (!supportsFolders) {
        throw HttpException(
          '${currentDevice.name} is using an older version of LocalDrop and '
          'cannot receive folder transfers. Update LocalDrop on that device'
          '${currentDevice.isRelay ? ' and LocalDrop Server' : ''} to the '
          'latest version.',
        );
      }
    }
    final useCompression =
        compress && currentDevice.supportsFeature('compression');
    if (!await file.exists()) {
      throw FileSystemException(
        'The selected file no longer exists.',
        file.path,
      );
    }

    onProgress?.call(const TransferProgress(phase: TransferPhase.preparing));
    final size = await file.length();
    File? compressedFile;
    try {
      cancellation?.throwIfCancelled();
      final File transferFile;
      if (useCompression) {
        onProgress?.call(
          const TransferProgress(phase: TransferPhase.compressing),
        );
        final temporary = await getTemporaryDirectory();
        compressedFile = File(
          '${temporary.path}${Platform.pathSeparator}localdrop-${_randomHex(16)}.gz',
        );
        await file
            .openRead()
            .transform(gzip.encoder)
            .pipe(compressedFile.openWrite());
        cancellation?.throwIfCancelled();
        transferFile = compressedFile;
      } else {
        transferFile = file;
      }

      await _sendPreparedFile(
        file: file,
        transferFile: transferFile,
        device: currentDevice,
        relativePath: relativePath,
        originalSize: size,
        transferSize: await transferFile.length(),
        compressed: useCompression,
        cancellation: cancellation,
        onProgress: onProgress,
        batchId: batchId,
        batchIndex: batchIndex,
        batchTotal: batchTotal,
        batchFiles: batchFiles,
      );
    } catch (error) {
      if (cancellation?.isCancelled ?? false) {
        throw const TransferCancelledException();
      }
      rethrow;
    } finally {
      if (compressedFile != null && await compressedFile.exists()) {
        await compressedFile.delete();
      }
    }
  }

  Future<void> _sendPreparedFile({
    required File file,
    required File transferFile,
    required NearbyDevice device,
    required String? relativePath,
    required int originalSize,
    required int transferSize,
    required bool compressed,
    required TransferCancellation? cancellation,
    required void Function(TransferProgress progress)? onProgress,
    String? batchId,
    int? batchIndex,
    int? batchTotal,
    List<String>? batchFiles,
  }) async {
    final fileName = file.uri.pathSegments.last;
    if (device.isRelay) {
      await _sendViaRelay(
        fileName: fileName,
        relativePath: relativePath,
        transferFile: transferFile,
        device: device,
        originalSize: originalSize,
        transferSize: transferSize,
        compressed: compressed,
        cancellation: cancellation,
        onProgress: onProgress,
        batchId: batchId,
        batchIndex: batchIndex,
        batchTotal: batchTotal,
        batchFiles: batchFiles,
      );
      return;
    }

    cancellation?.throwIfCancelled();
    onProgress?.call(
      const TransferProgress(phase: TransferPhase.awaitingApproval),
    );
    final server = Uri(scheme: 'http', host: device.address, port: device.port);
    final approvalUri = server.resolve('/api/request');
    final approvalRequest = await _httpClient
        .postUrl(approvalUri)
        .timeout(const Duration(seconds: 15));
    approvalRequest
      ..headers.set('X-LocalDrop-Token', device.token)
      ..headers.set('X-LocalDrop-Device-Name', Uri.encodeComponent(_deviceName))
      ..headers.set('X-LocalDrop-File-Name', Uri.encodeComponent(fileName))
      ..headers.set('X-LocalDrop-File-Size', '$originalSize')
      ..headers.set('X-LocalDrop-Transfer-Size', '$transferSize')
      ..headers.set('X-LocalDrop-Compressed', '$compressed')
      ..contentLength = 0;
    if (relativePath != null && relativePath.isNotEmpty) {
      approvalRequest.headers.set(
        'X-LocalDrop-Relative-Path',
        Uri.encodeComponent(relativePath),
      );
    }
    if (batchId != null && batchId.isNotEmpty) {
      approvalRequest.headers.set(
        'X-LocalDrop-Batch-Id',
        Uri.encodeComponent(batchId),
      );
      if (batchIndex != null) {
        approvalRequest.headers.set('X-LocalDrop-Batch-Index', '$batchIndex');
      }
      if (batchTotal != null) {
        approvalRequest.headers.set('X-LocalDrop-Batch-Total', '$batchTotal');
      }
    }

    void abortApproval() => approvalRequest.abort();
    cancellation?.addListener(abortApproval);
    late final HttpClientResponse approval;
    try {
      approval = await _awaitCancellable(
        approvalRequest.close().timeout(
          _approvalTimeout,
          onTimeout: () {
            approvalRequest.abort();
            throw HttpException(
              '${device.name} did not respond to the transfer request. '
              'Make sure LocalDrop is running on that device and allowed '
              'through the firewall.',
              uri: approvalUri,
            );
          },
        ),
        cancellation,
      );
    } finally {
      cancellation?.removeListener(abortApproval);
    }
    cancellation?.throwIfCancelled();
    final ticket = await _responseBody(approval);
    if (approval.statusCode != HttpStatus.ok || ticket.isEmpty) {
      throw HttpException(
        ticket.isEmpty
            ? 'The recipient declined or could not approve the transfer.'
            : ticket,
        uri: approvalUri,
      );
    }

    cancellation?.throwIfCancelled();
    final uploadUri = server.resolve('/api/upload');
    final uploadRequest = await _httpClient
        .postUrl(uploadUri)
        .timeout(const Duration(seconds: 15));
    uploadRequest
      ..headers.set('X-LocalDrop-Token', device.token)
      ..headers.set('X-LocalDrop-Ticket', ticket)
      ..contentLength = transferSize;
    void abortUpload() => uploadRequest.abort();
    cancellation?.addListener(abortUpload);
    late final HttpClientResponse upload;
    try {
      await _awaitCancellable(
        uploadRequest.addStream(
          _reportProgress(
            transferFile.openRead(),
            transferSize,
            onProgress,
            cancellation: cancellation,
          ),
        ),
        cancellation,
      );
      upload = await _awaitCancellable(
        uploadRequest.close().timeout(const Duration(hours: 12)),
        cancellation,
      );
    } finally {
      cancellation?.removeListener(abortUpload);
    }
    cancellation?.throwIfCancelled();
    final message = await _responseBody(upload);
    if (upload.statusCode != HttpStatus.ok) {
      switch (upload.headers.value('X-LocalDrop-Cancelled')) {
        case 'conflict':
          throw const RecipientCancelledTransfer(conflict: true);
        case 'true':
          throw const RecipientCancelledTransfer();
      }
      throw HttpException(
        message.isEmpty ? 'The recipient could not save the file.' : message,
        uri: uploadUri,
      );
    }
    onProgress?.call(
      TransferProgress(
        phase: TransferPhase.sending,
        sent: transferSize,
        total: transferSize,
      ),
    );
  }

  Future<void> _sendViaRelay({
    required String fileName,
    required String? relativePath,
    required File transferFile,
    required NearbyDevice device,
    required int originalSize,
    required int transferSize,
    required bool compressed,
    required TransferCancellation? cancellation,
    required void Function(TransferProgress progress)? onProgress,
    String? batchId,
    int? batchIndex,
    int? batchTotal,
    List<String>? batchFiles,
  }) async {
    final preset = _serverPreset;
    final recipientId = device.serverDeviceId;
    if (!_serverEnabled ||
        preset == null ||
        recipientId == null ||
        device.serverPresetId != preset.id) {
      throw const HttpException('The selected server is no longer active.');
    }
    if (relativePath != null &&
        relativePath.isNotEmpty &&
        _serverConnected &&
        !_serverSupportsFolders) {
      throw const HttpException(
        'The selected server does not support folder transfers. '
        'Update LocalDrop Server to the latest version.',
      );
    }

    cancellation?.throwIfCancelled();
    onProgress?.call(
      const TransferProgress(phase: TransferPhase.awaitingApproval),
    );
    final approvalUri = _serverUri(preset, '/api/server/request');
    final approval = await _serverRequest(
      preset,
      'POST',
      '/api/server/request',
      cancellation: cancellation,
      jsonBody: {
        'senderId': _deviceId,
        'recipientId': recipientId,
        'fileName': fileName,
        'relativePath': ?relativePath,
        'originalSize': originalSize,
        'transferSize': transferSize,
        'compressed': compressed,
        'batchId': ?batchId,
        'batchIndex': ?batchIndex,
        'batchTotal': ?batchTotal,
        if (batchFiles != null && batchFiles.isNotEmpty)
          'batchFiles': batchFiles,
      },
    ).timeout(const Duration(hours: 12));
    cancellation?.throwIfCancelled();
    final approvalBody = await _responseBody(approval);
    if (approval.statusCode != HttpStatus.ok) {
      throw HttpException(
        approvalBody.isEmpty
            ? 'The recipient did not approve the transfer.'
            : approvalBody,
        uri: approvalUri,
      );
    }

    final decoded = jsonDecode(approvalBody);
    final ticket = decoded is Map<String, dynamic> ? decoded['ticket'] : null;
    if (ticket is! String || ticket.isEmpty) {
      throw const FormatException(
        'The server returned an invalid upload ticket.',
      );
    }

    cancellation?.throwIfCancelled();
    final uploadPath = Uri(
      path: '/api/server/upload',
      queryParameters: {'ticket': ticket, 'senderId': _deviceId},
    ).toString();
    final upload = await _serverRequest(
      preset,
      'POST',
      uploadPath,
      cancellation: cancellation,
      bodyStream: _reportProgress(
        transferFile.openRead(),
        transferSize,
        onProgress,
        cancellation: cancellation,
      ),
      contentLength: transferSize,
    );
    cancellation?.throwIfCancelled();
    final uploadBody = await _responseBody(upload);
    if (upload.statusCode != HttpStatus.ok) {
      throw HttpException(
        uploadBody.isEmpty
            ? 'The server could not relay the file.'
            : uploadBody,
        uri: _serverUri(preset, uploadPath),
      );
    }
    onProgress?.call(
      TransferProgress(
        phase: TransferPhase.sending,
        sent: transferSize,
        total: transferSize,
      ),
    );
  }

  Stream<List<int>> _reportProgress(
    Stream<List<int>> source,
    int total,
    void Function(TransferProgress progress)? onProgress, {
    TransferCancellation? cancellation,
  }) async* {
    if (onProgress == null && cancellation == null) {
      yield* source;
      return;
    }
    var sent = 0;
    onProgress?.call(
      TransferProgress(phase: TransferPhase.sending, sent: sent, total: total),
    );
    await for (final chunk in source) {
      cancellation?.throwIfCancelled();
      sent += chunk.length;
      onProgress?.call(
        TransferProgress(
          phase: TransferPhase.sending,
          sent: sent,
          total: total,
        ),
      );
      yield chunk;
    }
  }

  Future<HttpClientResponse> _serverRequest(
    ServerPreset preset,
    String method,
    String path, {
    Object? jsonBody,
    Stream<List<int>>? bodyStream,
    int? contentLength,
    TransferCancellation? cancellation,
  }) async {
    final uri = _serverUri(
      preset,
      path,
      host: await _resolveServerHost(preset),
    );
    final request = method == 'GET'
        ? await _httpClient.getUrl(uri)
        : await _httpClient.postUrl(uri);
    void abort() => request.abort();
    cancellation?.addListener(abort);
    try {
      request.headers.set('X-LocalDrop-Key', preset.accessKey);
      if (jsonBody != null) {
        final bytes = utf8.encode(jsonEncode(jsonBody));
        request
          ..headers.contentType = ContentType.json
          ..contentLength = bytes.length
          ..add(bytes);
      } else if (bodyStream != null) {
        if (contentLength == null || contentLength < 0) {
          throw ArgumentError.value(contentLength, 'contentLength');
        }
        request.contentLength = contentLength;
        await _awaitCancellable(request.addStream(bodyStream), cancellation);
      }
      return await _awaitCancellable(
        request.close().timeout(const Duration(hours: 12)),
        cancellation,
      );
    } finally {
      cancellation?.removeListener(abort);
    }
  }

  Uri _serverUri(ServerPreset preset, String value, {String? host}) {
    final path = Uri.parse(value);
    var uriHost = host ?? preset.address;
    if (uriHost.contains('://')) {
      final parsed = Uri.tryParse(uriHost);
      if (parsed != null && parsed.host.isNotEmpty) uriHost = parsed.host;
    }
    return Uri(
      scheme: preset.useTls ? 'https' : 'http',
      host: uriHost,
      port: preset.port,
      path: path.path.startsWith('/') ? path.path.substring(1) : path.path,
      query: path.hasQuery ? path.query : null,
    );
  }

  /// Resolves a server preset that points at this machine to the IPv4
  /// loopback address. This lets the desktop client connect to a LocalDrop
  /// Server running on the same PC without relying on a working LAN route.
  Future<String> _resolveServerHost(ServerPreset preset) async {
    final configuredAddress = preset.address.trim();
    final cached = _resolvedServerHosts[configuredAddress];
    if (cached != null) return cached;

    var address = configuredAddress;
    if (address.contains('://')) {
      final parsed = Uri.tryParse(address);
      if (parsed != null && parsed.host.isNotEmpty) address = parsed.host;
    }
    var resolved = address;
    try {
      if (address.isEmpty) return address;
      final parsed = InternetAddress.tryParse(address);
      if (address.toLowerCase() == 'localhost' ||
          (parsed != null && parsed.isLoopback)) {
        resolved = InternetAddress.loopbackIPv4.address;
      } else {
        final localAddresses = await _localAddresses();
        if (parsed != null) {
          if (localAddresses.contains(parsed.address)) {
            resolved = InternetAddress.loopbackIPv4.address;
          }
        } else if (address.toLowerCase() ==
            Platform.localHostname.toLowerCase()) {
          resolved = InternetAddress.loopbackIPv4.address;
        } else {
          final lookedUp = await InternetAddress.lookup(address)
              .timeout(const Duration(seconds: 3));
          if (lookedUp.any(
            (item) => item.isLoopback || localAddresses.contains(item.address),
          )) {
            resolved = InternetAddress.loopbackIPv4.address;
          }
        }
      }
    } on Object {
      // Keep the configured address when it cannot be resolved here.
    }
    _resolvedServerHosts[configuredAddress] = resolved;
    return resolved;
  }

  Future<Set<String>> _localAddresses() async {
    final addresses = <String>{
      InternetAddress.loopbackIPv4.address,
      InternetAddress.loopbackIPv6.address,
    };
    try {
      final interfaces = await NetworkInterface.list();
      for (final interface in interfaces) {
        for (final address in interface.addresses) {
          addresses.add(address.address);
        }
      }
    } on Object {
      // The loopback address is still usable when interfaces cannot be read.
    }
    return addresses;
  }

  Future<String> _responseBody(HttpClientResponse response) =>
      utf8.decoder.bind(response).join();

  /// Completes with [future], but fails as soon as [cancellation] is triggered.
  ///
  /// `HttpClientRequest.abort()` usually ends the pending request, but this
  /// makes cancellation immediate even when the socket does not notice.
  Future<T> _awaitCancellable<T>(
    Future<T> future,
    TransferCancellation? cancellation,
  ) async {
    if (cancellation == null) return future;
    cancellation.throwIfCancelled();
    final completer = Completer<T>();
    void onCancel() {
      if (!completer.isCompleted) {
        completer.completeError(const TransferCancelledException());
      }
    }

    cancellation.addListener(onCancel);
    try {
      return await Future.any([future, completer.future]);
    } finally {
      cancellation.removeListener(onCancel);
    }
  }

  Future<void> _pollServer() async {
    final preset = _serverPreset;
    if (!_serverEnabled ||
        preset == null ||
        _serverPollInProgress ||
        _disposed) {
      return;
    }
    _serverPollInProgress = true;
    try {
      final response =
          await _serverRequest(
            preset,
            'POST',
            '/api/server/heartbeat',
            jsonBody: {
              'id': _deviceId,
              'name': deviceName,
              'port': _transferPort,
              'token': _token,
              'protocol': localDropProtocolVersion,
              'features': localDropFeatures.toList(),
            },
          ).timeout(
            _serverConnected
                ? const Duration(seconds: 10)
                : const Duration(seconds: 5),
          );
      final body = await _responseBody(response);
      if (_serverPreset?.id != preset.id || !_serverEnabled) return;
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException(
          body.isEmpty ? 'The server rejected this device.' : body,
          uri: _serverUri(preset, '/api/server/heartbeat'),
        );
      }

      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic> ||
          (decoded['mode'] != 'relay' && decoded['mode'] != 'discovery') ||
          decoded['clients'] is! List) {
        throw const FormatException(
          'The server returned an invalid device list.',
        );
      }
      _serverMode = decoded['mode'] as String;
      final protocol = decoded['protocol'];
      final features = decoded['features'];
      _serverSupportsFolders =
          (protocol is int && protocol >= 2) ||
          (features is List && features.contains('folders'));
      _serverConnected = true;
      _serverDevices.clear();
      for (final item in decoded['clients'] as List<Object?>) {
        if (item is! Map<String, dynamic>) continue;
        final id = item['id'];
        final name = item['name'];
        final address = item['address'];
        final port = item['port'];
        final token = item['token'];
        if (id is! String ||
            id.isEmpty ||
            name is! String ||
            name.isEmpty ||
            address is! String ||
            address.isEmpty ||
            port is! int ||
            port < 1 ||
            port > 65535 ||
            token is! String ||
            token.isEmpty) {
          continue;
        }
        // Never list this client itself, even if a server echoes it back.
        if (id == _deviceId || token == _token) continue;
        final namespacedId = 'server:${preset.id}:$id';
        final clientProtocol = item['protocol'];
        final clientFeatures = <String>{};
        final rawFeatures = item['features'];
        if (rawFeatures is List) {
          for (final feature in rawFeatures) {
            if (feature is String && feature.isNotEmpty) {
              clientFeatures.add(feature);
            }
          }
        }
        _serverDevices[namespacedId] = NearbyDevice(
          id: namespacedId,
          name: name,
          address: address,
          port: port,
          token: token,
          lastSeen: DateTime.now(),
          serverPresetId: preset.id,
          serverDeviceId: id,
          serverAddress: preset.address,
          serverPort: preset.port,
          serverAccessKey: preset.accessKey,
          serverUsesTls: preset.useTls,
          isRelay: _serverMode == 'relay',
          protocol: clientProtocol is int && clientProtocol >= 1
              ? clientProtocol
              : 1,
          features: clientFeatures,
        );
      }
      _serverError = null;
      _setLocalDiscoveryActive(false);
      _publishDevices();
      if (_serverMode == 'relay') {
        unawaited(_pollServerRequests(preset));
        unawaited(_pollRelayInbox(preset));
      }
    } on Exception catch (error) {
      if (_serverPreset?.id == preset.id && _serverEnabled) {
        _serverDevices.clear();
        _serverConnected = false;
        _serverSupportsFolders = false;
        _serverError = error.toString();
        _setLocalDiscoveryActive(true);
        _publishDevices();
      }
    } finally {
      _serverPollInProgress = false;
    }
  }

  Future<void> _pollServerRequests(ServerPreset preset) async {
    try {
      final path = Uri(
        path: '/api/server/requests',
        queryParameters: {'deviceId': _deviceId},
      ).toString();
      final response = await _serverRequest(preset, 'GET', path);
      final body = await _responseBody(response);
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException(body.isEmpty ? 'Could not load requests.' : body);
      }
      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic> || decoded['requests'] is! List) {
        throw const FormatException('The server returned invalid requests.');
      }
      for (final request in decoded['requests'] as List<Object?>) {
        if (request is! Map<String, dynamic>) continue;
        final id = request['id'];
        final senderId = request['senderId'];
        final senderName = request['senderName'];
        final fileName = request['fileName'];
        final relativePath = request['relativePath'];
        final size = request['originalSize'];
        if (id is! String ||
            senderId is! String ||
            senderName is! String ||
            fileName is! String ||
            (relativePath != null && relativePath is! String) ||
            size is! int ||
            !_activeServerRequests.add(id)) {
          continue;
        }
        final batch = _parseBatchMetadata(
          request['batchId'],
          request['batchIndex'],
          request['batchTotal'],
        );
        final batchFiles = _parseBatchFiles(request['batchFiles']);
        if (batch != null && batchFiles != null) {
          _rememberBatchFiles(batch.id, batchFiles);
        }
        unawaited(
          _respondToServerRequest(
            preset,
            id: id,
            senderId: senderId,
            senderName: senderName,
            fileName: fileName,
            relativePath: relativePath is String ? relativePath : null,
            size: size,
            batchId: batch?.id,
            batchIndex: batch?.index,
            batchTotal: batch?.total,
            batchFiles: batch == null
                ? null
                : (_incomingBatchManifests[batch.id] ?? batchFiles),
          ),
        );
      }
    } on Exception catch (error) {
      _setServerError(error);
    }
  }

  Future<void> _respondToServerRequest(
    ServerPreset preset, {
    required String id,
    required String senderId,
    required String senderName,
    required String fileName,
    required String? relativePath,
    required int size,
    String? batchId,
    int? batchIndex,
    int? batchTotal,
    List<String>? batchFiles,
  }) async {
    try {
      final accepted = await onIncomingTransfer(
        IncomingTransfer(
          fileName: fileName,
          size: size,
          senderAddress: senderName,
          senderName: senderName,
          relativePath: relativePath,
          batchId: batchId,
          batchIndex: batchIndex,
          batchTotal: batchTotal,
          batchFiles: batchFiles,
        ),
      );
      final response = await _serverRequest(
        preset,
        'POST',
        '/api/server/decision',
        jsonBody: {'id': id, 'deviceId': _deviceId, 'accept': accepted},
      );
      if (response.statusCode != HttpStatus.ok) {
        final body = await _responseBody(response);
        // The server removes a request that expired while the prompt was open.
        // That is expected and should not surface as a connection error.
        if (response.statusCode == HttpStatus.badRequest ||
            response.statusCode == HttpStatus.notFound) {
          return;
        }
        throw HttpException(body);
      }
    } on Exception catch (error) {
      _setServerError(error);
    } finally {
      _activeServerRequests.remove(id);
    }
  }

  Future<void> _pollRelayInbox(ServerPreset preset) async {
    try {
      final path = Uri(
        path: '/api/server/inbox',
        queryParameters: {'deviceId': _deviceId},
      ).toString();
      final response = await _serverRequest(preset, 'GET', path);
      final body = await _responseBody(response);
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException(
          body.isEmpty ? 'Could not load the relay inbox.' : body,
        );
      }
      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic> || decoded['transfers'] is! List) {
        throw const FormatException('The server returned an invalid inbox.');
      }
      for (final transfer in decoded['transfers'] as List<Object?>) {
        if (transfer is! Map<String, dynamic>) continue;
        final id = transfer['id'];
        if (id is! String ||
            _completedRelayTransfers.contains(id) ||
            !_activeRelayTransfers.add(id)) {
          continue;
        }
        unawaited(_receiveRelayTransfer(preset, transfer));
      }
    } on Exception catch (error) {
      _setServerError(error);
    }
  }

  Future<void> _receiveRelayTransfer(
    ServerPreset preset,
    Map<String, dynamic> transfer,
  ) async {
    final id = transfer['id'];
    final fileName = transfer['fileName'];
    final relativePath = transfer['relativePath'];
    final originalSize = transfer['originalSize'];
    final transferSize = transfer['transferSize'];
    final compressed = transfer['compressed'];
    final senderName = transfer['senderName'];
    if (id is! String ||
        fileName is! String ||
        (relativePath != null && relativePath is! String) ||
        originalSize is! int ||
        transferSize is! int ||
        compressed is! bool ||
        senderName is! String) {
      _setServerError(
        const FormatException('The relay transfer metadata is invalid.'),
      );
      if (id is String) _activeRelayTransfers.remove(id);
      return;
    }
    final batch = _parseBatchMetadata(
      transfer['batchId'],
      transfer['batchIndex'],
      transfer['batchTotal'],
    );
    final batchFiles = _parseBatchFiles(transfer['batchFiles']);
    if (batch != null && batchFiles != null) {
      _rememberBatchFiles(batch.id, batchFiles);
    }

    final name = relativePath is String && relativePath.isNotEmpty
        ? relativePath
        : fileName;
    final cancellation = TransferCancellation();
    void reportProgress(TransferProgress progress) {
      onIncomingProgress(
        IncomingTransferProgress(
          fileName: name,
          progress: progress,
          cancellation: cancellation,
          batchId: batch?.id,
          batchIndex: batch?.index,
          batchTotal: batch?.total,
        ),
      );
    }

    try {
      reportProgress(
        TransferProgress(
          phase: TransferPhase.receiving,
          sent: 0,
          total: originalSize,
        ),
      );
      final path = Uri(
        path: '/api/server/download',
        queryParameters: {'id': id, 'deviceId': _deviceId},
      ).toString();
      final response = await _serverRequest(
        preset,
        'GET',
        path,
        cancellation: cancellation,
      );
      if (response.statusCode != HttpStatus.ok ||
          response.contentLength != transferSize) {
        final body = await _responseBody(response);
        throw HttpException(
          body.isEmpty
              ? 'The server could not download the relayed file.'
              : body,
        );
      }
      await _saveIncomingStream(
        incoming: compressed ? gzip.decoder.bind(response) : response,
        fileName: fileName,
        relativePath: relativePath is String ? relativePath : null,
        originalSize: originalSize,
        senderName: senderName,
        senderAddress: preset.address,
        cancellation: cancellation,
        onProgress: reportProgress,
        batchId: batch?.id,
        batchIndex: batch?.index,
        batchTotal: batch?.total,
      );
      _completedRelayTransfers.add(id);
      final finish = await _serverRequest(
        preset,
        'POST',
        '/api/server/finish',
        jsonBody: {'id': id, 'deviceId': _deviceId},
      );
      if (finish.statusCode != HttpStatus.ok) {
        throw HttpException(await _responseBody(finish));
      }
    } on TransferCancelledException {
      _completedRelayTransfers.add(id);
      onIncomingTransferFailed?.call(
        name,
        size: originalSize,
        senderName: senderName,
        conflict: false,
        batchId: batch?.id,
        batchIndex: batch?.index,
      );
      await _finishRelayCancelled(preset, id);
    } on IncomingFileConflictCancelled {
      _completedRelayTransfers.add(id);
      onIncomingTransferFailed?.call(
        name,
        size: originalSize,
        senderName: senderName,
        conflict: true,
        batchId: batch?.id,
        batchIndex: batch?.index,
      );
      await _finishRelayCancelled(preset, id, conflict: true);
    } on Exception catch (error) {
      if (cancellation.isCancelled) {
        _completedRelayTransfers.add(id);
      } else {
        _setServerError(error);
      }
    } finally {
      _activeRelayTransfers.remove(id);
      onIncomingTransferEnded(name);
    }
  }

  void _setServerError(Object error) {
    _serverError = error.toString();
    _publishDevices();
  }

  Future<void> _finishRelayCancelled(
    ServerPreset preset,
    String id, {
    bool conflict = false,
  }) async {
    try {
      final finish = await _serverRequest(
        preset,
        'POST',
        '/api/server/finish',
        jsonBody: {
          'id': id,
          'deviceId': _deviceId,
          'cancelled': true,
          'reason': conflict ? 'conflict' : 'cancelled',
        },
      );
      await _responseBody(finish);
    } on Exception {
      // The server will clean up the relayed file when it expires.
    }
  }

  void _handleSocketEvent(RawDatagramSocket socket, RawSocketEvent event) {
    if (event == RawSocketEvent.closed) {
      if (identical(_discoverySocket, socket)) {
        _discoverySocket = null;
        _scheduleDiscoveryRecovery();
      }
      return;
    }
    if (event != RawSocketEvent.read) return;

    Datagram? datagram;
    while ((datagram = socket.receive()) != null) {
      _handleDatagram(datagram!);
    }
  }

  void _handleDatagram(Datagram datagram) {
    if (!_localDiscoveryActive) return;
    try {
      final decoded = jsonDecode(utf8.decode(datagram.data));
      if (decoded is! Map<String, dynamic> ||
          decoded['id'] == _deviceId ||
          decoded['token'] == _token) {
        return;
      }
      final discoveryProtocol = decoded['protocol'];
      if (discoveryProtocol is! int || discoveryProtocol < 1) return;
      final capabilities = decoded['capabilities'];
      final protocol = capabilities is int && capabilities >= 1
          ? capabilities
          : discoveryProtocol;

      final id = decoded['id'];
      final name = decoded['name'];
      final port = decoded['port'];
      final token = decoded['token'];
      if (id is! String ||
          id.isEmpty ||
          name is! String ||
          name.isEmpty ||
          port is! int ||
          port < 1 ||
          port > 65535 ||
          token is! String ||
          token.isEmpty ||
          datagram.address.type != InternetAddressType.IPv4) {
        return;
      }

      final features = <String>{};
      final rawFeatures = decoded['features'];
      if (rawFeatures is List) {
        for (final feature in rawFeatures) {
          if (feature is String && feature.isNotEmpty) features.add(feature);
        }
      }

      _lastDatagramAt = DateTime.now();
      // A device relaunch gets a new id. Drop any older entry from the same
      // address so the list does not show a stale duplicate alongside it.
      _knownDevices.removeWhere(
        (knownId, device) =>
            knownId != id && device.address == datagram.address.address,
      );
      _knownDevices[id] = NearbyDevice(
        id: id,
        name: name,
        address: datagram.address.address,
        port: port,
        token: token,
        lastSeen: DateTime.now(),
        protocol: protocol,
        features: features,
      );
      _publishDevices();

      // Answer direct broadcasts immediately. This keeps a device visible even
      // if its own beacon timer is delayed while the window is hidden.
      if (decoded['reply'] != true) {
        _sendPresenceTo(datagram.address, datagram.port);
      }
    } on FormatException {
      return;
    }
  }

  List<int> _presencePayload({bool reply = false}) {
    return utf8.encode(
      jsonEncode({
        'protocol': localDropDiscoveryProtocol,
        'capabilities': localDropProtocolVersion,
        'features': localDropFeatures.toList(),
        'id': _deviceId,
        'name': deviceName,
        'port': _transferPort,
        'token': _token,
        if (reply) 'reply': true,
      }),
    );
  }

  void _broadcastPresence() {
    if (!_started || !_localDiscoveryActive) return;
    final socket = _discoverySocket;
    if (socket == null) {
      unawaited(_recoverDiscoverySocket());
      return;
    }

    final payload = _presencePayload();
    var sent = false;
    Object? lastError;
    for (final address in _broadcastAddresses) {
      try {
        if (socket.send(payload, address, _discoveryPort) > 0) {
          sent = true;
        }
      } on Object catch (error) {
        lastError = error;
      }
    }
    _lastBeaconAt = DateTime.now();
    if (sent) return;
    if (lastError != null) _setError(lastError);
    unawaited(_recoverDiscoverySocket());
  }

  void _sendPresenceTo(InternetAddress address, int port) {
    final socket = _discoverySocket;
    if (socket == null) return;
    try {
      socket.send(_presencePayload(reply: true), address, port);
    } on Object catch (error) {
      _setError(error);
      unawaited(_recoverDiscoverySocket());
    }
  }

  Future<bool> _refreshNetworkState() async {
    final signature = await _networkSignature();
    if (signature == _interfaceSignature) return false;
    _interfaceSignature = signature;
    _broadcastAddresses = await _currentBroadcastAddresses();
    await _recoverDiscoverySocket();
    return true;
  }

  Future<void> _checkHealth() async {
    if (_disposed || _healthCheckInProgress) return;
    _healthCheckInProgress = true;
    try {
      if (_localDiscoveryActive) {
        final changed = await _refreshNetworkState();
        if (changed) return;
        if (_discoverySocket == null) {
          await _recoverDiscoverySocket();
        } else if (DateTime.now().difference(_lastBeaconAt) >
            const Duration(seconds: 8)) {
          _broadcastPresence();
        }
        final lastDatagram = _lastDatagramAt;
        if (lastDatagram != null &&
            DateTime.now().difference(lastDatagram) >
                const Duration(seconds: 30)) {
          // Peers stopped arriving even though the beacon is still sending.
          // This happens when the UDP socket goes stale after sleep or when
          // another process starts sharing the discovery port; rebinding
          // reclaims it.
          await _recoverDiscoverySocket();
        }
      }
      if (_server == null) await _recoverServer();
    } finally {
      _healthCheckInProgress = false;
    }
  }

  Future<String> _networkSignature() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      );
      final parts = <String>[];
      for (final interface in interfaces) {
        final addresses =
            interface.addresses
                .map((address) => '${address.address}/${address.prefixLength}')
                .toList()
              ..sort();
        parts.add(
          '${interface.index}:${interface.name}:${addresses.join(',')}',
        );
      }
      parts.sort();
      return parts.join('|');
    } on Object {
      return '';
    }
  }

  Future<List<InternetAddress>> _currentBroadcastAddresses() async {
    final addresses = <String, InternetAddress>{
      '255.255.255.255': InternetAddress('255.255.255.255'),
    };
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      );
      for (final interface in interfaces) {
        for (final address in interface.addresses) {
          final broadcast = address.broadcast;
          if (broadcast != null) {
            addresses[broadcast.address] = broadcast;
          }
        }
      }
    } on Object {
      // Keep the limited broadcast address when interfaces cannot be listed.
    }
    return addresses.values.toList(growable: false);
  }

  Future<void> _recoverDiscoverySocket() async {
    if (_disposed ||
        !_started ||
        !_localDiscoveryActive ||
        _discoveryRecoveryInProgress) {
      return;
    }
    final now = DateTime.now();
    if (now.difference(_lastDiscoveryRecoveryAt) < const Duration(seconds: 2)) {
      // Avoid hammering bind() when the port is held by another process. The
      // beacon timer retries shortly, and the health check retries later.
      return;
    }
    _lastDiscoveryRecoveryAt = now;
    _discoveryRecoveryInProgress = true;
    try {
      final previous = _discoverySocket;
      _discoverySocket = null;
      previous?.close();
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        _discoveryPort,
        reuseAddress: true,
      );
      _discoverySocket = socket;
      _attachDiscoverySocket(socket);
      _lastError = null;
      _discoveryError = null;
      // Give the freshly bound socket a grace period before the health check
      // decides it has gone stale and rebinds it again.
      _lastDatagramAt = DateTime.now();
      _broadcastPresence();
    } on Object catch (error) {
      _setError(error);
      _discoveryError = error.toString();
      _publishDevices();
    } finally {
      _discoveryRecoveryInProgress = false;
    }
  }

  void _attachDiscoverySocket(RawDatagramSocket socket) {
    socket
      ..broadcastEnabled = true
      ..listen(
        (event) => _handleSocketEvent(socket, event),
        onError: (Object error, StackTrace stackTrace) {
          _setError(error);
          if (identical(_discoverySocket, socket)) {
            _discoverySocket = null;
            socket.close();
            _scheduleDiscoveryRecovery();
          }
        },
        onDone: () {
          if (identical(_discoverySocket, socket)) {
            _discoverySocket = null;
            _scheduleDiscoveryRecovery();
          }
        },
      );
  }

  void _scheduleDiscoveryRecovery() {
    unawaited(
      Future<void>.delayed(const Duration(seconds: 1), _recoverDiscoverySocket),
    );
  }

  void _removeStaleDevices() {
    final cutoff = DateTime.now().subtract(_deviceTimeout);
    _knownDevices.removeWhere((_, device) => device.lastSeen.isBefore(cutoff));
    _pendingUploads.removeWhere(
      (_, upload) => upload.expiresAt.isBefore(DateTime.now()),
    );
    _publishDevices();
  }

  void _publishDevices() {
    if (_devicesController.isClosed) return;
    final devices =
        [..._knownDevices.values, ..._serverDevices.values]
            .where(
              (device) =>
                  device.id != _deviceId &&
                  device.serverDeviceId != _deviceId &&
                  device.token != _token,
            )
            .toList()
          ..sort(
            (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
          );
    _devicesController.add(List.unmodifiable(devices));
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final response = request.response;
    if (request.method != 'POST') {
      response.statusCode = HttpStatus.notFound;
      await response.close();
      return;
    }

    if (request.headers.value('X-LocalDrop-Token') != _token) {
      response.statusCode = HttpStatus.forbidden;
      response.write('This transfer is not authorized.');
      await response.close();
      return;
    }

    switch (request.uri.path) {
      case '/api/batch':
        await _handleBatchManifest(request);
        return;
      case '/api/request':
        await _handleApprovalRequest(request);
        return;
      case '/api/upload':
        await _handleUploadRequest(request);
        return;
      default:
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
    }
  }

  Future<void> _handleBatchManifest(HttpRequest request) async {
    final response = request.response;
    if (request.contentLength > 2 * 1024 * 1024) {
      response.statusCode = HttpStatus.requestEntityTooLarge;
      response.write('The batch manifest is too large.');
      await response.close();
      return;
    }
    try {
      final decoded = jsonDecode(await utf8.decoder.bind(request).join());
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('The batch manifest must be an object.');
      }
      final batchId = decoded['batchId'];
      final files = _parseBatchFiles(decoded['files']);
      if (batchId is! String ||
          batchId.trim().isEmpty ||
          batchId.length > 128 ||
          files == null) {
        throw const FormatException('The batch manifest is invalid.');
      }
      _rememberBatchFiles(batchId.trim(), files);
      response.statusCode = HttpStatus.ok;
      response.write('Batch recorded.');
    } on Object {
      response.statusCode = HttpStatus.badRequest;
      response.write('The batch manifest is invalid.');
    }
    await response.close();
  }

  Future<void> _handleApprovalRequest(HttpRequest request) async {
    final response = request.response;
    if (request.contentLength != 0) {
      response.statusCode = HttpStatus.badRequest;
      response.write('An approval request must not contain file data.');
      await response.close();
      return;
    }

    final sizeValue = request.headers.value('X-LocalDrop-File-Size');
    final size = sizeValue == null ? null : int.tryParse(sizeValue);
    if (size == null || size < 0) {
      response.statusCode = HttpStatus.badRequest;
      response.write('A valid file size is required.');
      await response.close();
      return;
    }

    final transferSizeValue = request.headers.value(
      'X-LocalDrop-Transfer-Size',
    );
    final transferSize = transferSizeValue == null
        ? null
        : int.tryParse(transferSizeValue);
    final compressedValue = request.headers.value('X-LocalDrop-Compressed');
    if (transferSize == null ||
        transferSize < 0 ||
        (compressedValue != 'true' && compressedValue != 'false')) {
      response.statusCode = HttpStatus.badRequest;
      response.write('The transfer metadata is invalid.');
      await response.close();
      return;
    }

    final encodedName = request.headers.value('X-LocalDrop-File-Name');
    if (encodedName == null) {
      response.statusCode = HttpStatus.badRequest;
      response.write('A file name is required.');
      await response.close();
      return;
    }

    late final String fileName;
    try {
      fileName = safeIncomingFileName(Uri.decodeComponent(encodedName));
    } on FormatException {
      response.statusCode = HttpStatus.badRequest;
      response.write('The file name is invalid.');
      await response.close();
      return;
    }

    final encodedSenderName = request.headers.value('X-LocalDrop-Device-Name');
    String? senderName;
    if (encodedSenderName != null) {
      try {
        final decoded = Uri.decodeComponent(encodedSenderName).trim();
        if (decoded.isNotEmpty) senderName = decoded;
      } on FormatException {
        // Fall back to showing the sender address.
      }
    }

    final encodedRelativePath = request.headers.value(
      'X-LocalDrop-Relative-Path',
    );
    String? relativePath;
    if (encodedRelativePath != null) {
      try {
        final decoded = Uri.decodeComponent(encodedRelativePath).trim();
        if (decoded.isNotEmpty) relativePath = decoded;
      } on FormatException {
        // Fall back to saving the file directly in the destination folder.
      }
    }

    final batch = _parseBatchMetadata(
      _decodeBatchHeader(request.headers.value('X-LocalDrop-Batch-Id')),
      int.tryParse(request.headers.value('X-LocalDrop-Batch-Index') ?? ''),
      int.tryParse(request.headers.value('X-LocalDrop-Batch-Total') ?? ''),
    );
    final batchFiles = batch == null ? null : _incomingBatchManifests[batch.id];

    final transfer = IncomingTransfer(
      fileName: fileName,
      size: size,
      senderAddress:
          request.connectionInfo?.remoteAddress.address ?? 'Unknown device',
      senderName: senderName,
      relativePath: relativePath,
      batchId: batch?.id,
      batchIndex: batch?.index,
      batchTotal: batch?.total,
      batchFiles: batchFiles,
    );
    late final bool accepted;
    try {
      accepted = await onIncomingTransfer(transfer);
    } catch (error) {
      response.statusCode = HttpStatus.internalServerError;
      response.write('Could not present the transfer request: $error');
      await response.close();
      return;
    }
    if (!accepted) {
      response.statusCode = HttpStatus.forbidden;
      response.write('The recipient declined this transfer.');
      await response.close();
      return;
    }

    final ticket = _randomHex(24);
    _pendingUploads[ticket] = _PendingUpload(
      fileName: fileName,
      relativePath: relativePath,
      originalSize: size,
      transferSize: transferSize,
      compressed: compressedValue == 'true',
      senderAddress:
          request.connectionInfo?.remoteAddress.address ?? 'Unknown device',
      senderName: senderName,
      cancellation: TransferCancellation(),
      expiresAt: DateTime.now().add(const Duration(minutes: 10)),
      batchId: batch?.id,
      batchIndex: batch?.index,
      batchTotal: batch?.total,
    );
    response.statusCode = HttpStatus.ok;
    response.write(ticket);
    await response.close();
  }

  Future<void> _handleUploadRequest(HttpRequest request) async {
    final response = request.response;
    final ticket = request.headers.value('X-LocalDrop-Ticket');
    final upload = ticket == null ? null : _pendingUploads[ticket];
    if (ticket == null ||
        upload == null ||
        upload.expiresAt.isBefore(DateTime.now())) {
      response.statusCode = HttpStatus.forbidden;
      response.write('This transfer has not been approved or has expired.');
      await response.close();
      return;
    }

    final senderAddress =
        request.connectionInfo?.remoteAddress.address ?? 'Unknown device';
    if (senderAddress != upload.senderAddress ||
        request.contentLength != upload.transferSize) {
      response.statusCode = HttpStatus.badRequest;
      response.write('The transfer does not match the approved request.');
      await response.close();
      return;
    }
    _pendingUploads.remove(ticket);
    final cancellation = upload.cancellation;
    void reportProgress(TransferProgress progress) {
      onIncomingProgress(
        IncomingTransferProgress(
          fileName: upload.relativePath ?? upload.fileName,
          progress: progress,
          cancellation: cancellation,
          batchId: upload.batchId,
          batchIndex: upload.batchIndex,
          batchTotal: upload.batchTotal,
        ),
      );
    }

    try {
      reportProgress(
        TransferProgress(
          phase: TransferPhase.receiving,
          sent: 0,
          total: upload.originalSize,
        ),
      );
      await _saveIncomingStream(
        incoming: upload.compressed ? gzip.decoder.bind(request) : request,
        fileName: upload.fileName,
        relativePath: upload.relativePath,
        originalSize: upload.originalSize,
        senderAddress: upload.senderAddress,
        senderName: upload.senderName,
        cancellation: cancellation,
        onProgress: reportProgress,
        batchId: upload.batchId,
        batchIndex: upload.batchIndex,
        batchTotal: upload.batchTotal,
      );
      response.statusCode = HttpStatus.ok;
      response.write('File received.');
      await response.close();
      return;
    } on TransferCancelledException {
      onIncomingTransferFailed?.call(
        upload.relativePath ?? upload.fileName,
        size: upload.originalSize,
        senderName: upload.senderName,
        conflict: false,
        batchId: upload.batchId,
        batchIndex: upload.batchIndex,
      );
      response.statusCode = HttpStatus.badRequest;
      response.headers.set('X-LocalDrop-Cancelled', 'true');
      response.write('The transfer was cancelled.');
    } on IncomingFileConflictCancelled {
      onIncomingTransferFailed?.call(
        upload.relativePath ?? upload.fileName,
        size: upload.originalSize,
        senderName: upload.senderName,
        conflict: true,
        batchId: upload.batchId,
        batchIndex: upload.batchIndex,
      );
      response.statusCode = HttpStatus.conflict;
      response.headers.set('X-LocalDrop-Cancelled', 'conflict');
      response.write('The recipient cancelled this transfer.');
    } catch (error) {
      response.statusCode = HttpStatus.internalServerError;
      response.write('The file could not be saved: $error');
    } finally {
      onIncomingTransferEnded(upload.relativePath ?? upload.fileName);
    }
    await response.close();
  }

  Future<String> _saveIncomingStream({
    required Stream<List<int>> incoming,
    required String fileName,
    String? relativePath,
    required int originalSize,
    String? senderName,
    String? senderAddress,
    TransferCancellation? cancellation,
    void Function(TransferProgress progress)? onProgress,
    String? batchId,
    int? batchIndex,
    int? batchTotal,
  }) async {
    var safeName = safeIncomingFileName(fileName);
    var relativeDirectory = '';
    if (relativePath != null && relativePath.isNotEmpty) {
      final safeRelative = safeIncomingRelativePath(relativePath);
      final segments = safeRelative.split(Platform.pathSeparator);
      if (segments.isNotEmpty) {
        safeName = segments.removeLast();
        relativeDirectory = segments.join(Platform.pathSeparator);
      }
    }
    var destination = saveDirectory();
    var isAndroidTree = destination?.startsWith('content://') ?? false;
    final stagingDirectory = isAndroidTree
        ? await getTemporaryDirectory()
        : null;
    final folderLabel = destination == null
        ? 'LocalDrop Received'
        : isAndroidTree
        ? 'the selected folder'
        : destination;

    late final String resolvedName;
    late final bool overwrite;
    if (isAndroidTree) {
      final tree = destination!;
      final choice = await _resolveIncomingFileName(
        fileName: safeName,
        size: originalSize,
        folderLabel: folderLabel,
        senderName: senderName,
        exists: (candidate) =>
            _androidFileExists(tree, relativeDirectory, candidate),
      );
      resolvedName = choice.name;
      overwrite = choice.overwrite;
    } else {
      final base =
          destination ??
          '${(await getApplicationDocumentsDirectory()).path}'
              '${Platform.pathSeparator}LocalDrop Received';
      final directory = relativeDirectory.isEmpty
          ? base
          : '$base${Platform.pathSeparator}$relativeDirectory';
      final choice = await _resolveIncomingFileName(
        fileName: safeName,
        size: originalSize,
        folderLabel: folderLabel,
        senderName: senderName,
        exists: (candidate) =>
            File('$directory${Platform.pathSeparator}$candidate').exists(),
      );
      resolvedName = choice.name;
      overwrite = choice.overwrite;
    }
    safeName = resolvedName;

    File? outputFile;
    IOSink? sink;
    var savedPath = '';
    var savedFolder = '';
    var deletePartialOutput = true;
    try {
      try {
        outputFile = await _createOutputFile(
          safeName,
          destination: stagingDirectory?.path ?? destination,
          relativeDirectory: isAndroidTree ? null : relativeDirectory,
          overwrite: isAndroidTree ? false : overwrite,
        );
        if (!isAndroidTree && overwrite) deletePartialOutput = false;
      } on FileSystemException {
        // The configured save folder was deleted or is no longer writable.
        // Recreate it in the default location rather than failing the whole
        // transfer.
        if (destination == null) rethrow;
        destination = null;
        isAndroidTree = false;
        outputFile = await _createOutputFile(
          safeName,
          relativeDirectory: relativeDirectory,
          overwrite: overwrite,
        );
        if (overwrite) deletePartialOutput = false;
      }
      sink = outputFile.openWrite();
      var receivedBytes = 0;
      onProgress?.call(
        TransferProgress(
          phase: TransferPhase.receiving,
          sent: receivedBytes,
          total: originalSize,
        ),
      );
      await for (final chunk in incoming) {
        cancellation?.throwIfCancelled();
        receivedBytes += chunk.length;
        if (receivedBytes > originalSize) {
          throw const FormatException(
            'The received file exceeds its approved size.',
          );
        }
        sink.add(chunk);
        onProgress?.call(
          TransferProgress(
            phase: TransferPhase.receiving,
            sent: receivedBytes,
            total: originalSize,
          ),
        );
      }
      if (receivedBytes != originalSize) {
        throw const FormatException('The transfer ended unexpectedly.');
      }
      await sink.flush();
      await sink.close();
      savedPath = outputFile.path;
      savedFolder = outputFile.parent.path;
      if (isAndroidTree) {
        try {
          savedPath =
              await _platformChannel.invokeMethod<String>('saveFileToTree', {
                'treeUri': destination,
                'sourcePath': outputFile.path,
                'fileName': safeName,
                'relativeDirectory': relativeDirectory,
                'overwrite': overwrite,
              }) ??
              (throw const FileSystemException(
                'Android did not return the saved file location.',
              ));
          savedFolder = destination ?? savedFolder;
          await outputFile.delete();
        } on PlatformException {
          // The selected Android folder was removed or its permission was
          // revoked. Keep the received file in the default app folder so the
          // transfer still succeeds.
          final fallback = await _createOutputFile(
            safeName,
            relativeDirectory: relativeDirectory,
            overwrite: overwrite,
          );
          await outputFile.copy(fallback.path);
          await outputFile.delete();
          savedPath = fallback.path;
          savedFolder = fallback.parent.path;
        }
      }
    } catch (error) {
      try {
        await sink?.close();
      } on FileSystemException {
        _setError('Could not close the incomplete file ${outputFile?.path}.');
      }
      if (deletePartialOutput &&
          outputFile != null &&
          await outputFile.exists()) {
        await outputFile.delete();
      }
      rethrow;
    }

    onTransferReceived(
      ReceivedFile(
        fileName: safeName,
        path: savedPath,
        folder: savedFolder.isEmpty ? null : savedFolder,
        senderName: senderName,
        senderAddress: senderAddress,
        relativePath: relativePath,
        size: originalSize,
        batchId: batchId,
        batchIndex: batchIndex,
        batchTotal: batchTotal,
      ),
    );
    return savedPath;
  }

  ({String id, int index, int total})? _parseBatchMetadata(
    Object? rawId,
    Object? rawIndex,
    Object? rawTotal,
  ) {
    if (rawId is! String) return null;
    final id = rawId.trim();
    if (id.isEmpty || id.length > 128) return null;
    if (rawIndex is! int || rawTotal is! int) return null;
    if (rawIndex < 0 || rawTotal < 1 || rawTotal > 100000) return null;
    if (rawIndex >= rawTotal) return null;
    return (id: id, index: rawIndex, total: rawTotal);
  }

  String? _decodeBatchHeader(String? value) {
    if (value == null || value.isEmpty) return null;
    try {
      return Uri.decodeComponent(value);
    } on FormatException {
      return null;
    }
  }

  List<String>? _parseBatchFiles(Object? value) {
    if (value is! List || value.isEmpty || value.length > 100000) return null;
    final files = <String>[];
    for (final item in value) {
      if (item is! String) return null;
      final cleaned = item.replaceAll(RegExp(r'[\x00-\x1F]'), ' ').trim();
      if (cleaned.isEmpty) return null;
      files.add(
        cleaned.length > 1024 ? '${cleaned.substring(0, 1021)}...' : cleaned,
      );
    }
    return files;
  }

  void _rememberBatchFiles(String batchId, List<String> files) {
    _incomingBatchManifests.remove(batchId);
    _incomingBatchManifests[batchId] = List<String>.unmodifiable(files);
    while (_incomingBatchManifests.length > 64) {
      _incomingBatchManifests.remove(_incomingBatchManifests.keys.first);
    }
  }

  Future<({String name, bool overwrite})> _resolveIncomingFileName({
    required String fileName,
    required int size,
    required String folderLabel,
    required String? senderName,
    required Future<bool> Function(String candidate) exists,
  }) async {
    var candidate = fileName;
    while (await exists(candidate)) {
      final suggested = await _suggestAvailableName(candidate, exists);
      final choice = await onFileConflict(
        IncomingFileConflict(
          fileName: candidate,
          suggestedName: suggested,
          size: size,
          folderLabel: folderLabel,
          senderName: senderName,
        ),
      );
      switch (choice.action) {
        case IncomingFileConflictAction.cancel:
          throw const IncomingFileConflictCancelled();
        case IncomingFileConflictAction.overwrite:
          return (name: candidate, overwrite: true);
        case IncomingFileConflictAction.rename:
          final requested = (choice.fileName ?? '').trim();
          if (requested.isEmpty) continue;
          var sanitized = safeIncomingFileName(requested);
          if (sanitized == candidate) {
            sanitized = await _suggestAvailableName(candidate, exists);
          }
          candidate = sanitized;
      }
    }
    return (name: candidate, overwrite: false);
  }

  Future<String> _suggestAvailableName(
    String fileName,
    Future<bool> Function(String candidate) exists,
  ) async {
    final dot = fileName.lastIndexOf('.');
    final stem = dot > 0 ? fileName.substring(0, dot) : fileName;
    final extension = dot > 0 ? fileName.substring(dot) : '';
    for (var suffix = 1; ; suffix++) {
      final candidate = '$stem ($suffix)$extension';
      if (!await exists(candidate)) return candidate;
    }
  }

  Future<bool> _androidFileExists(
    String treeUri,
    String relativeDirectory,
    String fileName,
  ) async {
    try {
      return await _platformChannel.invokeMethod<bool>('fileExistsInTree', {
            'treeUri': treeUri,
            'relativeDirectory': relativeDirectory,
            'fileName': fileName,
          }) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<File> _createOutputFile(
    String fileName, {
    String? destination,
    String? relativeDirectory,
    bool overwrite = false,
  }) async {
    final defaultPath =
        destination ??
        '${(await getApplicationDocumentsDirectory()).path}'
            '${Platform.pathSeparator}LocalDrop Received';
    final base = Directory(defaultPath);
    await _ensureDirectory(base);
    var directory = base;
    if (relativeDirectory != null && relativeDirectory.isNotEmpty) {
      directory = Directory(
        '${base.path}${Platform.pathSeparator}$relativeDirectory',
      );
      await _ensureDirectory(directory);
    }

    final file = File('${directory.path}${Platform.pathSeparator}$fileName');
    if (overwrite) return file;
    final dot = fileName.lastIndexOf('.');
    final stem = dot > 0 ? fileName.substring(0, dot) : fileName;
    final extension = dot > 0 ? fileName.substring(dot) : '';
    var unique = file;
    for (var suffix = 1; await unique.exists(); suffix++) {
      unique = File(
        '${directory.path}${Platform.pathSeparator}$stem ($suffix)$extension',
      );
    }
    return unique;
  }

  /// Creates [directory] and every missing parent. Some platforms report a
  /// failure when a parent is removed while the receive is starting, so retry
  /// once from the nearest existing ancestor.
  Future<void> _ensureDirectory(Directory directory) async {
    try {
      await directory.create(recursive: true);
    } on FileSystemException {
      final parent = directory.parent;
      if (parent.path != directory.path && !await parent.exists()) {
        await _ensureDirectory(parent);
      }
      await directory.create(recursive: true);
    }
  }

  void _setError(Object error) {
    _lastError = error.toString();
  }

  Future<void> _closeNetworkResources() async {
    _started = false;
    _beaconTimer?.cancel();
    _cleanupTimer?.cancel();
    _healthTimer?.cancel();
    _beaconTimer = null;
    _cleanupTimer = null;
    _healthTimer = null;
    final socket = _discoverySocket;
    _discoverySocket = null;
    socket?.close();
    final server = _server;
    _server = null;
    await server?.close(force: true);
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _serverTimer?.cancel();
    _serverTimer = null;
    await _closeNetworkResources();
    _httpClient.close(force: true);
    _probeClient.close(force: true);
    await _devicesController.close();
  }

  static String _randomHex(int byteCount) {
    final random = Random.secure();
    return List<int>.generate(
      byteCount,
      (_) => random.nextInt(256),
    ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }
}

class _PendingUpload {
  const _PendingUpload({
    required this.fileName,
    required this.relativePath,
    required this.originalSize,
    required this.transferSize,
    required this.compressed,
    required this.senderAddress,
    required this.senderName,
    required this.cancellation,
    required this.expiresAt,
    this.batchId,
    this.batchIndex,
    this.batchTotal,
  });

  final String fileName;
  final String? relativePath;
  final int originalSize;
  final int transferSize;
  final bool compressed;
  final String senderAddress;
  final String? senderName;
  final TransferCancellation cancellation;
  final DateTime expiresAt;
  final String? batchId;
  final int? batchIndex;
  final int? batchTotal;
}

Future<IncomingFileConflictChoice> _autoRenameConflict(
  IncomingFileConflict conflict,
) async => IncomingFileConflictChoice.rename(conflict.suggestedName);
