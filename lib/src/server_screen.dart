import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:tray_manager/tray_manager.dart' as tray;
import 'package:window_manager/window_manager.dart' as window;

import 'server_service.dart';

class ServerScreen extends StatefulWidget {
  const ServerScreen({super.key});

  @override
  State<ServerScreen> createState() => _ServerScreenState();
}

class _ServerScreenState extends State<ServerScreen>
    with tray.TrayListener, window.WindowListener {
  static const MethodChannel _platformChannel = MethodChannel(
    'localdrop/platform',
  );

  final LocalDropServerService _server = LocalDropServerService();
  final TextEditingController _portController = TextEditingController(
    text: '45823',
  );
  final TextEditingController _accessKeyController = TextEditingController();
  final TextEditingController _addressController = TextEditingController();
  bool _isRunning = false;
  bool _relayMode = true;
  bool _allowInternet = false;
  bool _runInTray = false;
  bool _startOnStartup = false;
  bool _isLoading = true;
  String _accessKey = '';
  String? _certificatePath;
  String? _privateKeyPath;
  String? _localAddress;
  String? _error;

  bool get _supportsDesktopOptions => !kIsWeb && Platform.isWindows;

  @override
  void initState() {
    super.initState();
    if (_supportsDesktopOptions) {
      tray.trayManager.addListener(this);
      window.windowManager.addListener(this);
    }
    unawaited(_initialize());
  }

  Future<void> _initialize() async {
    if (_supportsDesktopOptions) {
      await window.windowManager.setIcon(
        'windows/runner/resources/server_icon.ico',
      );
    }
    await _loadSettings();
    await _refreshLocalAddress();
    if (_supportsDesktopOptions) {
      await _syncStartupRegistration();
      if (Platform.executableArguments.contains('--start-in-tray')) {
        await _ensureTray();
      }
      if (_runInTray) {
        await _applyRunInTray(true, persist: false);
      }
    }
  }

  Future<File> _settingsFile() async {
    final support = await getApplicationSupportDirectory();
    final directory = Directory(
      '${support.path}${Platform.pathSeparator}LocalDropServer',
    );
    await directory.create(recursive: true);
    return File('${directory.path}${Platform.pathSeparator}server.json');
  }

  Future<void> _loadSettings() async {
    try {
      final file = await _settingsFile();
      if (await file.exists()) {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is! Map<String, dynamic>) {
          throw const FormatException('Saved server settings are invalid.');
        }
        final port = decoded['port'];
        final relayMode = decoded['relayMode'];
        final allowInternet = decoded['allowInternet'];
        final runInTray = decoded['runInTray'];
        final startOnStartup = decoded['startOnStartup'];
        final accessKey = decoded['accessKey'];
        final certificatePath = decoded['certificatePath'];
        final privateKeyPath = decoded['privateKeyPath'];
        if (port is int && port >= 1 && port <= 65535) {
          _portController.text = '$port';
        }
        _relayMode = relayMode == false ? false : true;
        _allowInternet = allowInternet == true;
        _runInTray = runInTray == true;
        _startOnStartup = startOnStartup == true;
        _accessKey = accessKey is String && accessKey.length >= 32
            ? accessKey
            : _generateKey();
        _certificatePath = certificatePath is String ? certificatePath : null;
        _privateKeyPath = privateKeyPath is String ? privateKeyPath : null;
      } else {
        _accessKey = _generateKey();
      }
      _accessKeyController.text = _accessKey;
      await _saveSettings();
    } on FileSystemException catch (error) {
      _error = 'Could not load server settings: $error';
    } on FormatException catch (error) {
      _error = 'Could not load server settings: $error';
    }
    if (mounted) setState(() => _isLoading = false);
  }

  Future<void> _saveSettings() async {
    try {
      final file = await _settingsFile();
      await file.writeAsString(
        jsonEncode({
          'port': int.tryParse(_portController.text),
          'relayMode': _relayMode,
          'allowInternet': _allowInternet,
          'runInTray': _runInTray,
          'startOnStartup': _startOnStartup,
          'accessKey': _accessKey,
          'certificatePath': _certificatePath,
          'privateKeyPath': _privateKeyPath,
        }),
        flush: true,
      );
    } on FileSystemException catch (error) {
      if (!mounted) return;
      setState(() => _error = 'Could not save server settings: $error');
    }
  }

  Future<void> _toggleServer(bool enabled) async {
    if (enabled) {
      await _startServer();
      return;
    }
    await _server.stop();
    if (!mounted) return;
    setState(() {
      _isRunning = false;
      _error = null;
    });
  }

  Future<void> _startServer() async {
    final port = int.tryParse(_portController.text);
    if (port == null || port < 1 || port > 65535) {
      setState(() => _error = 'Enter a port between 1 and 65535.');
      return;
    }
    try {
      await _server.start(
        port: port,
        relayMode: _relayMode,
        allowInternet: _allowInternet,
        accessKey: _accessKey,
        certificatePath: _certificatePath,
        privateKeyPath: _privateKeyPath,
      );
      await _saveSettings();
      if (!mounted) return;
      setState(() {
        _isRunning = true;
        _error = null;
      });
    } on Exception catch (error) {
      if (!mounted) return;
      setState(() {
        _isRunning = false;
        _error = error.toString();
      });
    }
  }

  Future<void> _restartServerIfRunning() async {
    if (!_isRunning) {
      await _saveSettings();
      return;
    }
    await _server.stop();
    if (mounted) setState(() => _isRunning = false);
    await _startServer();
  }

  Future<void> _setRunInTray(bool enabled) async {
    await _applyRunInTray(enabled, persist: true);
  }

  Future<void> _applyRunInTray(bool enabled, {required bool persist}) async {
    final previous = _runInTray;
    try {
      if (enabled) {
        await _ensureTray();
        await window.windowManager.setPreventClose(true);
      } else {
        await window.windowManager.setPreventClose(false);
        await tray.trayManager.destroy();
      }
      if (!mounted) return;
      setState(() => _runInTray = enabled);
      if (persist) {
        await _saveSettings();
        if (_startOnStartup) await _syncStartupRegistration();
      }
    } on Exception catch (error) {
      if (!mounted) return;
      setState(() {
        _runInTray = previous;
        _error = 'Could not change tray behavior: $error';
      });
      _showMessage('Could not change tray behavior: $error');
    }
  }

  Future<void> _setStartOnStartup(bool enabled) async {
    final previous = _startOnStartup;
    setState(() => _startOnStartup = enabled);
    try {
      await _platformChannel.invokeMethod<void>('configureStartup', {
        'enabled': _startOnStartup,
        'startInTray': _startOnStartup && _runInTray,
        'server': true,
      });
      await _saveSettings();
    } on Exception catch (error) {
      if (!mounted) return;
      setState(() {
        _startOnStartup = previous;
        _error = 'Could not change startup options: $error';
      });
      _showMessage('Could not change startup options: $error');
    }
  }

  Future<void> _syncStartupRegistration() async {
    try {
      await _platformChannel.invokeMethod<void>('configureStartup', {
        'enabled': _startOnStartup,
        'startInTray': _startOnStartup && _runInTray,
        'server': true,
      });
    } on Exception catch (error) {
      if (!mounted) return;
      setState(() {
        _error = 'Could not apply startup options: $error';
      });
      _showMessage('Could not apply startup options: $error');
    }
  }

  Future<void> _ensureTray() async {
    await tray.trayManager.setIcon('windows/runner/resources/server_icon.ico');
    await tray.trayManager.setToolTip('LocalDrop Server');
    await tray.trayManager.setContextMenu(
      tray.Menu(
        items: [
          tray.MenuItem(key: 'open', label: 'Open LocalDrop Server'),
          tray.MenuItem.separator(),
          tray.MenuItem(key: 'exit', label: 'Exit'),
        ],
      ),
    );
  }

  Future<void> _showWindow() async {
    await window.windowManager.show();
    await window.windowManager.focus();
  }

  Future<void> _exitApplication() async {
    await tray.trayManager.destroy();
    await window.windowManager.setPreventClose(false);
    await window.windowManager.destroy();
  }

  @override
  void onWindowClose() {
    if (_runInTray) {
      unawaited(window.windowManager.hide());
    } else {
      unawaited(_exitApplication());
    }
  }

  @override
  void onTrayIconMouseDown() {
    unawaited(_showWindow());
  }

  @override
  void onTrayIconRightMouseDown() {
    unawaited(tray.trayManager.popUpContextMenu());
  }

  @override
  void onTrayMenuItemClick(tray.MenuItem menuItem) {
    switch (menuItem.key) {
      case 'open':
        unawaited(_showWindow());
        return;
      case 'exit':
        unawaited(_exitApplication());
        return;
    }
  }

  Future<void> _refreshLocalAddress() async {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
      includeLinkLocal: false,
    );
    final addresses = interfaces
        .expand((interface) => interface.addresses)
        .where((address) => !address.isLoopback)
        .toList();
    if (!mounted) return;
    setState(() {
      _localAddress = addresses.isEmpty ? null : addresses.first.address;
      _addressController.text = _localAddress ?? 'No network address';
    });
  }

  Future<void> _chooseCertificate() async {
    final selected = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['pem', 'crt', 'cer'],
    );
    final path = selected.isEmpty ? null : selected.single.path;
    if (path == null || !mounted) return;
    setState(() => _certificatePath = path);
    await _restartServerIfRunning();
  }

  Future<void> _choosePrivateKey() async {
    final selected = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['pem', 'key'],
    );
    final path = selected.isEmpty ? null : selected.single.path;
    if (path == null || !mounted) return;
    setState(() => _privateKeyPath = path);
    await _restartServerIfRunning();
  }

  Future<void> _copy(String value, String label) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (mounted) _showMessage('$label copied.');
  }

  Future<void> _regenerateKey() async {
    if (_isRunning) {
      _showMessage('Stop the server before changing its access key.');
      return;
    }
    setState(() => _accessKey = _generateKey());
    _accessKeyController.text = _accessKey;
    await _saveSettings();
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  String _generateKey() {
    final random = Random.secure();
    return List<int>.generate(
      32,
      (_) => random.nextInt(256),
    ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }

  @override
  void dispose() {
    if (_supportsDesktopOptions) {
      tray.trayManager.removeListener(this);
      window.windowManager.removeListener(this);
    }
    _portController.dispose();
    _accessKeyController.dispose();
    _addressController.dispose();
    unawaited(_server.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            _buildHeader(),
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final clients = _buildClientsPanel();
                  final settings = _buildSettingsPanel();
                  return Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 1180),
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(24, 20, 24, 28),
                        child: constraints.maxWidth >= 900
                            ? Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Expanded(flex: 6, child: clients),
                                  const SizedBox(width: 20),
                                  Expanded(flex: 4, child: settings),
                                ],
                              )
                            : Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  clients,
                                  const SizedBox(height: 20),
                                  settings,
                                ],
                              ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader() {
    final color = _isRunning
        ? const Color(0xFFB7E27A)
        : const Color(0xFFADB3B7);
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 18, 24, 16),
      child: Row(
        children: [
          Image.asset(
            'assets/localdrop-server-logo.png',
            width: 40,
            height: 40,
            fit: BoxFit.contain,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              'LocalDrop Server',
              style: Theme.of(context).textTheme.titleLarge,
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              border: Border.all(color: color.withValues(alpha: 0.4)),
              borderRadius: BorderRadius.circular(20),
            ),
            child: Text(
              _isRunning ? 'RUNNING' : 'STOPPED',
              style: TextStyle(
                color: color,
                fontSize: 10,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.5,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildClientsPanel() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Connected devices',
          style: Theme.of(context).textTheme.titleLarge,
        ),
        const SizedBox(height: 14),
        if (!_isRunning)
          const _ServerMessage(
            icon: Icons.power_settings_new,
            message: 'Start the server to accept device connections.',
          )
        else
          StreamBuilder<List<ServerClient>>(
            stream: _server.clients,
            initialData: const [],
            builder: (context, snapshot) {
              final clients = snapshot.data ?? const <ServerClient>[];
              if (clients.isEmpty) {
                return const _ServerMessage(
                  icon: Icons.devices_other_outlined,
                  message: 'No connected devices.',
                );
              }
              return Column(
                children: [
                  for (final client in clients)
                    Card(
                      child: ListTile(
                        leading: const Icon(
                          Icons.devices_other_outlined,
                          color: Color(0xFFB7E27A),
                        ),
                        title: Text(client.name),
                        subtitle: Text('${client.address}:${client.port}'),
                        trailing: const Icon(
                          Icons.circle,
                          size: 9,
                          color: Color(0xFFB7E27A),
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
      ],
    );
  }

  Widget _buildSettingsPanel() {
    final port = _portController.text;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Server', style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 16),
            const Text('IP address'),
            const SizedBox(height: 6),
            TextField(
              readOnly: true,
              controller: _addressController,
              decoration: InputDecoration(
                suffixIcon: IconButton(
                  tooltip: 'Copy IP address',
                  onPressed: _localAddress == null
                      ? null
                      : () => _copy(_localAddress!, 'IP address'),
                  icon: const Icon(Icons.copy_outlined),
                ),
              ),
            ),
            const SizedBox(height: 14),
            const Text('Port'),
            const SizedBox(height: 6),
            TextField(
              controller: _portController,
              enabled: !_isRunning,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                suffixIcon: IconButton(
                  tooltip: 'Copy port',
                  onPressed: port.isEmpty ? null : () => _copy(port, 'Port'),
                  icon: const Icon(Icons.copy_outlined),
                ),
              ),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 10),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: Text(
                _relayMode ? 'Relay file transfers' : 'Discovery only',
              ),
              subtitle: Text(
                _relayMode
                    ? 'Files pass through this server.'
                    : 'Devices transfer directly to each other.',
              ),
              value: _relayMode,
              onChanged: (enabled) async {
                setState(() => _relayMode = enabled);
                _server.setRelayMode(enabled);
                await _saveSettings();
              },
            ),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: const Text('Internet access (TLS)'),
              subtitle: const Text(
                'Requires a trusted certificate and a shared key.',
              ),
              value: _allowInternet,
              onChanged: (enabled) async {
                setState(() => _allowInternet = enabled);
                await _restartServerIfRunning();
              },
            ),
            if (_allowInternet) ...[
              const SizedBox(height: 8),
              OutlinedButton(
                onPressed: _chooseCertificate,
                child: Text(
                  _certificatePath == null
                      ? 'Choose TLS certificate'
                      : 'Certificate: ${_certificatePath!.split(Platform.pathSeparator).last}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(height: 8),
              OutlinedButton(
                onPressed: _choosePrivateKey,
                child: Text(
                  _privateKeyPath == null
                      ? 'Choose TLS private key'
                      : 'Key: ${_privateKeyPath!.split(Platform.pathSeparator).last}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
            const SizedBox(height: 14),
            const Text('Shared access key'),
            const SizedBox(height: 6),
            TextField(
              readOnly: true,
              controller: _accessKeyController,
              decoration: InputDecoration(
                suffixIcon: IconButton(
                  tooltip: 'Copy access key',
                  onPressed: () => _copy(_accessKey, 'Access key'),
                  icon: const Icon(Icons.copy_outlined),
                ),
              ),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: _isRunning ? null : _regenerateKey,
                child: const Text('Regenerate key'),
              ),
            ),
            if (_supportsDesktopOptions) ...[
              const Divider(height: 24),
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                title: const Text('Run in tray'),
                subtitle: const Text(
                  'Keep the server running when the window is closed.',
                ),
                value: _runInTray,
                onChanged: (enabled) async {
                  await _setRunInTray(enabled);
                  if (mounted) setState(() {});
                },
              ),
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                title: const Text('Start on boot'),
                subtitle: const Text('Open LocalDrop Server when you sign in.'),
                value: _startOnStartup,
                onChanged: (enabled) async {
                  await _setStartOnStartup(enabled);
                  if (mounted) setState(() {});
                },
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(_error!, style: const TextStyle(color: Color(0xFFFF8B80))),
            ],
            const SizedBox(height: 10),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: Text(_isRunning ? 'Server running' : 'Start server'),
              value: _isRunning,
              onChanged: _toggleServer,
            ),
          ],
        ),
      ),
    );
  }
}

class _ServerMessage extends StatelessWidget {
  const _ServerMessage({required this.icon, required this.message});

  final IconData icon;
  final String message;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Row(
          children: [
            Icon(icon, color: const Color(0xFFADB3B7)),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                message,
                style: const TextStyle(color: Color(0xFFADB3B7)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
