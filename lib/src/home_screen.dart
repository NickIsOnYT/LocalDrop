import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:flutter/services.dart';
import 'package:tray_manager/tray_manager.dart' as tray;
import 'package:window_manager/window_manager.dart' as window;

import 'local_share_service.dart';
import 'nearby_device.dart';
import 'single_instance.dart';
import 'transfer_notifications.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen>
    with tray.TrayListener, window.WindowListener {
  static const MethodChannel _platformChannel = MethodChannel(
    'localdrop/platform',
  );

  final TextEditingController _serverLabelController = TextEditingController();
  final TextEditingController _serverAddressController =
      TextEditingController();
  final TextEditingController _serverPortController = TextEditingController();
  final TextEditingController _serverKeyController = TextEditingController();
  final TextEditingController _deviceNameController = TextEditingController(
    text: _defaultDeviceName,
  );
  final TextEditingController _transferPortController = TextEditingController(
    text: '45821',
  );
  final List<File> _pendingFiles = [];
  late final LocalShareService _service = LocalShareService(
    deviceName: _deviceName,
    onIncomingTransfer: _confirmIncomingTransfer,
    onIncomingProgress: _handleIncomingProgress,
    onIncomingTransferEnded: _handleIncomingTransferEnded,
    onTransferReceived: _showReceivedMessage,
    saveDirectory: () => _saveDirectory,
  );

  NearbyDevice? _selectedDevice;
  String? _saveDirectory;
  String? _serviceError;
  String? _settingsError;
  String? _sendingFile;
  TransferProgress? _transferProgress;
  TransferCancellation? _sendCancellation;
  String? _receivingFile;
  TransferProgress? _receiveProgress;
  TransferCancellation? _receiveCancellation;
  String _deviceName = _defaultDeviceName;
  int _transferPort = 45821;
  bool _isHovering = false;
  bool _unattendedTransfers = false;
  bool _compressBeforeSending = false;
  bool _runInBackground = false;
  bool _startOnStartup = false;
  bool _startInTray = false;
  bool _useServer = false;
  bool _serverUseTls = false;
  List<ServerPreset> _serverPresets = [];
  String? _activeServerPresetId;
  String? _editingServerPresetId;
  StreamSubscription<void>? _activationSubscription;

  static String get _defaultDeviceName {
    if (!kIsWeb && Platform.isWindows && Platform.localHostname.isNotEmpty) {
      return Platform.localHostname;
    }
    return !kIsWeb && Platform.isAndroid ? 'Android device' : 'Computer';
  }

  Future<String> _platformDefaultDeviceName() async {
    if (!kIsWeb && Platform.isAndroid) {
      try {
        final name = await _platformChannel.invokeMethod<String>(
          'getDeviceName',
        );
        if (name != null && name.trim().isNotEmpty) return name.trim();
      } on Object {
        // Fall back to a generic name if the platform call is unavailable.
      }
      return 'Android device';
    }
    return _defaultDeviceName;
  }

  @override
  void initState() {
    super.initState();
    if (!kIsWeb && Platform.isWindows) {
      tray.trayManager.addListener(this);
      window.windowManager.addListener(this);
      _activationSubscription = SingleInstance.activations.listen(
        (_) => unawaited(_showWindow()),
      );
      if (SingleInstance.takePendingActivation()) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(_showWindow());
        });
      }
    }
    unawaited(_initialize());
  }

  Future<void> _initialize() async {
    await _loadSettings();
    // The service can be constructed during the first build, before settings
    // finish loading, so push the saved name in explicitly.
    _service.setDeviceName(_deviceName);
    await _startService();
    _service.configureServer(enabled: _useServer, preset: _activeServerPreset);
    unawaited(TransferNotifications.ensurePermission());
  }

  Future<File> _settingsFile() async {
    final support = await getApplicationSupportDirectory();
    final directory = Directory(
      '${support.path}${Platform.pathSeparator}LocalDrop',
    );
    await directory.create(recursive: true);
    return File('${directory.path}${Platform.pathSeparator}settings.json');
  }

  Future<void> _loadSettings() async {
    try {
      final file = await _settingsFile();
      if (await file.exists()) {
        final settings = jsonDecode(await file.readAsString());
        if (settings is! Map<String, dynamic>) {
          throw const FormatException('The saved settings are invalid.');
        }
        _unattendedTransfers = settings['unattendedTransfers'] == true;
        _compressBeforeSending = settings['compressBeforeSending'] == true;
        _runInBackground = settings['runInBackground'] == true;
        _startOnStartup = settings['startOnStartup'] == true;
        _startInTray = settings['startInTray'] == true;
        final deviceName = settings['deviceName'];
        _deviceName = deviceName is String && deviceName.trim().isNotEmpty
            ? deviceName.trim()
            : await _platformDefaultDeviceName();
        final transferPort = settings['transferPort'];
        _transferPort =
            transferPort is int && transferPort >= 1 && transferPort <= 65535
            ? transferPort
            : 45821;
        final saveDirectory = settings['saveDirectory'];
        _saveDirectory = saveDirectory is String ? saveDirectory : null;
        final presets = settings['serverPresets'];
        if (presets is List) {
          _serverPresets = presets.map(ServerPreset.fromJson).toList();
        } else if (presets != null) {
          throw const FormatException('The saved server presets are invalid.');
        }
        final activePresetId = settings['activeServerPresetId'];
        _activeServerPresetId =
            activePresetId is String &&
                _serverPresets.any((preset) => preset.id == activePresetId)
            ? activePresetId
            : null;
        _useServer =
            settings['useServer'] == true && _activeServerPreset != null;
        _loadServerPresetFields(_activeServerPreset);
      } else {
        _deviceName = await _platformDefaultDeviceName();
      }
    } on FileSystemException catch (error) {
      _settingsError = 'Could not load settings: $error';
    } on FormatException catch (error) {
      _settingsError = 'Could not load settings: $error';
    }
    _deviceNameController.text = _deviceName;
    _transferPortController.text = _transferPort.toString();
    if (mounted) setState(() {});
    if (!kIsWeb && Platform.isWindows) {
      await _syncStartupRegistration();
      if (Platform.executableArguments.contains('--start-in-tray')) {
        await _ensureTray();
      }
    }
    if (_runInBackground) {
      await _applyBackgroundPreference(true, persist: false);
    }
  }

  Future<void> _saveSettings() async {
    try {
      final file = await _settingsFile();
      await file.writeAsString(
        jsonEncode({
          'deviceName': _deviceName,
          'transferPort': _transferPort,
          'unattendedTransfers': _unattendedTransfers,
          'compressBeforeSending': _compressBeforeSending,
          'runInBackground': _runInBackground,
          'startOnStartup': _startOnStartup,
          'startInTray': _startInTray,
          'saveDirectory': _saveDirectory,
          'useServer': _useServer,
          'activeServerPresetId': _activeServerPresetId,
          'serverPresets': _serverPresets
              .map((preset) => preset.toJson())
              .toList(),
        }),
        flush: true,
      );
      if (mounted) setState(() => _settingsError = null);
    } on FileSystemException catch (error) {
      if (!mounted) return;
      setState(() => _settingsError = 'Could not save setting: $error');
      _showMessage('Could not save settings: $error');
    }
  }

  Future<void> _setUnattendedTransfers(bool enabled) async {
    setState(() => _unattendedTransfers = enabled);
    await _saveSettings();
  }

  Future<void> _setCompression(bool enabled) async {
    setState(() => _compressBeforeSending = enabled);
    await _saveSettings();
  }

  Future<void> _applyDeviceName() async {
    final name = _deviceNameController.text.trim();
    if (name.isEmpty) {
      _showMessage('Enter a device name.');
      return;
    }
    if (name == _deviceName) return;
    setState(() => _deviceName = name);
    _deviceNameController.text = name;
    _service.setDeviceName(name);
    await _saveSettings();
    _showMessage('Device name updated to $name.');
  }

  Future<void> _applyTransferPort() async {
    final parsed = int.tryParse(_transferPortController.text.trim());
    if (parsed == null || parsed < 1 || parsed > 65535) {
      _showMessage('Enter a port between 1 and 65535.');
      return;
    }
    if (parsed == _transferPort && _service.isRunning) return;

    setState(() => _transferPort = parsed);
    _transferPortController.text = parsed.toString();
    try {
      await _service.setTransferPort(parsed);
      if (!_service.isRunning) {
        await _startService();
      }
      await _saveSettings();
      final actual = _service.transferPort;
      _showMessage(
        actual == parsed
            ? 'Transfer port set to $actual.'
            : 'Port $parsed is busy; using $actual instead.',
      );
    } on Exception catch (error) {
      if (!mounted) return;
      setState(() => _serviceError = 'Could not use port $parsed: $error');
      _showMessage('Could not change the transfer port: $error');
    }
  }

  ServerPreset? get _activeServerPreset {
    final id = _activeServerPresetId;
    if (id == null) return null;
    for (final preset in _serverPresets) {
      if (preset.id == id) return preset;
    }
    return null;
  }

  void _loadServerPresetFields(ServerPreset? preset) {
    _editingServerPresetId = preset?.id;
    _serverLabelController.text = preset?.label ?? '';
    _serverAddressController.text = preset?.address ?? '';
    _serverPortController.text = preset?.port.toString() ?? '';
    _serverKeyController.text = preset?.accessKey ?? '';
    _serverUseTls = preset?.useTls ?? false;
  }

  Future<void> _setServerEnabled(bool enabled) async {
    if (enabled && _activeServerPreset == null) {
      _showMessage('Save and select a server preset first.');
      return;
    }
    setState(() {
      _useServer = enabled;
      if (!enabled && _selectedDevice?.serverPresetId != null) {
        _selectedDevice = null;
      }
    });
    _service.configureServer(enabled: _useServer, preset: _activeServerPreset);
    await _saveSettings();
  }

  Future<void> _selectServerPreset(ServerPreset preset) async {
    setState(() {
      _activeServerPresetId = preset.id;
      if (_selectedDevice?.serverPresetId != null &&
          _selectedDevice?.serverPresetId != preset.id) {
        _selectedDevice = null;
      }
      _loadServerPresetFields(preset);
    });
    _service.configureServer(enabled: _useServer, preset: _activeServerPreset);
    await _saveSettings();
  }

  void _newServerPreset() {
    setState(() => _loadServerPresetFields(null));
  }

  Future<void> _saveServerPreset() async {
    final label = _serverLabelController.text.trim();
    final address = _serverAddressController.text.trim();
    final port = int.tryParse(_serverPortController.text.trim());
    final accessKey = _serverKeyController.text.trim();
    final uri = address.contains('://')
        ? null
        : Uri.tryParse('http://$address:$port');
    if (label.isEmpty ||
        uri == null ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.path != '/' ||
        uri.hasQuery ||
        uri.hasFragment ||
        port == null ||
        port < 1 ||
        port > 65535 ||
        accessKey.length < 32) {
      _showMessage(
        'Enter a label, valid server address and port, and shared access key.',
      );
      return;
    }

    final id = _editingServerPresetId ?? _newServerPresetId();
    final preset = ServerPreset(
      id: id,
      label: label,
      address: uri.host,
      port: port,
      accessKey: accessKey,
      useTls: _serverUseTls,
    );
    setState(() {
      _serverPresets = [
        for (final item in _serverPresets)
          if (item.id != id) item,
        preset,
      ];
      _editingServerPresetId = id;
      _activeServerPresetId ??= id;
    });
    _service.configureServer(enabled: _useServer, preset: _activeServerPreset);
    await _saveSettings();
  }

  Future<void> _deleteServerPreset(ServerPreset preset) async {
    setState(() {
      _serverPresets.removeWhere((item) => item.id == preset.id);
      if (_activeServerPresetId == preset.id) {
        _activeServerPresetId = null;
        _useServer = false;
        if (_selectedDevice?.serverPresetId != null) {
          _selectedDevice = null;
        }
      }
      if (_editingServerPresetId == preset.id) {
        _loadServerPresetFields(null);
      }
    });
    _service.configureServer(enabled: _useServer, preset: _activeServerPreset);
    await _saveSettings();
  }

  String _newServerPresetId() {
    final random = Random.secure();
    return List<int>.generate(
      16,
      (_) => random.nextInt(256),
    ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }

  Widget _buildServerSettings(StateSetter setDialogState) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: 28),
        Row(
          children: [
            Expanded(
              child: Text(
                'Server presets',
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            TextButton(
              onPressed: () {
                _newServerPreset();
                setDialogState(() {});
              },
              child: const Text('New'),
            ),
          ],
        ),
        SwitchListTile.adaptive(
          contentPadding: EdgeInsets.zero,
          title: const Text('Use server'),
          subtitle: const Text('Local network sharing stays available.'),
          value: _useServer,
          onChanged: (enabled) async {
            await _setServerEnabled(enabled);
            setDialogState(() {});
          },
        ),
        if (_service.serverError != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              'Server connection failed: ${_service.serverError}',
              style: const TextStyle(color: Color(0xFFFF8B80)),
            ),
          ),
        TextField(
          controller: _serverLabelController,
          decoration: const InputDecoration(labelText: 'Label'),
        ),
        TextField(
          controller: _serverAddressController,
          decoration: const InputDecoration(labelText: 'Server IP / host'),
        ),
        TextField(
          controller: _serverPortController,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(labelText: 'Port'),
        ),
        TextField(
          controller: _serverKeyController,
          decoration: const InputDecoration(labelText: 'Shared access key'),
        ),
        SwitchListTile.adaptive(
          contentPadding: EdgeInsets.zero,
          title: const Text('Use TLS'),
          subtitle: const Text('Required for Internet-accessible servers.'),
          value: _serverUseTls,
          onChanged: (enabled) => setDialogState(() => _serverUseTls = enabled),
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton(
            onPressed: () async {
              await _saveServerPreset();
              setDialogState(() {});
            },
            child: const Text('Save preset'),
          ),
        ),
        if (_serverPresets.isNotEmpty) ...[
          const SizedBox(height: 8),
          RadioGroup<String>(
            groupValue: _activeServerPresetId,
            onChanged: (id) {
              ServerPreset? preset;
              for (final item in _serverPresets) {
                if (item.id == id) preset = item;
              }
              if (preset == null) return;
              unawaited(
                _selectServerPreset(preset).then((_) => setDialogState(() {})),
              );
            },
            child: Column(
              children: [
                for (final preset in _serverPresets)
                  Row(
                    children: [
                      Expanded(
                        child: RadioListTile<String>(
                          contentPadding: EdgeInsets.zero,
                          title: Text(preset.label),
                          subtitle: Text('${preset.address}:${preset.port}'),
                          value: preset.id,
                        ),
                      ),
                      IconButton(
                        tooltip: 'Delete preset',
                        onPressed: () async {
                          await _deleteServerPreset(preset);
                          setDialogState(() {});
                        },
                        icon: const Icon(Icons.delete_outline),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Future<void> _setBackground(bool enabled) async {
    await _applyBackgroundPreference(enabled, persist: true);
  }

  Future<void> _setStartupPreference({
    bool? startOnStartup,
    bool? startInTray,
  }) async {
    final previousStartOnStartup = _startOnStartup;
    final previousStartInTray = _startInTray;
    setState(() {
      if (startOnStartup != null) _startOnStartup = startOnStartup;
      if (startInTray != null) _startInTray = startInTray;
    });

    try {
      await _platformChannel.invokeMethod<void>('configureStartup', {
        'enabled': _startOnStartup,
        'startInTray': _startOnStartup && _startInTray,
      });
      await _saveSettings();
    } on Exception catch (error) {
      if (!mounted) return;
      setState(() {
        _startOnStartup = previousStartOnStartup;
        _startInTray = previousStartInTray;
        _settingsError = 'Could not change startup options: $error';
      });
      _showMessage('Could not change startup options: $error');
    }
  }

  Future<void> _syncStartupRegistration() async {
    try {
      await _platformChannel.invokeMethod<void>('configureStartup', {
        'enabled': _startOnStartup,
        'startInTray': _startOnStartup && _startInTray,
      });
    } on Exception catch (error) {
      if (!mounted) return;
      setState(() {
        _settingsError = 'Could not apply startup options: $error';
      });
      _showMessage('Could not apply startup options: $error');
    }
  }

  Future<void> _applyBackgroundPreference(
    bool enabled, {
    required bool persist,
  }) async {
    try {
      if (!kIsWeb && Platform.isWindows) {
        if (enabled) {
          await _ensureTray();
          await window.windowManager.setPreventClose(true);
        } else {
          await window.windowManager.setPreventClose(false);
          await tray.trayManager.destroy();
        }
      } else if (!kIsWeb && Platform.isAndroid) {
        final exempt = await _platformChannel.invokeMethod<bool>(
          'setBackgroundEnabled',
          {'enabled': enabled},
        );
        if (enabled && exempt != true) {
          if (!mounted) return;
          setState(() {
            _runInBackground = false;
            _settingsError = null;
          });
          _showMessage(
            'Allow LocalDrop to use unrestricted battery so it can keep '
            'running in the background without a persistent notification.',
          );
          return;
        }
      }

      if (!mounted) return;
      setState(() => _runInBackground = enabled);
      if (persist) await _saveSettings();
    } on PlatformException catch (error) {
      if (!mounted) return;
      setState(() {
        _runInBackground = false;
        _settingsError = 'Could not change background mode: $error';
      });
      _showMessage('Could not change background mode: ${error.message}');
    } on Exception catch (error) {
      if (!mounted) return;
      setState(() {
        _runInBackground = false;
        _settingsError = 'Could not change background mode: $error';
      });
      _showMessage('Could not change background mode: $error');
    }
  }

  Future<void> _ensureTray() async {
    await tray.trayManager.setIcon('windows/runner/resources/app_icon.ico');
    await tray.trayManager.setToolTip('LocalDrop');
    await tray.trayManager.setContextMenu(
      tray.Menu(
        items: [
          tray.MenuItem(key: 'open', label: 'Open LocalDrop'),
          tray.MenuItem.separator(),
          tray.MenuItem(key: 'exit', label: 'Exit'),
        ],
      ),
    );
  }

  Future<void> _chooseSaveDirectory() async {
    try {
      final String? directory;
      if (!kIsWeb && Platform.isAndroid) {
        directory = await _platformChannel.invokeMethod<String>(
          'pickSaveDirectory',
        );
      } else {
        final selected = await FilePicker.pickDirectory();
        directory = selected?.toFilePath();
      }
      if (directory == null || !mounted) return;
      setState(() => _saveDirectory = directory);
      await _saveSettings();
    } on PlatformException catch (error) {
      _showMessage('Could not choose a save folder: ${error.message}');
    } on FileSystemException catch (error) {
      _showMessage('Could not choose a save folder: $error');
    }
  }

  Future<void> _resetSaveDirectory() async {
    setState(() => _saveDirectory = null);
    await _saveSettings();
  }

  String get _saveDirectoryLabel {
    final path = _saveDirectory;
    if (path == null) return 'LocalDrop Received';
    if (path.startsWith('content://')) return 'Custom folder';
    return path;
  }

  @override
  void onWindowClose() {
    if (_runInBackground) {
      // Keep advertising right away so hidden windows do not look offline
      // while the interval beacon catches up.
      _service.refreshPresence();
      unawaited(window.windowManager.hide());
    } else {
      unawaited(window.windowManager.destroy());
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

  Future<void> _showWindow() async {
    await window.windowManager.show();
    await window.windowManager.focus();
    _service.refreshPresence();
  }

  Future<void> _exitApplication() async {
    await tray.trayManager.destroy();
    await window.windowManager.setPreventClose(false);
    await window.windowManager.destroy();
  }

  Future<void> _startService() async {
    try {
      await _service.start(port: _transferPort);
      _serviceError = null;
    } on SocketException catch (error) {
      _serviceError = error.message;
    } catch (error) {
      _serviceError = error.toString();
    }
    if (mounted) setState(() {});
  }

  Future<void> _retryService() async {
    if (!mounted) return;
    setState(() => _serviceError = null);
    await _startService();
  }

  Future<bool> _confirmIncomingTransfer(IncomingTransfer transfer) async {
    if (!mounted) return false;
    if (_unattendedTransfers) return true;
    return await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (context) => AlertDialog(
            title: const Text('Incoming file'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  transfer.fileName,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                Text(
                  '${_formatBytes(transfer.size)} · '
                  '${transfer.senderName ?? transfer.senderAddress}',
                ),
                const SizedBox(height: 12),
                const Text('Save this file to LocalDrop Received?'),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Decline'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Accept'),
              ),
            ],
          ),
        ) ??
        false;
  }

  void _handleIncomingProgress(IncomingTransferProgress update) {
    if (!mounted) return;
    setState(() {
      _receivingFile = update.fileName;
      _receiveProgress = update.progress;
      _receiveCancellation = update.cancellation;
    });
  }

  void _handleIncomingTransferEnded(String fileName) {
    if (!mounted || _receivingFile != fileName) return;
    setState(() {
      _receivingFile = null;
      _receiveProgress = null;
      _receiveCancellation = null;
    });
  }

  void _cancelReceive() {
    final cancellation = _receiveCancellation;
    if (cancellation == null) return;
    setState(() {
      _receivingFile = null;
      _receiveProgress = null;
      _receiveCancellation = null;
    });
    cancellation.cancel();
    _showMessage('Incoming transfer cancelled.');
  }

  void _cancelSend() {
    final cancellation = _sendCancellation;
    if (cancellation == null) return;
    cancellation.cancel();
  }

  void _showReceivedMessage(ReceivedFile file) {
    if (mounted) {
      setState(() {
        _receivingFile = null;
        _receiveProgress = null;
        _receiveCancellation = null;
      });
    }
    unawaited(
      TransferNotifications.show(
        title: 'File received',
        body: '${file.fileName} was saved.',
        path: file.path,
        folder: file.folder,
      ),
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('Received ${file.fileName}')));
  }

  Future<void> _pickFiles() async {
    final result = await FilePicker.pickFiles();
    if (result.isEmpty || !mounted) return;

    final files = result
        .where((picked) => picked.path != null)
        .map((picked) => File(picked.path!))
        .toList();
    _addFiles(files);
    if (files.length != result.length) {
      _showMessage('One or more selected items could not be opened.');
    }
  }

  void _handleDrop(List<DropItem> items) {
    final files = <File>[];
    for (final item in items.whereType<DropItemFile>()) {
      if (item.path.isNotEmpty) files.add(File(item.path));
    }
    _addFiles(files);
    if (files.isEmpty) _showMessage('Drop files to add them to the send list.');
  }

  void _addFiles(Iterable<File> files) {
    final existing = _pendingFiles.map((file) => file.absolute.path).toSet();
    final added = files
        .where((file) => existing.add(file.absolute.path))
        .toList(growable: false);
    if (added.isEmpty) return;
    setState(() => _pendingFiles.addAll(added));
  }

  Future<void> _sendFiles() async {
    final recipient = _selectedDevice;
    if (recipient == null || _pendingFiles.isEmpty) return;

    var sentCount = 0;
    while (_pendingFiles.isNotEmpty && mounted) {
      final file = _pendingFiles.first;
      final fileName = file.uri.pathSegments.last;
      final cancellation = TransferCancellation();
      setState(() {
        _sendingFile = fileName;
        _sendCancellation = cancellation;
        _transferProgress = const TransferProgress(
          phase: TransferPhase.preparing,
        );
      });
      try {
        await _service.sendFile(
          file,
          recipient,
          compress: _compressBeforeSending,
          cancellation: cancellation,
          onProgress: (progress) {
            if (!mounted) return;
            setState(() => _transferProgress = progress);
          },
        );
      } on TransferCancelledException {
        if (!mounted) return;
        setState(() {
          _sendingFile = null;
          _sendCancellation = null;
          _transferProgress = null;
        });
        _showMessage('Transfer cancelled.');
        break;
      } catch (error) {
        if (mounted) {
          setState(() {
            _sendingFile = null;
            _sendCancellation = null;
            _transferProgress = null;
          });
        }
        _showMessage('Could not send $fileName: $error');
        break;
      }

      sentCount++;
      unawaited(
        TransferNotifications.show(
          title: 'File sent',
          body: '$fileName was sent to ${recipient.name}.',
        ),
      );
      if (!mounted) return;
      setState(() {
        _pendingFiles.remove(file);
        _sendingFile = null;
        _sendCancellation = null;
        _transferProgress = null;
      });
    }

    if (mounted) {
      setState(() {
        _sendingFile = null;
        _sendCancellation = null;
        _transferProgress = null;
      });
      if (sentCount > 0) {
        _showMessage('Sent $sentCount ${sentCount == 1 ? 'file' : 'files'}');
      }
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _showSettings() async {
    final isWindows = !kIsWeb && Platform.isWindows;
    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          constraints: isWindows ? const BoxConstraints(minWidth: 480) : null,
          title: const Text('Settings'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Save received files to'),
                const SizedBox(height: 4),
                Text(
                  _saveDirectoryLabel,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Color(0xFFADB3B7)),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: [
                    OutlinedButton(
                      onPressed: () async {
                        await _chooseSaveDirectory();
                        if (context.mounted) setDialogState(() {});
                      },
                      child: const Text('Change folder'),
                    ),
                    if (_saveDirectory != null)
                      TextButton(
                        onPressed: () async {
                          await _resetSaveDirectory();
                          if (context.mounted) setDialogState(() {});
                        },
                        child: const Text('Reset'),
                      ),
                  ],
                ),
                const SizedBox(height: 18),
                const Text('Device name'),
                const SizedBox(height: 6),
                TextField(
                  controller: _deviceNameController,
                  textInputAction: TextInputAction.done,
                  onSubmitted: (_) async {
                    await _applyDeviceName();
                    if (context.mounted) setDialogState(() {});
                  },
                  decoration: const InputDecoration(
                    helperText: 'Shown to nearby devices.',
                  ),
                ),
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: OutlinedButton(
                    onPressed: () async {
                      await _applyDeviceName();
                      if (context.mounted) setDialogState(() {});
                    },
                    child: const Text('Update name'),
                  ),
                ),
                const SizedBox(height: 18),
                const Text('Transfer port'),
                const SizedBox(height: 6),
                TextField(
                  controller: _transferPortController,
                  keyboardType: TextInputType.number,
                  textInputAction: TextInputAction.done,
                  onSubmitted: (_) async {
                    await _applyTransferPort();
                    if (context.mounted) setDialogState(() {});
                  },
                  decoration: const InputDecoration(
                    helperText:
                        'Default 45821. Another free port is chosen when busy.',
                  ),
                ),
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: OutlinedButton(
                    onPressed: () async {
                      await _applyTransferPort();
                      if (context.mounted) setDialogState(() {});
                    },
                    child: const Text('Update port'),
                  ),
                ),
                const Divider(height: 28),
                SwitchListTile.adaptive(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Unattended transfers'),
                  value: _unattendedTransfers,
                  onChanged: (enabled) async {
                    await _setUnattendedTransfers(enabled);
                    setDialogState(() {});
                  },
                ),
                SwitchListTile.adaptive(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Compress before sending'),
                  value: _compressBeforeSending,
                  onChanged: (enabled) async {
                    await _setCompression(enabled);
                    setDialogState(() {});
                  },
                ),
                if (!kIsWeb && (Platform.isWindows || Platform.isAndroid))
                  SwitchListTile.adaptive(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Run in background'),
                    subtitle: !kIsWeb && Platform.isAndroid
                        ? const Text(
                            'Requests unrestricted battery use instead of a '
                            'persistent notification.',
                          )
                        : null,
                    value: _runInBackground,
                    onChanged: (enabled) async {
                      await _setBackground(enabled);
                      setDialogState(() {});
                    },
                  ),
                if (isWindows) ...[
                  SwitchListTile.adaptive(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Open at startup'),
                    value: _startOnStartup,
                    onChanged: (enabled) async {
                      await _setStartupPreference(startOnStartup: enabled);
                      setDialogState(() {});
                    },
                  ),
                  SwitchListTile.adaptive(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Start in tray'),
                    subtitle: const Text('When opening at startup'),
                    value: _startInTray,
                    onChanged: _startOnStartup
                        ? (enabled) async {
                            await _setStartupPreference(startInTray: enabled);
                            setDialogState(() {});
                          }
                        : null,
                  ),
                ],
                if (!kIsWeb) _buildServerSettings(setDialogState),
                if (_settingsError != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    _settingsError!,
                    style: const TextStyle(color: Color(0xFFFF8B80)),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Done'),
            ),
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    if (!kIsWeb && Platform.isWindows) {
      tray.trayManager.removeListener(this);
      window.windowManager.removeListener(this);
    }
    _activationSubscription?.cancel();
    _serverLabelController.dispose();
    _serverAddressController.dispose();
    _serverPortController.dispose();
    _serverKeyController.dispose();
    _deviceNameController.dispose();
    _transferPortController.dispose();
    unawaited(_service.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            _buildHeader(),
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final isWide = constraints.maxWidth >= 900;
                  final filesPanel = _buildFilesPanel();
                  final devicesPanel = _buildDevicesPanel();
                  return Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 1180),
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(24, 20, 24, 28),
                        child: isWide
                            ? Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Expanded(flex: 6, child: filesPanel),
                                  const SizedBox(width: 20),
                                  Expanded(flex: 4, child: devicesPanel),
                                ],
                              )
                            : Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  filesPanel,
                                  const SizedBox(height: 20),
                                  devicesPanel,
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
    final hasError = _serviceError != null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 18, 24, 16),
      child: Row(
        children: [
          if (!kIsWeb && Platform.isAndroid) ...[
            _StatusPill(isError: hasError),
            const SizedBox(width: 12),
          ] else ...[
            Image.asset(
              'assets/localdrop-logo.png',
              width: 40,
              height: 40,
              fit: BoxFit.contain,
            ),
            const SizedBox(width: 12),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'LocalDrop',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                const SizedBox(height: 2),
                Text(
                  '${_deviceName.isEmpty ? 'This device' : _deviceName} · '
                  'port ${_service.isRunning ? _service.transferPort : _transferPort}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Color(0xFFADB3B7),
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
          if (!kIsWeb && !Platform.isAndroid) ...[
            _StatusPill(isError: hasError),
            const SizedBox(width: 8),
          ],
          IconButton(
            onPressed: _showSettings,
            tooltip: 'Settings',
            icon: const Icon(Icons.settings_outlined),
          ),
        ],
      ),
    );
  }

  Widget _buildFilesPanel() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_receivingFile != null) ...[
          _TransferProgressCard(
            fileName: _receivingFile!,
            progress: _receiveProgress,
            receiving: true,
            onCancel: _cancelReceive,
          ),
          const SizedBox(height: 18),
        ],
        _SectionHeading(title: 'Send files'),
        const SizedBox(height: 14),
        _buildDropArea(),
        if (_pendingFiles.isNotEmpty) ...[
          const SizedBox(height: 16),
          Row(
            children: [
              Text(
                'Ready to send',
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const Spacer(),
              TextButton(
                onPressed: _sendingFile == null
                    ? () => setState(_pendingFiles.clear)
                    : null,
                child: const Text('Clear'),
              ),
            ],
          ),
          Card(
            child: Column(
              children: [
                for (var index = 0; index < _pendingFiles.length; index++) ...[
                  _PendingFileRow(
                    file: _pendingFiles[index],
                    onRemove: _sendingFile == null
                        ? () => setState(() => _pendingFiles.removeAt(index))
                        : null,
                  ),
                  if (index != _pendingFiles.length - 1)
                    const Divider(height: 1, indent: 16, endIndent: 16),
                ],
              ],
            ),
          ),
        ],
        if (_sendingFile != null) ...[
          const SizedBox(height: 16),
          _TransferProgressCard(
            fileName: _sendingFile!,
            progress: _transferProgress,
            onCancel: _cancelSend,
          ),
        ],
        const SizedBox(height: 16),
        SizedBox(
          height: 50,
          child: FilledButton.icon(
            onPressed:
                _selectedDevice != null &&
                    _pendingFiles.isNotEmpty &&
                    _sendingFile == null
                ? _sendFiles
                : null,
            icon: _sendingFile == null
                ? const Icon(Icons.send_rounded, size: 19)
                : const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
            label: Text(
              _sendingFile ??
                  (_selectedDevice == null
                      ? 'Choose a device to continue'
                      : 'Send to ${_selectedDevice!.name}'),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildDropArea() {
    final area = AnimatedContainer(
      duration: const Duration(milliseconds: 120),
      height: 214,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: _isHovering ? const Color(0xFF222C1B) : const Color(0xFF1A1D20),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: _isHovering
              ? const Color(0xFFB7E27A)
              : const Color(0xFF3B4146),
          width: _isHovering ? 1.5 : 1,
        ),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            _isHovering ? Icons.file_download_done : Icons.upload_file_outlined,
            size: 34,
            color: const Color(0xFFB7E27A),
          ),
          const SizedBox(height: 12),
          Text(
            _isHovering ? 'Drop to add files' : 'Drop files here',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 5),
          const Text(
            'Drop or choose files',
            style: TextStyle(color: Color(0xFFADB3B7), fontSize: 13),
          ),
          const SizedBox(height: 14),
          OutlinedButton.icon(
            onPressed: _sendingFile == null ? _pickFiles : null,
            icon: const Icon(Icons.folder_open_outlined, size: 18),
            label: const Text('Choose files'),
          ),
        ],
      ),
    );

    if (!kIsWeb && Platform.isWindows) {
      return DropTarget(
        onDragDone: (details) => _handleDrop(details.files),
        onDragEntered: (_) => setState(() => _isHovering = true),
        onDragExited: (_) => setState(() => _isHovering = false),
        child: area,
      );
    }
    return area;
  }

  Widget _buildDevicesPanel() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionHeading(title: 'Nearby devices'),
        const SizedBox(height: 14),
        if (_serviceError != null)
          _MessageCard(
            icon: Icons.wifi_off_rounded,
            message: 'Could not start local discovery: $_serviceError',
            actionLabel: 'Try again',
            onAction: _retryService,
          ),
        if (_service.serverError != null)
          _MessageCard(
            icon: Icons.cloud_off_outlined,
            message: 'Could not connect to server: ${_service.serverError}',
          ),
        StreamBuilder<List<NearbyDevice>>(
          stream: _service.devices,
          initialData: const [],
          builder: (context, snapshot) {
            final devices = snapshot.data ?? const <NearbyDevice>[];
            if (devices.isEmpty) {
              return const _MessageCard(
                icon: Icons.devices_other_outlined,
                message: 'No devices found.',
              );
            }
            return Column(
              children: [
                for (final device in devices)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: _DeviceTile(
                      device: device,
                      selected: _selectedDevice?.id == device.id,
                      onTap: () => setState(
                        () => _selectedDevice = _selectedDevice?.id == device.id
                            ? null
                            : device,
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
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({required this.isError});

  final bool isError;

  @override
  Widget build(BuildContext context) {
    final color = isError ? const Color(0xFFFF8B80) : const Color(0xFFB7E27A);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        border: Border.all(color: color.withValues(alpha: 0.4)),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.circle, size: 7, color: color),
          const SizedBox(width: 7),
          Text(
            isError ? 'OFFLINE' : 'LOCAL NETWORK',
            style: TextStyle(
              color: color,
              fontSize: 10,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.5,
            ),
          ),
        ],
      ),
    );
  }
}

class _SectionHeading extends StatelessWidget {
  const _SectionHeading({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [Text(title, style: Theme.of(context).textTheme.titleLarge)],
    );
  }
}

class _TransferProgressCard extends StatelessWidget {
  const _TransferProgressCard({
    required this.fileName,
    required this.progress,
    this.receiving = false,
    this.onCancel,
  });

  final String fileName;
  final TransferProgress? progress;
  final bool receiving;
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final current = progress;
    final phase = current?.phase ?? TransferPhase.preparing;
    final fraction = current?.fraction;
    final percent = fraction == null
        ? null
        : fraction >= 1
        ? 100
        : (fraction * 100).floor().clamp(0, 99);
    final status = switch (phase) {
      TransferPhase.preparing =>
        receiving ? 'Preparing to receive…' : 'Preparing…',
      TransferPhase.compressing => 'Compressing…',
      TransferPhase.awaitingApproval => 'Waiting for approval…',
      TransferPhase.sending =>
        percent == null ? 'Sending…' : 'Sending… $percent%',
      TransferPhase.receiving =>
        percent == null ? 'Receiving…' : 'Receiving… $percent%',
    };
    final barValue = percent == null ? null : percent / 100;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF1A1D20),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFF303438)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                receiving
                    ? Icons.downloading_outlined
                    : Icons.upload_file_outlined,
                size: 20,
                color: const Color(0xFFB7E27A),
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      fileName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      status,
                      style: const TextStyle(
                        color: Color(0xFFADB3B7),
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
              if (onCancel != null)
                TextButton(
                  onPressed: onCancel,
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    foregroundColor: const Color(0xFFFF8B80),
                  ),
                  child: const Text('Cancel'),
                ),
            ],
          ),
          const SizedBox(height: 10),
          _TransferProgressBar(value: barValue),
        ],
      ),
    );
  }
}

