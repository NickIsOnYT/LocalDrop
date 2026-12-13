import 'dart:async';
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
  static bool _appActive = false;
  static int _notificationIdCounter =
      DateTime.now().millisecondsSinceEpoch % 100000;

  /// Whether the app window is currently in front of the user.
  static void setAppActive(bool active) {
    _appActive = active;
  }

  /// Allocates an Android notification ID that can later be cancelled.
  static int newId() => 1000 + (_notificationIdCounter++ % 100000000);

  /// Removes a previously shown Android notification.
  static Future<void> cancel(int id) async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('cancelNotification', {'id': id});
    } on Object {
      // Notifications are optional.
    }
  }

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
    await localNotifier.setup(
      appName: 'LocalDrop',
      // The package default (requireCreate) creates a Start Menu shortcut
      // just to register the AppUserModelID for toast notifications. Register
      // the AUMI without creating or modifying anything in the Start Menu.
      shortcutPolicy: ShortcutPolicy.ignore,
    );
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
    String? path,
    String? folder,
    String? fileName,
    int? id,
    VoidCallback? onActivate,
  }) async {
    if (kIsWeb || _appActive) return;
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
        if (path != null && path.isNotEmpty) {
          notification.onClick = () => unawaited(_revealInExplorer(path));
        } else if (onActivate != null) {
          notification.onClick = onActivate;
        }
        _lastWindowsNotification = notification;
        await notification.show();
      } else if (Platform.isAndroid) {
        await _channel.invokeMethod<bool>('showNotification', {
          'title': title,
          'body': body,
          'id': ?id,
          'path': ?path,
          'folder': ?folder,
          'fileName': ?fileName,
        });
      }
    } on Object {
      // Notifications are best-effort and must never break a transfer.
    }
  }
}

Future<void> _revealInExplorer(String path) async {
  try {
    final file = File(path);
    if (await file.exists()) {
      await Process.start('explorer.exe', ['/select,${file.path}']);
      return;
    }
    final directory = Directory(path);
    if (await directory.exists()) {
      await Process.start('explorer.exe', [directory.path]);
      return;
    }
    final parent = file.parent;
    if (await parent.exists()) {
      await Process.start('explorer.exe', [parent.path]);
    }
  } on Object {
    // Opening the file browser is best-effort.
  }
}
