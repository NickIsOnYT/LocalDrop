import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:nativeapi/nativeapi.dart' as nativeapi;
import 'package:tray_manager/tray_manager.dart' as tray;
import 'package:window_manager/window_manager.dart' as window;

import 'server_service.dart';
import 'transfer_history.dart';
import 'transfer_history_screen.dart';
import 'windows_powershell.dart';

class ServerScreen extends StatefulWidget {
  const ServerScreen({super.key});

  @override
  State<ServerScreen> createState() => _ServerScreenState();
}

class _ServerScreenState extends State<ServerScreen> {
  static const MethodChannel _platformChannel = MethodChannel(
    'localdrop/platform',
  );

  late final LocalDropServerService _server = LocalDropServerService(
    onTransferLogged: _addHistoryEntry,
  );
  final TextEditingController _portController = TextEditingController(
    text: '45823',
  );
  final TextEditingController _accessKeyController = TextEditingController();
  final TextEditingController _addressController = TextEditingController();
  final TextEditingController _serverLabelController = TextEditingController();
  final TextEditingController _historyLimitController = TextEditingController();
  final List<TransferHistoryEntry> _history = [];
  final ValueNotifier<List<TransferHistoryEntry>> _historyNotifier =
      ValueNotifier<List<TransferHistoryEntry>>(const []);
  Future<void> _historySaveQueue = Future<void>.value();
  bool _historySaveQueued = false;
  bool _historyEnabled = true;
  int? _historyLimit;
  bool _isRunning = false;
  bool _relayMode = true;
  bool _allowInternet = false;
  bool _runInTray = false;
  bool _startOnStartup = false;
  bool _isLoading = true;
  bool? _firewallAllowed;
  String _accessKey = '';
  String _serverLabel = '';
  String? _certificatePath;
  String? _privateKeyPath;
  String? _localAddress;
  String? _error;
  window.Window? _window;
  window.ListenerId? _windowListenerId;
  tray.TrayIcon? _trayIcon;
  tray.Image? _trayImage;
  tray.Menu? _trayMenu;
  tray.MenuItem? _trayOpenItem;
  tray.MenuItem? _trayExitItem;
  tray.ListenerId? _trayListenerId;
  tray.ListenerId? _trayOpenListenerId;
  tray.ListenerId? _trayExitListenerId;
  bool _exiting = false;

  bool get _supportsDesktopOptions => !kIsWeb && Platform.isWindows;

  @override
  void initState() {
    super.initState();
    if (_supportsDesktopOptions) {
      _bindWindow();
    }
    unawaited(_initialize());
  }

