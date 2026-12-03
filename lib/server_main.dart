import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:window_manager/window_manager.dart';

import 'src/app_theme.dart';
import 'src/server_screen.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (!kIsWeb && Platform.isWindows) {
    await windowManager.ensureInitialized();
    await windowManager.setTitle('LocalDrop Server');
    await windowManager.setIcon('windows/runner/resources/server_icon.ico');
  }
  runApp(const LocalDropServerApp());
}

class LocalDropServerApp extends StatelessWidget {
  const LocalDropServerApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'LocalDrop Server',
      debugShowCheckedModeBanner: false,
      theme: localDropTheme(),
      home: const ServerScreen(),
    );
  }
}