class _TransferProgressBar extends StatelessWidget {
  const _TransferProgressBar({this.value});

  final double? value;

  @override
  Widget build(BuildContext context) {
    const radius = BorderRadius.all(Radius.circular(4));
    return LayoutBuilder(
      builder: (context, constraints) {
        final fraction = value?.clamp(0.0, 1.0);
        return Container(
          height: 7,
          decoration: const BoxDecoration(
            color: Color(0xFF2A2E32),
            borderRadius: radius,
          ),
          child: fraction == null || fraction <= 0
              ? const SizedBox.shrink()
              : Align(
                  alignment: Alignment.centerLeft,
                  child: Container(
                    width: constraints.maxWidth * fraction,
                    decoration: const BoxDecoration(
                      color: Color(0xFFB7E27A),
                      borderRadius: radius,
                    ),
                  ),
                ),
        );
      },
    );
  }
}

class _PendingFileRow extends StatelessWidget {
  const _PendingFileRow({required this.file, required this.onRemove});

  final File file;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final name = file.uri.pathSegments.last;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      child: Row(
        children: [
          const Icon(
            Icons.insert_drive_file_outlined,
            size: 20,
            color: Color(0xFFB7E27A),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
                const SizedBox(height: 3),
                FutureBuilder<int>(
                  future: file.length(),
                  builder: (context, snapshot) => Text(
                    snapshot.hasData ? _formatBytes(snapshot.data!) : ' ',
                    style: const TextStyle(
                      color: Color(0xFFADB3B7),
                      fontSize: 12,
                    ),
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            onPressed: onRemove,
            tooltip: 'Remove file',
            icon: const Icon(Icons.close, size: 18),
          ),
        ],
      ),
    );
  }
}

