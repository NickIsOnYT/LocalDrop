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
  static final Map<int, LocalNotification> _windowsConflictNotifications = {};
  static bool _windowsInitialized = false;
  static bool _appActive = false;
  static int _notificationIdCounter =
      DateTime.now().millisecondsSinceEpoch % 100000;

  /// Whether the app window is currently in front of the user.
  static void setAppActive(bool active) {
    _appActive = active;
  }

  static bool get appActive => _appActive;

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

  /// Shows a notification for a duplicate incoming file with Overwrite,
  /// Rename and Cancel actions. Skips it while the app is in front so the
  /// conflict dialog is the only prompt. Returns whether a notification was
  /// posted.
  static Future<bool> showConflict({
    required int id,
    required String title,
    required String body,
    required String suggestedName,
    VoidCallback? onActivate,
    VoidCallback? onOverwrite,
    VoidCallback? onRename,
    VoidCallback? onCancel,
  }) async {
    if (kIsWeb || _appActive) return false;
    try {
      if (Platform.isWindows) {
        await _initializeWindows();
        final previous = _windowsConflictNotifications.remove(id);
        if (previous != null) {
          try {
            await localNotifier.destroy(previous);
          } on Object {
            // The previous conflict notification may already be gone.
          }
        }
        final notification = LocalNotification(
          title: title,
          body: body,
          actions: [
            LocalNotificationAction(text: 'Overwrite'),
            LocalNotificationAction(text: 'Rename'),
            LocalNotificationAction(text: 'Cancel'),
          ],
        );
        if (onActivate != null) notification.onClick = onActivate;
        notification.onClickAction = (index) {
          switch (index) {
            case 0:
              onOverwrite?.call();
              return;
            case 1:
              onRename?.call();
              return;
            case 2:
              onCancel?.call();
              return;
          }
        };
        _windowsConflictNotifications[id] = notification;
        await notification.show();
        return true;
      }
      if (Platform.isAndroid) {
        final shown = await _channel.invokeMethod<bool>(
          'showConflictNotification',
          {
            'id': id,
            'title': title,
            'body': body,
            'suggestedName': suggestedName,
          },
        );
        return shown ?? false;
      }
    } on Object {
      // Notifications are best-effort and must never break a transfer.
    }
    return false;
  }

  /// Removes a conflict notification shown with [showConflict].
  static Future<void> cancelConflict(int id) async {
    if (kIsWeb) return;
    try {
      if (Platform.isAndroid) {
        await _channel.invokeMethod<void>('cancelNotification', {'id': id});
      } else if (Platform.isWindows) {
        final notification = _windowsConflictNotifications.remove(id);
        if (notification == null) return;
        await localNotifier.destroy(notification);
      }
    } on Object {
      // Notifications are best-effort.
    }
  }
}

Future<void> _revealInExplorer(String path) async {
  try {
    final file = File(path);
    if (await file.exists()) {
      // Pass the switch and path as separate arguments so Dart quotes only the
      // path. Quoting the whole "/select,<path>" argument makes Explorer open
      // Documents whenever the path contains spaces.
      await Process.start('explorer.exe', ['/select,', file.path]);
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