  Future<void> _initialize() async {
    if (_supportsDesktopOptions) {
      _setWindowIcon();
    }
    await _loadSettings();
    await _loadHistory();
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
        final serverLabel = decoded['serverLabel'];
        _serverLabel = serverLabel is String
            ? serverLabel.trim()
            : Platform.localHostname;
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
        _historyEnabled = historyEnabledFromSettings(decoded);
        _historyLimit = historyLimitFromSettings(decoded);
      } else {
        _accessKey = _generateKey();
        _serverLabel = Platform.localHostname;
      }
      _accessKeyController.text = _accessKey;
      _serverLabelController.text = _serverLabel;
      _historyLimitController.text = _historyLimit?.toString() ?? '';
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
          'serverLabel': _serverLabel,
          'accessKey': _accessKey,
          'certificatePath': _certificatePath,
          'privateKeyPath': _privateKeyPath,
          'historyEnabled': _historyEnabled,
          'historyMaxEntries': _historyLimit,
        }),
        flush: true,
      );
    } on FileSystemException catch (error) {
      if (!mounted) return;
      setState(() => _error = 'Could not save server settings: $error');
    }
  }

  Future<void> _loadHistory() async {
    if (!_historyEnabled) {
      _publishHistory();
      return;
    }
    try {
      final entries = await loadServerTransferHistory();
      final retained = applyHistoryRetention(entries, _historyLimit);
      _history
        ..clear()
        ..addAll(retained);
      _publishHistory();
      if (retained.length != entries.length) _queueHistorySave();
    } on Exception catch (error) {
      if (mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _showMessage('Could not load server history: $error');
        });
      }
    }
  }

  void _publishHistory() {
    if (!mounted) return;
    _historyNotifier.value = List<TransferHistoryEntry>.unmodifiable(_history);
  }

  void _queueHistorySave() {
    if (_historySaveQueued) return;
    _historySaveQueued = true;
    _historySaveQueue = _historySaveQueue.then((_) async {
      _historySaveQueued = false;
      final snapshot = List<TransferHistoryEntry>.unmodifiable(_history);
      try {
        await saveServerTransferHistory(snapshot);
      } catch (error) {
        if (mounted) _showMessage('Could not save server history: $error');
      }
    });
  }

  void _addHistoryEntry(TransferHistoryEntry entry) {
    if (!_historyEnabled) return;
    if (!mounted) return;
    _history.insert(0, entry);
    if (_pruneHistory()) {
      _publishHistory();
      _queueHistorySave();
      return;
    }
    _publishHistory();
    _queueHistorySave();
  }

  bool _pruneHistory() {
    final retained = applyHistoryRetention(_history, _historyLimit);
    if (retained.length == _history.length) return false;
    _history
      ..clear()
      ..addAll(retained);
    return true;
  }

  void _clearHistory() {
    if (_history.isEmpty) return;
    _history.clear();
    _publishHistory();
    _queueHistorySave();
  }

  void _removeHistoryEntry(String id) {
    final removed = _history.length;
    _history.removeWhere((entry) => entry.id == id);
    if (_history.length == removed) return;
    _publishHistory();
    _queueHistorySave();
  }

  Future<void> _setHistoryEnabled(bool enabled) async {
    if (_historyEnabled == enabled) return;
    _historyEnabled = enabled;
    if (!enabled) {
      _history.clear();
      _publishHistory();
      _queueHistorySave();
    }
    await _saveSettings();
  }

  Future<void> _setHistoryLimitFromText(String value) async {
    final trimmed = value.trim();
    int? limit;
    if (trimmed.isNotEmpty) {
      final parsed = int.tryParse(trimmed);
      if (parsed == null || parsed < 1) {
        _showMessage(
          'Enter a whole number of transfers to keep, or leave it empty.',
        );
        _historyLimitController.text = _historyLimit?.toString() ?? '';
        return;
      }
      limit = parsed.clamp(1, maxHistoryEntries);
    }
    _historyLimitController.text = limit?.toString() ?? '';
    if (_historyLimit == limit) return;
    _historyLimit = limit;
    if (_pruneHistory()) {
      _publishHistory();
      _queueHistorySave();
    }
    await _saveSettings();
  }

  Future<void> _showHistory() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (context) => TransferHistoryScreen(
          entries: _historyNotifier,
          onClear: _clearHistory,
          onRemoveEntry: _removeHistoryEntry,
          historyEnabled: _historyEnabled,
          maxEntries: _historyLimit,
        ),
      ),
    );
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
      } else {
        await _disposeTray();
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

  void _setWindowIcon() {
    final executableDirectory = File(Platform.resolvedExecutable).parent.path;
    final separator = Platform.pathSeparator;
    nativeapi.Application.instance.setIcon(
      '$executableDirectory${separator}data${separator}flutter_assets'
      '${separator}windows/runner/resources/server_icon.ico',
    );
  }

  Future<void> _ensureTray() async {
    if (_trayIcon != null) return;
    final image = tray.ImageAsset.fromAsset(
      'windows/runner/resources/server_icon.ico',
    );
    if (image == null) {
      throw ArgumentError.value(
        'windows/runner/resources/server_icon.ico',
        'iconPath',
        'Unable to load tray icon',
      );
    }
    final trayIcon = tray.TrayIcon.create();
    if (trayIcon == null) {
      image.dispose();
      throw StateError('Unable to create the tray icon');
    }
    final openItem = tray.MenuItem.createWithLabelAndType(
      'Open LocalDrop Server',
      tray.MenuItemType.normal,
    );
    final exitItem = tray.MenuItem.createWithLabelAndType(
      'Exit',
      tray.MenuItemType.normal,
    );
    final menu = tray.Menu.create();
    if (openItem == null || exitItem == null || menu == null) {
      openItem?.dispose();
      exitItem?.dispose();
      menu?.dispose();
      trayIcon.dispose();
      image.dispose();
      throw StateError('Unable to create the tray menu');
    }
    final openListenerId = openItem.addListener((event) {
      if (event is tray.MenuItemClickedEvent) unawaited(_showWindow());
    });
    final exitListenerId = exitItem.addListener((event) {
      if (event is tray.MenuItemClickedEvent) {
        unawaited(_exitApplication());
      }
    });
    menu.addItem(openItem);
    menu.addSeparator();
    menu.addItem(exitItem);
    trayIcon
      ..icon = image
      ..setTooltip('LocalDrop Server')
      ..setContextMenu(menu)
      ..setContextMenuTrigger(tray.ContextMenuTrigger.rightClicked)
      ..setVisible(true);
    final trayListenerId = trayIcon.addListener((event) {
      if (event is tray.TrayIconClickedEvent) unawaited(_showWindow());
    });
    _trayImage = image;
    _trayIcon = trayIcon;
    _trayMenu = menu;
    _trayOpenItem = openItem;
    _trayExitItem = exitItem;
    _trayOpenListenerId = openListenerId;
    _trayExitListenerId = exitListenerId;
    _trayListenerId = trayListenerId;
  }

  Future<void> _disposeTray() async {
    final trayIcon = _trayIcon;
    final image = _trayImage;
    final menu = _trayMenu;
    final openItem = _trayOpenItem;
    final exitItem = _trayExitItem;
    final trayListenerId = _trayListenerId;
    final openListenerId = _trayOpenListenerId;
    final exitListenerId = _trayExitListenerId;
    _trayIcon = null;
    _trayImage = null;
    _trayMenu = null;
    _trayOpenItem = null;
    _trayExitItem = null;
    _trayListenerId = null;
    _trayOpenListenerId = null;
    _trayExitListenerId = null;
    if (trayIcon != null) {
      if (trayListenerId != null) trayIcon.removeListener(trayListenerId);
      trayIcon.dispose();
    }
    image?.dispose();
    if (menu != null || openItem != null || exitItem != null) {
      // Exit runs inside the clicked item's callback, so its native item has
      // to outlive that call.
      Timer.run(() {
        if (openItem != null) {
          if (openListenerId != null) {
            openItem.removeListener(openListenerId);
          }
          openItem.dispose();
        }
        if (exitItem != null) {
          if (exitListenerId != null) {
            exitItem.removeListener(exitListenerId);
          }
          exitItem.dispose();
        }
        menu?.dispose();
      });
    }
  }

  void _bindWindow() {
    if (_window != null) return;
    final current = window.WindowManager.instance.getCurrent();
    if (current == null) return;
    _window = current;
    _windowListenerId = current.addListener(_onWindowEvent);
  }

  void _unbindWindow() {
    final current = _window;
    final listenerId = _windowListenerId;
    _window = null;
    _windowListenerId = null;
    if (current != null && listenerId != null) {
      current.removeListener(listenerId);
    }
  }

  window.Window? _currentWindow() {
    _bindWindow();
    return _window;
  }

  void _onWindowEvent(window.WindowEvent event) {
    if (event is window.WindowCloseRequestedEvent) {
      _onWindowCloseRequested(event);
    }
  }

  void _onWindowCloseRequested(window.WindowCloseRequestedEvent event) {
    if (_exiting) return;
    event.request.cancel();
    if (_runInTray) {
      _window?.hide();
    } else {
      unawaited(_exitApplication());
    }
  }

  Future<void> _showWindow() async {
    final current = _currentWindow();
    if (current == null) return;
    if (current.isMinimized) current.restore();
    current.show();
    current.focus();
  }

  Future<void> _exitApplication() async {
    if (_exiting) return;
    _exiting = true;
    await _disposeTray();
    final current = _window;
    if (current == null || !current.close()) {
      nativeapi.Application.instance.quit(0);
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

  Future<void> _saveServerLabel() async {
    final label = _serverLabelController.text.trim();
    setState(() => _serverLabel = label);
    _serverLabelController.text = label;
    await _saveSettings();
    if (mounted) setState(() {});
  }

  Future<void> _runFirewallHelper() async {
    if (kIsWeb || !Platform.isWindows) return;
    File? logFile;
    try {
      final temp = await getTemporaryDirectory();
      final script = File(
        '${temp.path}${Platform.pathSeparator}'
        'localdrop-server-allow-firewall.ps1',
      );
      await script.writeAsString(_serverFirewallScript);
      logFile = File(
        '${temp.path}${Platform.pathSeparator}'
        'localdrop-server-firewall.log',
      );
      try {
        if (await logFile.exists()) await logFile.delete();
      } on FileSystemException {
        // A stale log is harmless; the helper overwrites it.
      }

      final powershell = windowsPowerShellPath();
      String psSingle(String value) => "'${value.replaceAll("'", "''")}'";
      final argumentList = [
        psSingle('-NoProfile'),
        psSingle('-ExecutionPolicy'),
        psSingle('Bypass'),
        psSingle('-File'),
        psSingle('"${script.path}"'),
        psSingle('-ExecutablePath'),
        psSingle('"${Platform.resolvedExecutable}"'),
      ].join(',');
      final command =
          '\$p = Start-Process -FilePath ${psSingle(powershell)} -Verb RunAs '
          '-Wait -PassThru -ArgumentList @($argumentList); '
          r'exit $p.ExitCode';

      final result = await Process.run(powershell, [
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        '-Command',
        command,
      ]);
      if (!mounted) return;
      if (result.exitCode == 0) {
        _showMessage('Windows Firewall now allows LocalDrop Server.');
      } else {
        var detail = '';
        try {
          if (await logFile.exists()) {
            detail = (await logFile.readAsString()).trim();
          }
        } on FileSystemException {
          // Fall back to the launcher's stderr.
        }
        if (detail.isEmpty) detail = '${result.stderr}'.trim();
        _showMessage(
          detail.isEmpty
              ? 'The firewall helper did not finish (exit ${result.exitCode}). '
                    'The elevation prompt may have been cancelled.'
              : 'The firewall helper failed: $detail',
        );
      }
    } on ProcessException catch (error) {
      _showMessage('Could not launch the firewall helper: ${error.message}');
    } on FileSystemException catch (error) {
      _showMessage('Could not prepare the firewall helper: ${error.message}');
    }
  }

  Future<bool> _checkFirewallAllowed() async {
    if (kIsWeb || !Platform.isWindows) {
      _firewallAllowed = false;
      return false;
    }
    try {
      String psSingle(String value) => "'${value.replaceAll("'", "''")}'";
      final command =
          r'''
$exe = __EXE__;
$rules = Get-NetFirewallApplicationFilter -Program $exe -ErrorAction SilentlyContinue |
    ForEach-Object { $_ | Get-NetFirewallRule };
$allowed = @($rules | Where-Object {
    $_.Direction -eq 'Inbound' -and
    $_.Action -eq 'Allow' -and
    $_.Enabled -eq $true -and
    ($_.Profile -match 'Private|Domain|Any')
});
if ($allowed.Count -gt 0) { 'ALLOWED' } else { 'MISSING' }
'''
              .replaceFirst('__EXE__', psSingle(Platform.resolvedExecutable));
      final result = await Process.run(windowsPowerShellPath(), [
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy',
        'Bypass',
        '-Command',
        command,
      ]);
      final allowed =
          result.exitCode == 0 && '${result.stdout}'.contains('ALLOWED');
      _firewallAllowed = allowed;
      return allowed;
    } on Object {
      _firewallAllowed = false;
      return false;
    }
  }

  Future<void> _showSettings() async {
    final isWindows = _supportsDesktopOptions;
    var firewallCheckStarted = false;
    if (isWindows) _firewallAllowed = null;
    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) {
          if (isWindows && !firewallCheckStarted) {
            firewallCheckStarted = true;
            unawaited(() async {
              await _checkFirewallAllowed();
              if (context.mounted) setDialogState(() {});
            }());
          }
          return AlertDialog(
            constraints: isWindows
                ? const BoxConstraints.tightFor(width: 560)
                : const BoxConstraints(maxWidth: 520),
            title: const Text('Settings'),
            content: SizedBox(
              width: double.maxFinite,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Text('Server label'),
                    const SizedBox(height: 6),
                    TextField(
                      controller: _serverLabelController,
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) async {
                        await _saveServerLabel();
                        if (context.mounted) setDialogState(() {});
                      },
                      decoration: const InputDecoration(
                        helperText: 'Shown under the LocalDrop Server title.',
                      ),
                    ),
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: OutlinedButton(
                        onPressed: () async {
                          await _saveServerLabel();
                          if (context.mounted) setDialogState(() {});
                        },
                        child: const Text('Update label'),
                      ),
                    ),
                    if (_supportsDesktopOptions) ...[
                      const Divider(height: 28),
                      SwitchListTile.adaptive(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Run in tray'),
                        subtitle: const Text(
                          'Keep the server running when the window is closed.',
                        ),
                        value: _runInTray,
                        onChanged: (enabled) async {
                          await _setRunInTray(enabled);
                          if (context.mounted) setDialogState(() {});
                        },
                      ),
                      SwitchListTile.adaptive(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Start on boot'),
                        subtitle: const Text(
                          'Open LocalDrop Server when you sign in.',
                        ),
                        value: _startOnStartup,
                        onChanged: (enabled) async {
                          await _setStartOnStartup(enabled);
                          if (context.mounted) setDialogState(() {});
                        },
                      ),
                      const Divider(height: 28),
                      if (_firewallAllowed == true)
                        const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.verified_user_outlined,
                              size: 18,
                              color: Color(0xFFB7E27A),
                            ),
                            SizedBox(width: 6),
                            Text('Windows Firewall allowed'),
                          ],
                        )
                      else
                        Align(
                          alignment: Alignment.centerLeft,
                          child: OutlinedButton(
                            onPressed: _firewallAllowed == null
                                ? null
                                : () async {
                                    await _runFirewallHelper();
                                    await _checkFirewallAllowed();
                                    if (context.mounted) setDialogState(() {});
                                  },
                            child: Text(
                              _firewallAllowed == null
                                  ? 'Checking firewall…'
                                  : 'Allow through firewall',
                            ),
                          ),
                        ),
                    ],
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Done'),
              ),
            ],
          );
        },
      ),
    );
    if (mounted) setState(() {});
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
      _unbindWindow();
      unawaited(_disposeTray());
    }
    _portController.dispose();
    _accessKeyController.dispose();
    _addressController.dispose();
    _serverLabelController.dispose();
    _historyLimitController.dispose();
    _historyNotifier.dispose();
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
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'LocalDrop Server',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                if (_serverLabel.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    _serverLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Color(0xFFADB3B7),
                      fontSize: 12,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (_historyEnabled)
            IconButton(
              onPressed: _showHistory,
              tooltip: 'Transfer history',
              icon: const Icon(Icons.history_rounded),
            ),
          IconButton(
            onPressed: _showSettings,
            tooltip: 'Settings',
            icon: const Icon(Icons.settings_outlined),
          ),
          const SizedBox(width: 4),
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
              readOnly: _isRunning,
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
            const Divider(height: 28),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: const Text('Save transfer history'),
              subtitle: const Text('Record files relayed to and from devices.'),
              value: _historyEnabled,
              onChanged: (enabled) async {
                await _setHistoryEnabled(enabled);
                if (mounted) setState(() {});
              },
            ),
            if (_historyEnabled) ...[
              const SizedBox(height: 8),
              TextField(
                controller: _historyLimitController,
                keyboardType: TextInputType.number,
                textInputAction: TextInputAction.done,
                decoration: const InputDecoration(
                  labelText: 'Keep latest transfers',
                  helperText:
                      'Enter how many transfers to keep, or leave this empty '
                      'to keep them all.',
                ),
                onSubmitted: (value) async {
                  await _setHistoryLimitFromText(value);
                  if (mounted) setState(() {});
                },
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton(
                  onPressed: () async {
                    await _setHistoryLimitFromText(
                      _historyLimitController.text,
                    );
                    if (mounted) setState(() {});
                  },
                  child: const Text('Update limit'),
                ),
              ),
            ],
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

