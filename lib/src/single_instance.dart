import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// Keeps LocalDrop to a single running window.
///
/// The first instance listens on a loopback port. A later launch connects to
/// that port, asks the existing instance to show itself, and exits.
class SingleInstance {
  SingleInstance._();

  static const int _port = 45824;
  static final StreamController<void> _activations =
      StreamController<void>.broadcast();
  static ServerSocket? _server;
  static bool _acquired = false;
  static bool _pendingActivation = false;

  /// Returns `false` when another LocalDrop instance is already running.
  static Future<bool> acquire() async {
    if (kIsWeb || !Platform.isWindows) return true;
    if (_acquired) return true;

    try {
      _server = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        _port,
        shared: false,
      );
    } on SocketException {
      await _notifyExisting();
      return false;
    }

    _acquired = true;
    _server!.listen(_handleClient, onError: (_) {});
    return true;
  }

  /// Emits when another launch asks this instance to show its window.
  static Stream<void> get activations => _activations.stream;

  /// Returns and clears an activation that arrived before a listener existed.
  static bool takePendingActivation() {
    final pending = _pendingActivation;
    _pendingActivation = false;
    return pending;
  }

  static void _handleClient(Socket client) {
    final buffer = StringBuffer();
    client.listen(
      (data) => buffer.write(String.fromCharCodes(data)),
      onDone: () {
        client.destroy();
        if (buffer.toString().contains('activate')) _activate();
      },
      onError: (_) => client.destroy(),
      cancelOnError: true,
    );
  }

  static void _activate() {
    if (_activations.hasListener) {
      _activations.add(null);
    } else {
      _pendingActivation = true;
    }
  }

  static Future<void> _notifyExisting() async {
    try {
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        _port,
        timeout: const Duration(seconds: 2),
      );
      socket.write('activate');
      await socket.flush();
      socket.destroy();
    } on Object {
      // The other instance may be shutting down; nothing else to do.
    }
  }
}
