import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nativeapi/nativeapi.dart' as nativeapi;
import 'package:window_manager/window_manager.dart' as window;

import 'src/app_theme.dart';
import 'src/server_screen.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (!kIsWeb && Platform.isWindows) {
    final current = window.WindowManager.instance.getCurrent();
    current?.title = 'LocalDrop Server';
    final executableDirectory = File(Platform.resolvedExecutable).parent.path;
    final separator = Platform.pathSeparator;
    nativeapi.Application.instance.setIcon(
      '$executableDirectory${separator}data${separator}flutter_assets'
      '${separator}windows/runner/resources/server_icon.ico',
    );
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
