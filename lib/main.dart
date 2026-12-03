import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:window_manager/window_manager.dart';

import 'src/app_theme.dart';
import 'src/home_screen.dart';
import 'src/single_instance.dart';
import 'src/transfer_notifications.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (!kIsWeb && Platform.isWindows) {
    await windowManager.ensureInitialized();
    if (!await SingleInstance.acquire()) {
      exit(0);
    }
  }
  await TransferNotifications.initialize();
  runApp(const LocalDropApp());
}

class LocalDropApp extends StatelessWidget {
  const LocalDropApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'LocalDrop',
      debugShowCheckedModeBanner: false,
      theme: localDropTheme(),
      home: const HomeScreen(),
    );
  }
}