class _DeviceTile extends StatelessWidget {
  const _DeviceTile({
    required this.device,
    required this.selected,
    required this.onTap,
  });

  final NearbyDevice device;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final outline = selected
        ? const Color(0xFFB7E27A)
        : const Color(0xFF303438);
    return Material(
      color: selected ? const Color(0xFF20271B) : const Color(0xFF1A1D20),
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: outline),
          ),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: const Color(0xFF272C2F),
                  borderRadius: BorderRadius.circular(11),
                ),
                child: Icon(
                  device.name.toLowerCase().contains('android')
                      ? Icons.phone_android
                      : Icons.computer_outlined,
                  color: const Color(0xFFCED3D0),
                  size: 21,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      device.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      device.serverPresetId == null
                          ? device.address
                          : 'Via server · ${device.address}',
                      style: const TextStyle(
                        color: Color(0xFFADB3B7),
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
              if (selected)
                const Icon(
                  Icons.check_circle,
                  color: Color(0xFFB7E27A),
                  size: 20,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MessageCard extends StatelessWidget {
  const _MessageCard({
    required this.icon,
    required this.message,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final hasAction = actionLabel != null && onAction != null;
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: const Color(0xFF1A1D20),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFF303438)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, size: 20, color: const Color(0xFFADB3B7)),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  message,
                  style: const TextStyle(
                    color: Color(0xFFADB3B7),
                    fontSize: 13,
                    height: 1.5,
                  ),
                ),
              ),
            ],
          ),
          if (hasAction) ...[
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(onPressed: onAction, child: Text(actionLabel!)),
            ),
          ],
        ],
      ),
    );
  }
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}
