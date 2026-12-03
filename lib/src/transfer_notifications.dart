import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:local_notifier/local_notifier.dart';

/// Shows best-effort OS notifications for completed file transfers.
class TransferNotifications {
  TransferNotifications._();

  static const MethodChannel _channel = MethodChannel('localdrop/platform');

  static LocalNotification? _lastWindowsNotification;
  static bool _windowsInitialized = false;

  static Future<void> initialize() async {
    if (kIsWeb || !Platform.isWindows) return;
    try {
      await _initializeWindows();
    } on Object {
      // Notifications are optional; never block app startup.
    }
  }

  static Future<void> _initializeWindows() async {
    if (_windowsInitialized) return;
    await localNotifier.setup(appName: 'LocalDrop');
    _windowsInitialized = true;
  }

  static Future<void> ensurePermission() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<bool>('ensureNotificationPermission');
    } on Object {
      // Notifications are optional.
    }
  }

  static Future<void> show({
    required String title,
    required String body,
  }) async {
    if (kIsWeb) return;
    try {
      if (Platform.isWindows) {
        await _initializeWindows();
        final previous = _lastWindowsNotification;
        if (previous != null) {
          try {
            await localNotifier.destroy(previous);
          } on Object {
            // The previous notification may already be gone.
          }
        }
        final notification = LocalNotification(title: title, body: body);
        _lastWindowsNotification = notification;
        await notification.show();
      } else if (Platform.isAndroid) {
        await _channel.invokeMethod<bool>('showNotification', {
          'title': title,
          'body': body,
        });
      }
    } on Object {
      // Notifications are best-effort and must never break a transfer.
    }
  }
}