const String _serverFirewallScript = r'''
param([string]$ExecutablePath)

$ErrorActionPreference = 'Stop'
$logPath = Join-Path $env:TEMP 'localdrop-server-firewall.log'

try {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'This helper must run as Administrator.'
    }

    if (-not $ExecutablePath -or -not (Test-Path -LiteralPath $ExecutablePath)) {
        throw "The LocalDrop Server executable could not be found: $ExecutablePath"
    }
    $ExecutablePath = (Resolve-Path -LiteralPath $ExecutablePath).Path
    Write-Host "Allowing LocalDrop Server through Windows Firewall: $ExecutablePath"

    foreach ($rule in @(
        @{ Name = 'LocalDrop Server (TCP)'; Protocol = 'TCP' },
        @{ Name = 'LocalDrop Server (UDP)'; Protocol = 'UDP' }
    )) {
        Get-NetFirewallRule -DisplayName $rule.Name -ErrorAction SilentlyContinue |
            Remove-NetFirewallRule -ErrorAction SilentlyContinue
        New-NetFirewallRule `
            -DisplayName $rule.Name `
            -Direction Inbound `
            -Program $ExecutablePath `
            -Protocol $rule.Protocol `
            -Action Allow `
            -Profile Private, Domain | Out-Null
    }

    Get-NetFirewallApplicationFilter |
        Where-Object { $_.Program -eq $ExecutablePath } |
        ForEach-Object { $_ | Get-NetFirewallRule } |
        Select-Object DisplayName, Enabled, Profile, Direction, Action |
        Format-Table -AutoSize

    Write-Host 'Done. Restart LocalDrop Server, then try the transfer again.'
    'OK' | Set-Content -LiteralPath $logPath
    Start-Sleep -Seconds 3
}
catch {
    ($_ | Out-String) | Set-Content -LiteralPath $logPath
    Write-Host ''
    Write-Host "Firewall helper failed: $($_.Exception.Message)" -ForegroundColor Red
    Start-Sleep -Seconds 5
    throw
}
''';
