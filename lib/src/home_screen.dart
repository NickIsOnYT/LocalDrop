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
import 'package:nativeapi/nativeapi.dart' as nativeapi;
import 'package:tray_manager/tray_manager.dart' as tray;
import 'package:window_manager/window_manager.dart' as window;

import 'local_share_service.dart';
import 'nearby_device.dart';
import 'clipboard_content.dart';
import 'single_instance.dart';
import 'transfer_history.dart';
import 'transfer_history_screen.dart';
import 'transfer_notifications.dart';
import 'windows_powershell.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  static const MethodChannel _platformChannel = MethodChannel(
    'localdrop/platform',
  );
  static const Duration _incomingRequestTimeout = Duration(minutes: 2);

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
  final List<_SendItem> _pendingItems = [];
  final List<TransferHistoryEntry> _history = [];
  final ValueNotifier<List<TransferHistoryEntry>> _historyNotifier =
      ValueNotifier<List<TransferHistoryEntry>>(const []);
  late final LocalShareService _service = LocalShareService(
    deviceName: _deviceName,
    onIncomingTransfer: _confirmIncomingTransfer,
    onIncomingProgress: _handleIncomingProgress,
    onIncomingTransferEnded: _handleIncomingTransferEnded,
    onTransferReceived: _showReceivedMessage,
    onIncomingTransferFailed: _handleIncomingTransferFailed,
    onFileConflict: _confirmFileConflict,
    saveDirectory: () => _saveDirectory,
  );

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
  bool _deviceNameCustomized = false;
  bool _settingsLoaded = false;
  final Completer<void> _settingsReady = Completer<void>();
  int _transferPort = 45821;
  bool _autoTransferPort = true;
  bool? _firewallAllowed;
  bool _isHovering = false;
  bool _unattendedTransfers = false;
  bool _unattendedFavourites = false;
  bool _compressBeforeSending = false;
  DuplicateFileDefaultAction _duplicateFileDefaultAction =
      DuplicateFileDefaultAction.ask;
  final Map<String, _IncomingBatch> _incomingBatches =
      <String, _IncomingBatch>{};
  final ValueNotifier<int> _incomingBatchRevision = ValueNotifier<int>(0);
  String? _receivingBatchId;
  final Map<String, int> _sendCompletedFiles = <String, int>{};
  int _batchIdCounter = 0;
  bool _importingSharedFiles = false;
  bool _sharedFilesImportQueued = false;
  final Set<String> _favouriteDeviceKeys = <String>{};
  bool _clipboardPasteInProgress = false;
  bool _runInBackground = false;
  bool _startOnStartup = false;
  bool _startInTray = false;
  bool _useServer = false;
  bool _serverUseTls = false;
  List<ServerPreset> _serverPresets = [];
  String? _activeServerPresetId;
  String? _editingServerPresetId;
  ServerPresetStatus? _activeServerPresetStatus;
  Timer? _activeServerPresetTimer;
  int _activeServerPresetCheckId = 0;
  bool _historyEnabled = true;
  int? _historyLimit;
  final TextEditingController _historyLimitController = TextEditingController();
  Future<void> _historySaveQueue = Future<void>.value();
  bool _historySaveQueued = false;
  int _historyIdCounter = 0;
  bool _multiSelectEnabled = false;
  final Map<String, NearbyDevice> _selectedDevices = <String, NearbyDevice>{};
  StreamSubscription<List<NearbyDevice>>? _deviceSubscription;
  final Map<String, int> _incomingRequestNotifications = <String, int>{};
  _PendingFileConflict? _pendingFileConflict;
  final GlobalKey<_ServerPresetListState> _serverPresetListKey =
      GlobalKey<_ServerPresetListState>();
  StreamSubscription<void>? _activationSubscription;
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

  bool _isPlaceholderDeviceName(String name) {
    if (!kIsWeb && Platform.isAndroid) return name == 'Android device';
    return false;
  }

  List<NearbyDevice> get _sendTargets =>
      _selectedDevices.values.toList(growable: false);

  NearbyDevice? get _selectedDevice =>
      _selectedDevices.length == 1 ? _selectedDevices.values.first : null;

  void _clearDeviceSelection() {
    _multiSelectEnabled = false;
    _selectedDevices.clear();
  }

  void _handleDeviceListChanged(List<NearbyDevice> devices) {
    if (!mounted || _selectedDevices.isEmpty) return;
    final available = <String>{for (final device in devices) device.id};
    final missing = _selectedDevices.keys
        .where((id) => !available.contains(id))
        .toList(growable: false);
    if (missing.isEmpty) return;
    setState(() {
      for (final id in missing) {
        _selectedDevices.remove(id);
      }
    });
  }

  void _toggleDeviceSelection(NearbyDevice device) {
    setState(() {
      if (!_multiSelectEnabled) {
        if (_selectedDevices.containsKey(device.id)) {
          _selectedDevices.clear();
        } else {
          _selectedDevices
            ..clear()
            ..[device.id] = device;
        }
        return;
      }
      if (_selectedDevices.remove(device.id) == null) {
        _selectedDevices[device.id] = device;
      }
    });
  }

  void _setMultiSelectEnabled(bool enabled) {
    setState(() {
      _multiSelectEnabled = enabled;
      if (!enabled && _selectedDevices.length > 1) {
        final first = _selectedDevices.values.first;
        _selectedDevices
          ..clear()
          ..[first.id] = first;
      }
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _deviceSubscription = _service.devices.listen(_handleDeviceListChanged);
    if (!kIsWeb && Platform.isWindows) {
      _bindWindow();
      _activationSubscription = SingleInstance.activations.listen(
        (_) => unawaited(_showWindow()),
      );
      if (SingleInstance.takePendingActivation()) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(_showWindow());
        });
      }
    }
    if (!kIsWeb && Platform.isAndroid) {
      _platformChannel.setMethodCallHandler(_handlePlatformCall);
      final lifecycle = WidgetsBinding.instance.lifecycleState;
      TransferNotifications.setAppActive(
        lifecycle == null || lifecycle == AppLifecycleState.resumed,
      );
      unawaited(_prepareSharedFileHandling());
    }
    unawaited(_initialize());
  }

  Future<void> _initialize() async {
    await clearClipboardTempFiles();
    try {
      await _loadSettings();
      await _loadHistory();
    } finally {
      _settingsLoaded = true;
      if (!_settingsReady.isCompleted) _settingsReady.complete();
    }
    // The service can be constructed during the first build, before settings
    // finish loading, so push the saved name in explicitly.
    _service.setDeviceName(_deviceName);
    await _startService();
    _service.configureServer(enabled: _useServer, preset: _activeServerPreset);
    _startActiveServerPresetMonitor();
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
        _unattendedFavourites = settings['unattendedFavourites'] == true;
        final favouriteDevices = settings['favouriteDevices'];
        if (favouriteDevices is List) {
          _favouriteDeviceKeys
            ..clear()
            ..addAll(favouriteDevices.whereType<String>());
        }
        _compressBeforeSending = settings['compressBeforeSending'] == true;
        final duplicateAction = settings['duplicateFileDefaultAction'];
        if (duplicateAction is String) {
          _duplicateFileDefaultAction = DuplicateFileDefaultAction.values
              .firstWhere(
                (action) => action.name == duplicateAction,
                orElse: () => DuplicateFileDefaultAction.ask,
              );
        }
        _runInBackground = settings['runInBackground'] == true;
        _startOnStartup = settings['startOnStartup'] == true;
        _startInTray = settings['startInTray'] == true;
        _historyEnabled = historyEnabledFromSettings(settings);
        _historyLimit = historyLimitFromSettings(settings);
        final deviceName = settings['deviceName'];
        final savedName = deviceName is String ? deviceName.trim() : '';
        final hasSavedName =
            savedName.isNotEmpty && !_isPlaceholderDeviceName(savedName);
        if (hasSavedName && settings['deviceNameCustomized'] == true) {
          _deviceName = savedName;
          _deviceNameCustomized = true;
        } else {
          // Always ask the platform for its current name when the user has not
          // chosen one in LocalDrop. This picks up the Android system name and
          // replaces any generic fallback persisted by older builds.
          final platformName = await _platformDefaultDeviceName();
          if (hasSavedName && savedName != platformName) {
            // Preserve a name saved by a version that predates the flag.
            _deviceName = savedName;
            _deviceNameCustomized = true;
          } else {
            _deviceName = platformName;
            _deviceNameCustomized = false;
          }
        }
        final transferPort = settings['transferPort'];
        _transferPort =
            transferPort is int && transferPort >= 1 && transferPort <= 65535
            ? transferPort
            : 45821;
        _autoTransferPort = settings['autoTransferPort'] != false;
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
    _historyLimitController.text = _historyLimit?.toString() ?? '';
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
    if (!_settingsLoaded) {
      await _settingsReady.future;
    }
    try {
      final file = await _settingsFile();
      await file.writeAsString(
        jsonEncode({
          'deviceName': _deviceName,
          'deviceNameCustomized': _deviceNameCustomized,
          'transferPort': _transferPort,
          'autoTransferPort': _autoTransferPort,
          'unattendedTransfers': _unattendedTransfers,
          'unattendedFavourites': _unattendedFavourites,
          'favouriteDevices': _favouriteDeviceKeys.toList()..sort(),
          'compressBeforeSending': _compressBeforeSending,
          'duplicateFileDefaultAction': _duplicateFileDefaultAction.name,
          'runInBackground': _runInBackground,
          'startOnStartup': _startOnStartup,
          'startInTray': _startInTray,
          'historyEnabled': _historyEnabled,
          'historyMaxEntries': _historyLimit,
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

  Future<void> _loadHistory() async {
    if (!_historyEnabled) {
      _history.clear();
      _publishHistory();
      return;
    }
    try {
      final entries = await loadTransferHistory();
      final retained = applyHistoryRetention(entries, _historyLimit);
      _history
        ..clear()
        ..addAll(retained);
      _publishHistory();
      if (retained.length != entries.length) _queueHistorySave();
    } on Exception catch (error) {
      if (mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _showMessage('Could not load transfer history: $error');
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
        await saveTransferHistory(snapshot);
      } catch (error) {
        if (mounted) _showMessage('Could not save transfer history: $error');
      }
    });
  }

  void _addHistoryEntry({
    required TransferDirection direction,
    required String fileName,
    required String peerName,
    required int size,
    TransferHistoryStatus status = TransferHistoryStatus.completed,
  }) {
    if (!_historyEnabled) return;
    if (!mounted) return;
    final timestamp = DateTime.now();
    final entry = TransferHistoryEntry(
      id: '${timestamp.microsecondsSinceEpoch}-${_historyIdCounter++}',
      timestamp: timestamp,
      direction: direction,
      fileName: fileName.trim().isEmpty ? 'Unknown file' : fileName.trim(),
      peerName: peerName.trim().isEmpty ? 'Unknown device' : peerName.trim(),
      size: size,
      status: status,
    );
    _history.insert(0, entry);
    _pruneHistory();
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

  void _pruneHistoryIfNeeded() {
    if (!_pruneHistory()) return;
    _publishHistory();
    _queueHistorySave();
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

  Future<void> _showTransferHistory() async {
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

  Future<void> _setUnattendedTransfers(bool enabled) async {
    setState(() => _unattendedTransfers = enabled);
    await _saveSettings();
  }

  Future<void> _setUnattendedFavourites(bool enabled) async {
    setState(() => _unattendedFavourites = enabled);
    await _saveSettings();
  }

  String _favouriteKeyFor(NearbyDevice device) {
    final name = device.name.trim().toLowerCase();
    final presetId = device.serverPresetId;
    return presetId == null ? 'local:$name' : 'server:$presetId:$name';
  }

  bool _isFavouriteDevice(NearbyDevice device) {
    return _favouriteDeviceKeys.contains(_favouriteKeyFor(device));
  }

  void _toggleFavouriteDevice(NearbyDevice device) {
    final key = _favouriteKeyFor(device);
    setState(() {
      if (!_favouriteDeviceKeys.add(key)) _favouriteDeviceKeys.remove(key);
    });
    unawaited(_saveSettings());
  }

  bool _isFavouriteSender(IncomingTransfer transfer) {
    final name = (transfer.senderName ?? '').trim().toLowerCase();
    if (name.isEmpty) return false;
    for (final key in _favouriteDeviceKeys) {
      final separator = key.indexOf(':');
      var value = separator < 0 ? key : key.substring(separator + 1);
      if (key.startsWith('server:')) {
        final presetSeparator = value.indexOf(':');
        if (presetSeparator >= 0) value = value.substring(presetSeparator + 1);
      }
      if (value == name) return true;
    }
    return false;
  }

  Future<void> _setCompression(bool enabled) async {
    setState(() => _compressBeforeSending = enabled);
    await _saveSettings();
  }

  Future<void> _setDuplicateFileDefaultAction(
    DuplicateFileDefaultAction action,
  ) async {
    if (_duplicateFileDefaultAction == action) return;
    setState(() => _duplicateFileDefaultAction = action);
    await _saveSettings();
  }

  Future<void> _applyDeviceName() async {
    final name = _deviceNameController.text.trim();
    if (name.isEmpty) {
      _showMessage('Enter a device name.');
      return;
    }
    // Always push the name to the service, even when the UI value is already
    // up to date. This keeps discovery in sync after a settings reload.
    _service.setDeviceName(name);
    _deviceNameCustomized = true;
    if (name != _deviceName) {
      setState(() => _deviceName = name);
    }
    _deviceNameController.text = name;
    await _saveSettings();
    _showMessage('Device name updated to $name.');
  }

  Future<void> _applyTransferPort() async {
    final parsed = int.tryParse(_transferPortController.text.trim());
    if (parsed == null || parsed < 1 || parsed > 65535) {
      _showMessage('Enter a port between 1 and 65535.');
      return;
    }
    if (!_autoTransferPort && parsed == _transferPort && _service.isRunning) {
      return;
    }

    setState(() {
      _transferPort = parsed;
      _autoTransferPort = false;
    });
    _transferPortController.text = parsed.toString();
    await _saveSettings();
    try {
      await _service.restart(port: parsed);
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

  Future<void> _setAutoTransferPort(bool enabled) async {
    if (_autoTransferPort == enabled) return;
    setState(() => _autoTransferPort = enabled);
    await _saveSettings();
    await _restartService();
  }

  Future<void> _restartService() async {
    if (!mounted) return;
    setState(() => _serviceError = null);
    try {
      await _service.restart(port: _autoTransferPort ? 0 : _transferPort);
      if (!mounted) return;
      setState(() {});
      _showMessage(
        'Discovery service restarted on port ${_service.transferPort}.',
      );
    } catch (error) {
      if (!mounted) return;
      setState(() => _serviceError = error.toString());
      _showMessage('Could not restart discovery: $error');
    }
  }

  Future<void> _runFirewallHelper() async {
    if (kIsWeb || !Platform.isWindows) return;
    File? logFile;
    try {
      final temp = await getTemporaryDirectory();
      final script = File(
        '${temp.path}${Platform.pathSeparator}localdrop-allow-firewall.ps1',
      );
      await script.writeAsString(_firewallScript);
      logFile = File(
        '${temp.path}${Platform.pathSeparator}localdrop-firewall.log',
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
        _showMessage('Windows Firewall now allows LocalDrop.');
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

  ServerPreset? get _activeServerPreset {
    final id = _activeServerPresetId;
    if (id == null) return null;
    for (final preset in _serverPresets) {
      if (preset.id == id) return preset;
    }
    return null;
  }

  void _startActiveServerPresetMonitor() {
    _activeServerPresetTimer?.cancel();
    _activeServerPresetTimer = Timer.periodic(
      const Duration(seconds: 10),
      (_) => unawaited(_checkActiveServerPreset()),
    );
    unawaited(_checkActiveServerPreset());
  }

  Future<void> _checkActiveServerPreset() async {
    final preset = _activeServerPreset;
    if (preset == null) {
      if (mounted && _activeServerPresetStatus != null) {
        setState(() => _activeServerPresetStatus = null);
      }
      return;
    }
    final checkId = ++_activeServerPresetCheckId;
    final status = await _service.checkServerPreset(preset);
    if (!mounted || checkId != _activeServerPresetCheckId) return;
    if (_activeServerPreset?.id != preset.id) return;
    setState(() => _activeServerPresetStatus = status);
  }

  void _refreshServerStatuses() {
    _serverPresetListKey.currentState?.refreshStatuses();
    unawaited(_checkActiveServerPreset());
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
      if (!enabled &&
          _selectedDevices.values.any((d) => d.serverPresetId != null)) {
        _clearDeviceSelection();
      }
    });
    _service.configureServer(enabled: _useServer, preset: _activeServerPreset);
    await _saveSettings();
  }

  Future<void> _selectServerPreset(ServerPreset preset) async {
    setState(() {
      _activeServerPresetId = preset.id;
      _activeServerPresetStatus = null;
      _selectedDevices.removeWhere(
        (_, device) =>
            device.serverPresetId != null && device.serverPresetId != preset.id,
      );
      _loadServerPresetFields(preset);
    });
    _service.configureServer(enabled: _useServer, preset: _activeServerPreset);
    unawaited(_checkActiveServerPreset());
    await _saveSettings();
  }

  void _newServerPreset() {
    setState(() => _loadServerPresetFields(null));
  }

  Future<void> _saveServerPreset() async {
    final addressInput = parseServerAddressInput(_serverAddressController.text);
    if (addressInput == null) {
      _showMessage('Enter a valid server IP address or hostname.');
      return;
    }
    final typedPort = int.tryParse(_serverPortController.text.trim());
    final port = addressInput.port ?? typedPort;
    if (port == null || port < 1 || port > 65535) {
      _showMessage('Enter a port between 1 and 65535.');
      return;
    }
    final accessKey = _serverKeyController.text.trim();
    if (accessKey.isEmpty) {
      _showMessage('Enter the shared access key.');
      return;
    }
    if (accessKey.length < 32) {
      _showMessage('The shared access key must be at least 32 characters.');
      return;
    }
    var label = _serverLabelController.text.trim();
    if (label.isEmpty) label = addressInput.host;
    final useTls = _serverUseTls || addressInput.useTls;

    final id = _editingServerPresetId ?? _newServerPresetId();
    final preset = ServerPreset(
      id: id,
      label: label,
      address: addressInput.host,
      port: port,
      accessKey: accessKey,
      useTls: useTls,
    );
    setState(() {
      _serverLabelController.text = label;
      _serverAddressController.text = addressInput.host;
      _serverPortController.text = '$port';
      _serverUseTls = useTls;
      _serverPresets = [
        for (final item in _serverPresets)
          if (item.id != id) item,
        preset,
      ];
      _editingServerPresetId = id;
      _activeServerPresetId ??= id;
      if (_activeServerPresetId == id) _activeServerPresetStatus = null;
    });
    _service.configureServer(enabled: _useServer, preset: _activeServerPreset);
    unawaited(_checkActiveServerPreset());
    await _saveSettings();
  }

  Future<void> _deleteServerPreset(ServerPreset preset) async {
    setState(() {
      _serverPresets.removeWhere((item) => item.id == preset.id);
      if (_activeServerPresetId == preset.id) {
        _activeServerPresetId = null;
        _activeServerPresetStatus = null;
        _useServer = false;
        if (_selectedDevices.values.any((d) => d.serverPresetId != null)) {
          _clearDeviceSelection();
        }
      }
      if (_editingServerPresetId == preset.id) {
        _loadServerPresetFields(null);
      }
    });
    _service.configureServer(enabled: _useServer, preset: _activeServerPreset);
    unawaited(_checkActiveServerPreset());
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
            if (_serverPresets.isNotEmpty)
              IconButton(
                tooltip: 'Refresh server statuses',
                onPressed: _refreshServerStatuses,
                icon: const Icon(Icons.refresh),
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
          subtitle: const Text(
            'Local discovery is used automatically if the server is unavailable.',
          ),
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
        if (_service.serverConnected && !_service.serverSupportsFolders)
          const Padding(
            padding: EdgeInsets.only(bottom: 8),
            child: Text(
              'This server does not support folder transfers. '
              'Update LocalDrop Server to the latest version.',
              style: TextStyle(color: Color(0xFFFF8B80)),
            ),
          ),
        TextField(
          controller: _serverLabelController,
          decoration: const InputDecoration(labelText: 'Label'),
        ),
        TextField(
          controller: _serverAddressController,
          decoration: const InputDecoration(
            labelText: 'Server IP / host',
            hintText: '192.168.1.10 or http://192.168.1.10:45823',
          ),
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
          _ServerPresetList(
            key: _serverPresetListKey,
            presets: _serverPresets,
            activePresetId: _activeServerPresetId,
            activeStatus: _activeServerPresetStatus,
            checkPreset: _service.checkServerPreset,
            onSelect: (preset) async {
              await _selectServerPreset(preset);
              setDialogState(() {});
            },
            onDelete: (preset) async {
              await _deleteServerPreset(preset);
              setDialogState(() {});
            },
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
        } else {
          await _disposeTray();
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
    if (_trayIcon != null) return;
    final image = tray.ImageAsset.fromAsset(
      'windows/runner/resources/app_icon.ico',
    );
    if (image == null) {
      throw ArgumentError.value(
        'windows/runner/resources/app_icon.ico',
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
      'Open LocalDrop',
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
      ..setTooltip('LocalDrop')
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
    switch (event) {
      case window.WindowFocusedEvent():
        _markAppActive(true);
        unawaited(_service.ensureDiscovery());
      case window.WindowBlurredEvent():
        _markAppActive(false);
      case window.WindowMinimizedEvent():
        _markAppActive(false);
      case window.WindowRestoredEvent():
        _markAppActive(true);
        unawaited(_service.ensureDiscovery());
      case window.WindowCloseRequestedEvent():
        _onWindowCloseRequested(event);
      default:
        break;
    }
  }

  void _onWindowCloseRequested(window.WindowCloseRequestedEvent event) {
    if (_exiting) return;
    event.request.cancel();
    if (_runInBackground) {
      // Keep advertising right away so hidden windows do not look offline
      // while the interval beacon catches up.
      _service.refreshPresence();
      _markAppActive(false);
      _window?.hide();
    } else {
      unawaited(_exitApplication());
    }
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
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _markAppActive(state == AppLifecycleState.resumed);
    if (state == AppLifecycleState.resumed) {
      unawaited(_service.ensureDiscovery());
      _pruneHistoryIfNeeded();
    }
  }

  Future<void> _showWindow() async {
    final current = _currentWindow();
    if (current == null) return;
    if (current.isMinimized) {
      current.restore();
    }
    current.show();
    current.focus();
    _markAppActive(true);
    unawaited(_service.ensureDiscovery());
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

  Future<void> _startService() async {
    try {
      await _service.start(port: _autoTransferPort ? 0 : _transferPort);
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
    try {
      if (_service.hasServer) {
        // Rebind discovery without tearing down the transfer server, so an
        // in-flight transfer is not interrupted.
        await _service.ensureDiscovery();
      } else {
        await _service.restart(port: _autoTransferPort ? 0 : _transferPort);
      }
      _serviceError = null;
    } on SocketException catch (error) {
      _serviceError = error.message;
    } catch (error) {
      _serviceError = error.toString();
    }
    if (mounted) setState(() {});
  }

  Future<bool> _confirmIncomingTransfer(IncomingTransfer transfer) async {
    if (!mounted) return false;
    if (transfer.batchId != null) {
      _registerIncomingBatch(transfer);
      _incomingBatchRevision.value++;
    }
    if (_unattendedTransfers) return true;
    if (_unattendedFavourites && _isFavouriteSender(transfer)) return true;

    final sender = transfer.senderName ?? transfer.senderAddress;
    final displayName = transfer.relativePath ?? transfer.fileName;
    if (!kIsWeb && Platform.isWindows) {
      // Bring the approval prompt to the front instead of leaving the sender
      // waiting on a minimized or tray-hidden window.
      await _showWindow();
    }
    final notificationKey = displayName;
    int? notificationId;
    if (!kIsWeb && Platform.isAndroid) {
      notificationId = TransferNotifications.newId();
      _incomingRequestNotifications[notificationKey] = notificationId;
    }
    unawaited(
      TransferNotifications.show(
        id: notificationId,
        title: 'Incoming file',
        body:
            '$sender wants to send $displayName. '
            'Open LocalDrop to approve.',
        onActivate: () {
          if (!kIsWeb && Platform.isWindows) unawaited(_showWindow());
        },
      ),
    );

    if (!mounted) return false;
    BuildContext? dialogContext;
    final timeoutTimer = Timer(_incomingRequestTimeout, () {
      final context = dialogContext;
      if (context != null && context.mounted) {
        Navigator.of(context, rootNavigator: true).pop(false);
      }
    });
    var accepted = false;
    try {
      accepted =
          await showDialog<bool>(
            context: context,
            barrierDismissible: false,
            builder: (context) {
              dialogContext = context;
              return AlertDialog(
                title: const Text('Incoming file'),
                content: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      displayName,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 6),
                    Text('From $sender'),
                    const SizedBox(height: 4),
                    Text(_formatBytes(transfer.size)),
                    const SizedBox(height: 12),
                    const Text('Save this item to LocalDrop Received?'),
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
              );
            },
          ) ??
          false;
    } finally {
      timeoutTimer.cancel();
    }
    if (!accepted) _clearIncomingRequestNotification(notificationKey);
    return accepted;
  }

  void _markAppActive(bool active) {
    TransferNotifications.setAppActive(active);
    if (active) {
      _clearPendingFileConflictNotification();
    } else {
      _maybeShowConflictNotification();
    }
  }

  void _maybeShowConflictNotification() {
    final pending = _pendingFileConflict;
    if (pending == null || pending.notificationShown) return;
    if (TransferNotifications.appActive) return;
    pending.notificationShown = true;
    final conflict = pending.conflict;
    final folder = conflict.folderLabel;
    final body =
        '"${conflict.fileName}" already exists'
        '${folder == null ? '' : ' in $folder'}. '
        'Choose Overwrite, Rename, or Cancel.';
    unawaited(
      TransferNotifications.showConflict(
        id: pending.notificationId,
        title: 'File already exists',
        body: body,
        suggestedName: pending.suggestedName,
        onActivate: () {
          if (!kIsWeb && Platform.isWindows) unawaited(_showWindow());
        },
        onOverwrite: () => _resolvePendingFileConflict(
          const IncomingFileConflictChoice.overwrite(),
        ),
        onRename: () => _resolvePendingFileConflict(
          IncomingFileConflictChoice.rename(pending.suggestedName),
        ),
        onCancel: () => _resolvePendingFileConflict(
          const IncomingFileConflictChoice.cancel(),
        ),
      ).then((shown) {
        if (!shown && identical(_pendingFileConflict, pending)) {
          pending.notificationShown = false;
        }
      }),
    );
  }

  void _resolvePendingFileConflict(IncomingFileConflictChoice choice) {
    _pendingFileConflict?.resolve(choice);
  }

  void _clearPendingFileConflictNotification() {
    final pending = _pendingFileConflict;
    if (pending == null || !pending.notificationShown) return;
    pending.notificationShown = false;
    unawaited(TransferNotifications.cancelConflict(pending.notificationId));
  }

  Future<IncomingFileConflictChoice> _confirmFileConflict(
    IncomingFileConflict conflict,
  ) async {
    if (!mounted) return const IncomingFileConflictChoice.cancel();
    switch (_duplicateFileDefaultAction) {
      case DuplicateFileDefaultAction.rename:
        return IncomingFileConflictChoice.rename(conflict.suggestedName);
      case DuplicateFileDefaultAction.overwrite:
        return const IncomingFileConflictChoice.overwrite();
      case DuplicateFileDefaultAction.cancel:
        return const IncomingFileConflictChoice.cancel();
      case DuplicateFileDefaultAction.ask:
        break;
    }
    final controller = TextEditingController(text: conflict.suggestedName);
    final completer = Completer<IncomingFileConflictChoice>();
    final navigator = Navigator.of(context, rootNavigator: true);
    final notificationId = TransferNotifications.newId();
    var dialogSettled = false;
    void resolve(IncomingFileConflictChoice choice) {
      if (!completer.isCompleted) completer.complete(choice);
      if (!dialogSettled) {
        dialogSettled = true;
        try {
          navigator.pop(choice);
        } on Object {
          // The dialog route is already gone.
        }
      }
    }

    final pending = _PendingFileConflict(
      notificationId: notificationId,
      conflict: conflict,
      resolve: resolve,
    );
    _pendingFileConflict = pending;
    try {
      unawaited(
        showDialog<IncomingFileConflictChoice>(
          context: context,
          barrierDismissible: false,
          builder: (context) => AlertDialog(
            title: const Text('File already exists'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '"${conflict.fileName}" already exists'
                  '${conflict.folderLabel == null ? '' : ' in ${conflict.folderLabel}'}.',
                ),
                if (conflict.senderName != null &&
                    conflict.senderName!.trim().isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(
                    'From ${conflict.senderName}',
                    style: const TextStyle(
                      color: Color(0xFFADB3B7),
                      fontSize: 12,
                    ),
                  ),
                ],
                const SizedBox(height: 14),
                const Text('Rename the incoming file to'),
                const SizedBox(height: 6),
                TextField(
                  controller: controller,
                  textInputAction: TextInputAction.done,
                  decoration: const InputDecoration(
                    helperText: 'Overwrite replaces the existing file instead.',
                  ),
                ),
              ],
            ),
            actions: [
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  Flexible(
                    child: TextButton(
                      onPressed: () => Navigator.pop(
                        context,
                        const IncomingFileConflictChoice.cancel(),
                      ),
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                      ),
                      child: const Text(
                        'Cancel',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: OutlinedButton(
                      onPressed: () {
                        final name = controller.text.trim();
                        if (name.isEmpty) return;
                        Navigator.pop(
                          context,
                          IncomingFileConflictChoice.rename(name),
                        );
                      },
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                      ),
                      child: const Text(
                        'Rename',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: FilledButton(
                      onPressed: () => Navigator.pop(
                        context,
                        const IncomingFileConflictChoice.overwrite(),
                      ),
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                      ),
                      child: const Text(
                        'Overwrite',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ).then((choice) {
          dialogSettled = true;
          if (!completer.isCompleted) {
            completer.complete(
              choice ?? const IncomingFileConflictChoice.cancel(),
            );
          }
        }),
      );
      // A paused app may stop producing frames, so post the notification now
      // rather than waiting for a post-frame callback.
      _maybeShowConflictNotification();
      return await completer.future;
    } finally {
      if (identical(_pendingFileConflict, pending)) {
        _pendingFileConflict = null;
      }
      unawaited(TransferNotifications.cancelConflict(notificationId));
      Future<void>.delayed(
        const Duration(milliseconds: 400),
        controller.dispose,
      );
    }
  }

  void _clearIncomingRequestNotification(String key) {
    final id = _incomingRequestNotifications.remove(key);
    if (id != null) unawaited(TransferNotifications.cancel(id));
  }

  _IncomingBatch _registerIncomingBatch(IncomingTransfer transfer) {
    final id = transfer.batchId!;
    final displayName = transfer.relativePath ?? transfer.fileName;
    final total = transfer.batchTotal ?? 1;
    final manifest = transfer.batchFiles;
    var batch = _incomingBatches[id];
    if (batch == null) {
      final files = manifest != null && manifest.isNotEmpty
          ? List<String>.of(manifest)
          : List<String>.filled(total, '');
      if (files.length < total) {
        files.addAll(List<String>.filled(total - files.length, ''));
      }
      batch = _IncomingBatch(
        id: id,
        senderName: transfer.senderName,
        total: max(total, files.length),
        files: files,
      );
      _incomingBatches[id] = batch;
      _pruneIncomingBatches();
    } else {
      batch.senderName ??= transfer.senderName;
      if (manifest != null &&
          (manifest.length >= batch.total ||
              batch.files.every((name) => name.isEmpty))) {
        batch.files = List<String>.of(manifest);
        batch.total = max(batch.total, batch.files.length);
      }
    }
    final index = transfer.batchIndex;
    if (index != null &&
        index >= 0 &&
        index < batch.files.length &&
        batch.files[index].isEmpty) {
      batch.files[index] = displayName;
    }
    return batch;
  }

  void _pruneIncomingBatches() {
    while (_incomingBatches.length > 32) {
      _incomingBatches.remove(_incomingBatches.keys.first);
    }
  }

  int? _nextPendingIncomingIndex(_IncomingBatch batch) {
    for (var index = 0; index < batch.total; index++) {
      if (!batch.completed.contains(index) && !batch.failed.contains(index)) {
        return index;
      }
    }
    return null;
  }

  void _handleIncomingProgress(IncomingTransferProgress update) {
    if (!mounted) return;
    final batchId = update.batchId;
    if (batchId != null) {
      var batch = _incomingBatches[batchId];
      if (batch == null) {
        final total = update.batchTotal ?? 1;
        final files = List<String>.filled(total, '');
        final index = update.batchIndex;
        if (index != null && index >= 0 && index < files.length) {
          files[index] = update.fileName;
        }
        batch = _IncomingBatch(
          id: batchId,
          senderName: null,
          total: total,
          files: files,
        );
        _incomingBatches[batchId] = batch;
        _pruneIncomingBatches();
      } else {
        if (update.batchTotal != null && update.batchTotal! > batch.total) {
          batch.total = update.batchTotal!;
          if (batch.files.length < batch.total) {
            batch.files.addAll(
              List<String>.filled(batch.total - batch.files.length, ''),
            );
          }
        }
        final index = update.batchIndex;
        if (index != null &&
            index >= 0 &&
            index < batch.files.length &&
            batch.files[index].isEmpty) {
          batch.files[index] = update.fileName;
        }
      }
      batch.activeIndex = update.batchIndex;
      batch.activeProgress = update.progress;
      _incomingBatchRevision.value++;
    }
    setState(() {
      _receivingFile = update.fileName;
      _receiveProgress = update.progress;
      _receiveCancellation = update.cancellation;
      _receivingBatchId = batchId;
    });
  }

  void _handleIncomingTransferEnded(String fileName) {
    _clearIncomingRequestNotification(fileName);
    if (!mounted || _receivingFile != fileName) return;
    setState(() {
      _receivingFile = null;
      _receiveProgress = null;
      _receiveCancellation = null;
      _receivingBatchId = null;
    });
  }

  String _incomingBatchReceivedLabel(_IncomingBatch batch) {
    final received = batch.completed.length;
    if (batch.isComplete && batch.failed.isEmpty && received >= batch.total) {
      return 'Received $received files';
    }
    return 'Received $received of ${batch.total} files';
  }

  void _maybeNotifyIncomingBatch(_IncomingBatch batch, ReceivedFile? file) {
    if (batch.notificationShown || batch.total <= 1) return;
    final attempted = batch.completed.length + batch.failed.length;
    if (attempted < batch.total) return;
    batch.notificationShown = true;
    final sender = batch.senderName?.trim();
    final from = sender == null || sender.isEmpty ? '' : ' from $sender';
    final received = batch.completed.length;
    final body = batch.failed.isEmpty && received >= batch.total
        ? '${batch.total} files$from were saved.'
        : '$received of ${batch.total} files$from were saved; '
              '${batch.total - received} skipped.';
    unawaited(
      TransferNotifications.show(
        title: 'Files received',
        body: body,
        path: file?.path,
        folder: file?.folder,
        fileName: file?.fileName,
      ),
    );
  }

  void _handleIncomingTransferFailed(
    String fileName, {
    required int size,
    String? senderName,
    required bool conflict,
    String? batchId,
    int? batchIndex,
  }) {
    if (batchId != null) {
      final batch = _incomingBatches[batchId];
      if (batch != null) {
        batch.senderName ??= senderName;
        final index = batchIndex ?? _nextPendingIncomingIndex(batch);
        if (index != null && !batch.completed.contains(index)) {
          batch.failed.add(index);
        }
        if (batch.activeIndex == index) {
          batch.activeIndex = null;
          batch.activeProgress = null;
        }
        _incomingBatchRevision.value++;
        _maybeNotifyIncomingBatch(batch, null);
        if (batch.total > 1 && batch.isComplete && mounted) {
          final messenger = ScaffoldMessenger.of(context);
          messenger.clearSnackBars();
          messenger.showSnackBar(
            SnackBar(content: Text(_incomingBatchReceivedLabel(batch))),
          );
        }
      }
    }
    final name = senderName?.trim();
    _addHistoryEntry(
      direction: TransferDirection.received,
      fileName: fileName,
      peerName: name == null || name.isEmpty ? 'Unknown device' : name,
      size: size,
      status: conflict
          ? TransferHistoryStatus.conflicted
          : TransferHistoryStatus.cancelled,
    );
  }

  void _cancelReceive() {
    final cancellation = _receiveCancellation;
    if (cancellation == null) return;
    setState(() {
      _receivingFile = null;
      _receiveProgress = null;
      _receiveCancellation = null;
      _receivingBatchId = null;
    });
    cancellation.cancel();
    _showMessage('Incoming transfer cancelled.');
  }

  void _cancelSend() {
    final cancellation = _sendCancellation;
    if (cancellation == null) return;
    cancellation.cancel();
    setState(() {
      _sendingFile = null;
      _sendCancellation = null;
      _transferProgress = null;
    });
    _showMessage('Cancelling transfer…');
  }

  void _showReceivedMessage(ReceivedFile file) {
    _clearIncomingRequestNotification(file.relativePath ?? file.fileName);
    final batchId = file.batchId;
    _IncomingBatch? batch;
    if (batchId != null) {
      batch = _incomingBatches[batchId];
      if (batch == null) {
        final total = file.batchTotal ?? 1;
        batch = _IncomingBatch(
          id: batchId,
          senderName: file.senderName,
          total: total,
          files: List<String>.filled(total, ''),
        );
        _incomingBatches[batchId] = batch;
        _pruneIncomingBatches();
      } else {
        batch.senderName ??= file.senderName;
        if (file.batchTotal != null && file.batchTotal! > batch.total) {
          batch.total = file.batchTotal!;
          if (batch.files.length < batch.total) {
            batch.files.addAll(
              List<String>.filled(batch.total - batch.files.length, ''),
            );
          }
        }
      }
      final index =
          file.batchIndex != null &&
              file.batchIndex! >= 0 &&
              file.batchIndex! < batch.total
          ? file.batchIndex!
          : _nextPendingIncomingIndex(batch);
      if (index != null) {
        batch.completed.add(index);
        batch.received[index] = file;
        if (index < batch.files.length && batch.files[index].isEmpty) {
          batch.files[index] = file.relativePath ?? file.fileName;
        }
        if (batch.activeIndex == index) {
          batch.activeIndex = null;
          batch.activeProgress = null;
        }
      }
      _incomingBatchRevision.value++;
    }
    if (mounted) {
      setState(() {
        _receivingFile = null;
        _receiveProgress = null;
        _receiveCancellation = null;
        _receivingBatchId = null;
      });
    }
    final senderName = file.senderName?.trim();
    _addHistoryEntry(
      direction: TransferDirection.received,
      fileName: file.relativePath ?? file.fileName,
      peerName: senderName == null || senderName.isEmpty
          ? (file.senderAddress ?? 'Unknown device')
          : senderName,
      size: file.size,
    );
    final activeBatch = batch;
    final isMultiFileBatch = activeBatch != null && activeBatch.total > 1;
    if (isMultiFileBatch) {
      _maybeNotifyIncomingBatch(activeBatch, file);
    } else {
      unawaited(
        TransferNotifications.show(
          title: 'File received',
          body: '${file.fileName} was saved.',
          path: file.path,
          folder: file.folder,
          fileName: file.fileName,
        ),
      );
    }
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    if (batchId != null) messenger.clearSnackBars();
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          isMultiFileBatch
              ? _incomingBatchReceivedLabel(activeBatch)
              : 'Received ${file.fileName}',
        ),
      ),
    );
  }

  Future<void> _showIncomingBatchDialog(String batchId) {
    return showDialog<void>(
      context: context,
      builder: (dialogContext) => ValueListenableBuilder<int>(
        valueListenable: _incomingBatchRevision,
        builder: (context, _, _) {
          final batch = _incomingBatches[batchId];
          if (batch == null) {
            return AlertDialog(
              title: const Text('Files'),
              content: const Text('This transfer is no longer active.'),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Close'),
                ),
              ],
            );
          }
          final count = max(batch.total, batch.files.length);
          final sender = batch.senderName?.trim();
          final summary = StringBuffer(
            '${batch.completed.length} of ${batch.total} received',
          );
          if (sender != null && sender.isNotEmpty) {
            summary.write(' from $sender');
          }
          final listHeight = (count * 60.0).clamp(60.0, 360.0);
          return AlertDialog(
            title: Text(
              batch.isComplete ? 'Files received' : 'Files being received',
            ),
            content: SizedBox(
              width: double.maxFinite,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    summary.toString(),
                    style: const TextStyle(
                      color: Color(0xFFADB3B7),
                      fontSize: 12,
                    ),
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    height: listHeight,
                    child: ListView.separated(
                      itemCount: count,
                      separatorBuilder: (context, index) =>
                          const Divider(height: 1),
                      itemBuilder: (context, index) {
                        final done = batch.completed.contains(index);
                        final failed = batch.failed.contains(index);
                        final active =
                            !done && !failed && batch.activeIndex == index;
                        final rawName = index < batch.files.length
                            ? batch.files[index]
                            : '';
                        final received = batch.received[index];
                        final name = rawName.isNotEmpty
                            ? rawName
                            : (received?.relativePath ??
                                  received?.fileName ??
                                  'File ${index + 1}');
                        final Widget leading;
                        if (done) {
                          leading = const Icon(
                            Icons.check_circle_rounded,
                            color: Color(0xFFB7E27A),
                            size: 20,
                          );
                        } else if (failed) {
                          leading = const Icon(
                            Icons.error_outline_rounded,
                            color: Color(0xFFFF8B80),
                            size: 20,
                          );
                        } else if (active) {
                          leading = const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          );
                        } else {
                          leading = const Icon(
                            Icons.radio_button_unchecked_rounded,
                            color: Color(0xFFADB3B7),
                            size: 20,
                          );
                        }
                        final fraction = active
                            ? batch.activeProgress?.fraction
                            : null;
                        final detail = failed
                            ? 'Not received'
                            : active
                            ? (fraction == null
                                  ? 'Receiving…'
                                  : 'Receiving… ${(fraction * 100).floor().clamp(0, 99)}%')
                            : null;
                        return Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: Row(
                            children: [
                              leading,
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      name,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontWeight: active
                                            ? FontWeight.w600
                                            : FontWeight.w400,
                                      ),
                                    ),
                                    if (detail != null) ...[
                                      const SizedBox(height: 2),
                                      Text(
                                        detail,
                                        style: const TextStyle(
                                          color: Color(0xFFADB3B7),
                                          fontSize: 11,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Close'),
              ),
            ],
          );
        },
      ),
    );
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

  Future<void> _pickFolder() async {
    if (!kIsWeb && Platform.isAndroid) {
      try {
        final path = await _platformChannel.invokeMethod<String>(
          'pickSendFolder',
        );
        if (path == null || path.isEmpty || !mounted) return;
        await _addFolder(Directory(path), temporary: true);
      } on MissingPluginException {
        _showMessage('Folder sending is only available on desktop.');
      } on PlatformException catch (error) {
        if (mounted) {
          _showMessage('Could not choose a folder: ${error.message}');
        }
      }
      return;
    }
    final uri = await FilePicker.pickDirectory();
    if (uri == null || !mounted) return;
    if (uri.scheme != 'file') {
      _showMessage('Folder sending is only available on desktop.');
      return;
    }
    await _addFolder(Directory(uri.toFilePath()));
  }

  Future<void> _handleDrop(List<DropItem> items) async {
    final files = <File>[];
    final folders = <Directory>[];
    for (final item in items) {
      if (item.path.isEmpty) continue;
      if (item is DropItemDirectory) {
        folders.add(Directory(item.path));
        continue;
      }
      final type = FileSystemEntity.typeSync(item.path);
      if (type == FileSystemEntityType.directory) {
        folders.add(Directory(item.path));
      } else {
        files.add(File(item.path));
      }
    }
    _addFiles(files);
    for (final folder in folders) {
      await _addFolder(folder);
    }
    if (files.isEmpty && folders.isEmpty) {
      _showMessage('Drop files or folders to add them to the send list.');
    }
  }

  Future<Object?> _handlePlatformCall(MethodCall call) async {
    if (call.method == 'sharedFilesAvailable') {
      await _importSharedFiles();
    } else if (call.method == 'conflictAction') {
      _handleConflictAction(call.arguments);
    }
    return null;
  }

  void _handleConflictAction(Object? arguments) {
    if (arguments is! Map) return;
    final id = arguments['id'];
    final action = arguments['action'];
    final pending = _pendingFileConflict;
    if (pending == null || id != pending.notificationId) return;
    switch (action) {
      case 'overwrite':
        pending.resolve(const IncomingFileConflictChoice.overwrite());
      case 'rename':
        pending.resolve(
          IncomingFileConflictChoice.rename(pending.suggestedName),
        );
      case 'cancel':
        pending.resolve(const IncomingFileConflictChoice.cancel());
    }
  }

  Future<void> _prepareSharedFileHandling() async {
    try {
      await _platformChannel.invokeMethod<void>('shareReady');
    } on MissingPluginException {
      return;
    } on PlatformException {
      // Files shared during a cold start are still drained below.
    }
    await _importSharedFiles();
  }

  Future<void> _importSharedFiles() async {
    if (kIsWeb || !Platform.isAndroid) return;
    if (_importingSharedFiles) {
      _sharedFilesImportQueued = true;
      return;
    }
    _importingSharedFiles = true;
    var sawPaths = false;
    var available = false;
    try {
      while (true) {
        if (!mounted) return;
        Map<String, Object?>? payload;
        try {
          payload = await _platformChannel.invokeMapMethod<String, Object?>(
            'getSharedFiles',
          );
        } on MissingPluginException {
          return;
        } on PlatformException catch (error) {
          if (mounted) {
            _showMessage('Could not add shared files: ${error.message}');
          }
          return;
        }
        final values = payload?['files'];
        final paths = values is List
            ? values
                  .whereType<String>()
                  .where((path) => path.trim().isNotEmpty)
                  .toList(growable: false)
            : const <String>[];
        if (paths.isEmpty) break;
        sawPaths = true;
        final temporary = payload?['temporary'] != false;
        final batch = await _classifySharedPaths(paths);
        if (!mounted) return;
        if (batch.files.isNotEmpty) {
          available = true;
          _addFiles(batch.files, temporary: temporary);
        }
        for (final folder in batch.folders) {
          available = true;
          await _addFolder(folder, temporary: temporary);
        }
      }
    } finally {
      _importingSharedFiles = false;
    }
    if (_sharedFilesImportQueued) {
      _sharedFilesImportQueued = false;
      unawaited(_importSharedFiles());
    }
    if (sawPaths && !available && mounted) {
      _showMessage('The shared items are no longer available.');
    }
  }

  Future<({List<File> files, List<Directory> folders})> _classifySharedPaths(
    List<String> paths,
  ) async {
    final files = <File>[];
    final folders = <Directory>[];
    for (final path in paths) {
      final type = await FileSystemEntity.type(path);
      if (type == FileSystemEntityType.directory) {
        folders.add(Directory(path));
      } else if (type == FileSystemEntityType.file) {
        files.add(File(path));
      }
    }
    return (files: files, folders: folders);
  }

  void _addFiles(Iterable<File> files, {bool temporary = false}) {
    final existing = _pendingItems.map((item) => item.path).toSet();
    final added = <_SendItem>[];
    for (final file in files) {
      if (existing.add(file.absolute.path)) {
        added.add(_SendItem.file(file, temporary: temporary));
      }
    }
    if (added.isEmpty) return;
    setState(() => _pendingItems.addAll(added));
  }

  Future<void> _addFolder(Directory folder, {bool temporary = false}) async {
    final files = <File>[];
    try {
      await for (final entity in folder.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is File) files.add(entity);
      }
    } on FileSystemException catch (error) {
      _showMessage('Could not read ${folder.path}: ${error.message}');
      return;
    }
    if (!mounted) return;
    if (files.isEmpty) {
      _showMessage('${_baseName(folder.absolute.path)} is empty.');
      return;
    }
    files.sort((a, b) => a.path.toLowerCase().compareTo(b.path.toLowerCase()));
    final existing = _pendingItems.map((item) => item.path).toSet();
    if (!existing.add(folder.absolute.path)) return;
    setState(() {
      _pendingItems.add(_SendItem.folder(folder, files, temporary: temporary));
    });
  }

  Future<void> _pasteFromClipboard() async {
    if (_sendingFile != null || _clipboardPasteInProgress) return;
    setState(() => _clipboardPasteInProgress = true);
    try {
      final payload = await readClipboard();
      if (!mounted) return;
      if (payload == null) {
        _showMessage(
          'The clipboard does not contain text, images, files, or folders.',
        );
        return;
      }

      switch (payload) {
        case ClipboardText(:final text):
          final file = await writeClipboardText(text);
          if (!mounted) return;
          _addFiles([file], temporary: true);
        case ClipboardImage image:
          final file = await writeClipboardImage(image);
          if (!mounted) return;
          _addFiles([file], temporary: true);
        case ClipboardFiles(:final paths, :final temporary):
          var available = false;
          for (final path in paths) {
            final type = await FileSystemEntity.type(path);
            if (type == FileSystemEntityType.directory) {
              available = true;
              await _addFolder(Directory(path), temporary: temporary);
            } else if (type == FileSystemEntityType.file) {
              available = true;
              _addFiles([File(path)], temporary: temporary);
            }
          }
          if (!available) {
            _showMessage('The clipboard items are no longer available.');
          }
      }
    } on FileSystemException catch (error) {
      if (mounted) _showMessage('Could not paste: ${error.message}');
    } on PlatformException catch (error) {
      if (mounted) {
        _showMessage('Could not read the clipboard: ${error.message}');
      }
    } finally {
      if (mounted) setState(() => _clipboardPasteInProgress = false);
    }
  }

  Future<void> _deleteTemporaryItem(_SendItem item) async {
    if (!item.temporary) return;
    try {
      if (item.isFolder) {
        final folder = item.folder!;
        if (await folder.exists()) await folder.delete(recursive: true);
      } else {
        final file = item.file!;
        if (await file.exists()) await file.delete();
      }
    } on FileSystemException {
      // Temporary clipboard files are cleaned up at the next launch.
    }
  }

  void _clearPendingItems() {
    final removed = List<_SendItem>.of(_pendingItems);
    setState(() {
      _pendingItems.clear();
      _sendCompletedFiles.clear();
    });
    for (final item in removed) {
      unawaited(_deleteTemporaryItem(item));
    }
  }

  void _removePendingItem(int index) {
    final item = _pendingItems[index];
    setState(() {
      _pendingItems.removeAt(index);
      _sendCompletedFiles.remove(item.path);
    });
    unawaited(_deleteTemporaryItem(item));
  }

  Future<void> _sendFiles() async {
    final recipients = _sendTargets;
    final items = List<_SendItem>.of(_pendingItems);
    if (recipients.isEmpty || items.isEmpty) return;

    for (final recipient in recipients) {
      if (items.any((item) => item.isFolder) &&
          !recipient.supportsFeature('folders')) {
        _showMessage(
          '${recipient.name} is using an older version of LocalDrop and '
          'cannot receive folder transfers. Update LocalDrop on that device'
          '${recipient.isRelay ? ' and LocalDrop Server' : ''} to the latest '
          'version.',
        );
        return;
      }
    }
    final compressionUnsupported = recipients
        .where((recipient) => !recipient.supportsFeature('compression'))
        .toList();
    if (_compressBeforeSending && compressionUnsupported.isNotEmpty) {
      _showMessage(
        '${compressionUnsupported.map((device) => device.name).join(', ')} '
        '${compressionUnsupported.length == 1 ? 'does' : 'do'} not support '
        'compression. Those files will be sent without it.',
      );
    }

    final outgoing =
        <({File file, String name, String? relativePath, _SendItem item})>[];
    for (final item in items) {
      if (item.isFolder) {
        for (final file in item.folderFiles!) {
          outgoing.add((
            file: file,
            name: _folderRelativePath(item.folder!, file),
            relativePath: _folderRelativePath(item.folder!, file),
            item: item,
          ));
        }
      } else {
        outgoing.add((
          file: item.file!,
          name: item.name,
          relativePath: null,
          item: item,
        ));
      }
    }

    final batchId = outgoing.length > 1 ? _newBatchId() : null;
    final batchFiles = outgoing
        .map((entry) => entry.relativePath ?? entry.name)
        .toList(growable: false);
    final deliveredRecipients = List<int>.filled(outgoing.length, 0);
    if (mounted) {
      setState(_sendCompletedFiles.clear);
    }

    try {
      for (final recipient in recipients) {
        if (batchId != null) {
          await _service.announceTransferBatch(
            recipient,
            batchId: batchId,
            files: batchFiles,
          );
          if (!mounted) return;
        }
        for (var index = 0; index < outgoing.length; index++) {
          final entry = outgoing[index];
          if (!mounted) return;
          final outcome = await _sendOneFile(
            entry.file,
            recipient,
            relativePath: entry.relativePath,
            batchId: batchId,
            batchIndex: batchId == null ? null : index,
            batchTotal: batchId == null ? null : outgoing.length,
            batchFiles: batchFiles,
          );
          if (outcome != _SendOutcome.sent) {
            await _logUnfinishedSend(outcome, entry, recipient);
            _reportSendOutcome(outcome);
            return;
          }
          _addHistoryEntry(
            direction: TransferDirection.sent,
            fileName: entry.name,
            peerName: recipient.name,
            size: await _historyFileSize(entry.file),
          );
          deliveredRecipients[index]++;
          if (deliveredRecipients[index] >= recipients.length && mounted) {
            final itemPath = entry.item.path;
            setState(() {
              _sendCompletedFiles[itemPath] =
                  (_sendCompletedFiles[itemPath] ?? 0) + 1;
            });
          }
        }
      }
    } finally {
      // Keep the transfer dock visible across the whole batch; only clear it
      // once every file has been sent (or the batch stopped early).
      if (mounted) {
        setState(() {
          _sendingFile = null;
          _sendCancellation = null;
          _transferProgress = null;
        });
      }
    }

    if (!mounted) return;
    setState(() {
      _pendingItems.removeWhere(items.contains);
      _sendCompletedFiles.clear();
    });
    for (final item in items) {
      unawaited(_deleteTemporaryItem(item));
    }
    final targetLabel = recipients.length == 1
        ? recipients.first.name
        : '${recipients.length} devices';
    unawaited(
      TransferNotifications.show(
        title: items.length == 1 ? 'File sent' : 'Files sent',
        body:
            '${items.length} ${items.length == 1 ? 'item' : 'items'} sent to '
            '$targetLabel.',
      ),
    );
    final itemCount = items.length;
    final noun = items.every((item) => !item.isFolder)
        ? (itemCount == 1 ? 'file' : 'files')
        : (itemCount == 1 ? 'item' : 'items');
    _showMessage(
      'Sent $itemCount $noun'
      '${recipients.length > 1 ? ' to ${recipients.length} devices' : ''}',
    );
  }

  String _newBatchId() {
    final counter = (_batchIdCounter++).toRadixString(36);
    return '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}-$counter';
  }

  Future<_SendOutcome> _sendOneFile(
    File file,
    NearbyDevice recipient, {
    String? relativePath,
    String? batchId,
    int? batchIndex,
    int? batchTotal,
    List<String>? batchFiles,
  }) async {
    final fileName = file.uri.pathSegments.last;
    final cancellation = TransferCancellation();
    setState(() {
      _sendingFile = relativePath ?? fileName;
      _sendCancellation = cancellation;
      _transferProgress = const TransferProgress(
        phase: TransferPhase.preparing,
      );
    });
    try {
      await _service.sendFile(
        file,
        recipient,
        relativePath: relativePath,
        compress: _compressBeforeSending,
        cancellation: cancellation,
        onProgress: (progress) {
          if (!mounted) return;
          setState(() => _transferProgress = progress);
        },
        batchId: batchId,
        batchIndex: batchIndex,
        batchTotal: batchTotal,
        batchFiles: batchFiles,
      );
      return _SendOutcome.sent;
    } on TransferCancelledException {
      return _SendOutcome.cancelled;
    } on RecipientCancelledTransfer catch (error) {
      if (error.conflict && mounted) {
        _showMessage('Could not send $fileName: $error');
      }
      return error.conflict ? _SendOutcome.conflicted : _SendOutcome.cancelled;
    } catch (error) {
      if (mounted) _showMessage('Could not send $fileName: $error');
      return _SendOutcome.failed;
    }
  }

  void _reportSendOutcome(_SendOutcome outcome) {
    if (outcome == _SendOutcome.cancelled && mounted) {
      _showMessage('Transfer cancelled.');
    }
  }

  Future<void> _logUnfinishedSend(
    _SendOutcome outcome,
    ({File file, String name, String? relativePath, _SendItem item}) entry,
    NearbyDevice recipient,
  ) async {
    if (outcome != _SendOutcome.cancelled &&
        outcome != _SendOutcome.conflicted) {
      return;
    }
    _addHistoryEntry(
      direction: TransferDirection.sent,
      fileName: entry.name,
      peerName: recipient.name,
      size: await _historyFileSize(entry.file),
      status: outcome == _SendOutcome.conflicted
          ? TransferHistoryStatus.conflicted
          : TransferHistoryStatus.cancelled,
    );
  }

  String _folderRelativePath(Directory folder, File file) {
    final base = folder.absolute.path;
    final prefix = base.endsWith(Platform.pathSeparator)
        ? base
        : '$base${Platform.pathSeparator}';
    final filePath = file.absolute.path;
    final relative = filePath.startsWith(prefix)
        ? filePath.substring(prefix.length)
        : file.uri.pathSegments.last;
    return '${_baseName(folder.absolute.path)}/${relative.replaceAll('\\', '/')}';
  }

  Future<int> _historyFileSize(File file) async {
    try {
      return await file.length();
    } on FileSystemException {
      return 0;
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _showSettings() async {
    final isWindows = !kIsWeb && Platform.isWindows;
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
                ? const BoxConstraints.tightFor(width: 620)
                : const BoxConstraints(maxWidth: 560),
            title: const Text('Settings'),
            content: SizedBox(
              width: double.maxFinite,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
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
                      enabled: !_autoTransferPort,
                      keyboardType: TextInputType.number,
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) async {
                        await _applyTransferPort();
                        if (context.mounted) setDialogState(() {});
                      },
                      decoration: const InputDecoration(
                        helperText:
                            'Used when automatic port selection is off. '
                            'Another free port is chosen if it is busy.',
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        OutlinedButton(
                          onPressed: () async {
                            await _applyTransferPort();
                            if (context.mounted) setDialogState(() {});
                          },
                          child: const Text('Update port'),
                        ),
                        OutlinedButton(
                          onPressed: () async {
                            await _restartService();
                            if (context.mounted) setDialogState(() {});
                          },
                          child: const Text('Restart discovery'),
                        ),
                        if (isWindows)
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
                            OutlinedButton(
                              onPressed: _firewallAllowed == null
                                  ? null
                                  : () async {
                                      await _runFirewallHelper();
                                      await _checkFirewallAllowed();
                                      if (context.mounted) {
                                        setDialogState(() {});
                                      }
                                    },
                              child: Text(
                                _firewallAllowed == null
                                    ? 'Checking firewall…'
                                    : 'Allow through firewall',
                              ),
                            ),
                      ],
                    ),
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Choose a free port automatically'),
                      subtitle: Text(
                        _service.isRunning
                            ? 'Currently using port ${_service.transferPort}.'
                            : 'The discovery service is stopped.',
                      ),
                      value: _autoTransferPort,
                      onChanged: (enabled) async {
                        await _setAutoTransferPort(enabled);
                        if (context.mounted) setDialogState(() {});
                      },
                    ),
                    const Divider(height: 28),
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Unattended transfers for favourites'),
                      subtitle: const Text(
                        'Automatically accept transfers from favourited devices.',
                      ),
                      value: _unattendedFavourites,
                      onChanged: _unattendedTransfers
                          ? null
                          : (enabled) async {
                              await _setUnattendedFavourites(enabled);
                              setDialogState(() {});
                            },
                    ),
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Unattended transfers for all devices'),
                      subtitle: const Text(
                        'Automatically accept every incoming transfer.',
                      ),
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
                    const SizedBox(height: 14),
                    const Text('When a received file already exists'),
                    const SizedBox(height: 2),
                    RadioGroup<DuplicateFileDefaultAction>(
                      groupValue: _duplicateFileDefaultAction,
                      onChanged: (action) async {
                        if (action == null) return;
                        await _setDuplicateFileDefaultAction(action);
                        if (context.mounted) setDialogState(() {});
                      },
                      child: const Column(
                        children: [
                          RadioListTile<DuplicateFileDefaultAction>(
                            contentPadding: EdgeInsets.zero,
                            dense: true,
                            title: Text('Ask each time'),
                            value: DuplicateFileDefaultAction.ask,
                          ),
                          RadioListTile<DuplicateFileDefaultAction>(
                            contentPadding: EdgeInsets.zero,
                            dense: true,
                            title: Text('Rename automatically'),
                            subtitle: Text('Keep both files.'),
                            value: DuplicateFileDefaultAction.rename,
                          ),
                          RadioListTile<DuplicateFileDefaultAction>(
                            contentPadding: EdgeInsets.zero,
                            dense: true,
                            title: Text('Overwrite automatically'),
                            subtitle: Text('Replace the existing file.'),
                            value: DuplicateFileDefaultAction.overwrite,
                          ),
                          RadioListTile<DuplicateFileDefaultAction>(
                            contentPadding: EdgeInsets.zero,
                            dense: true,
                            title: Text('Cancel automatically'),
                            subtitle: Text(
                              'Do not receive files that already exist.',
                            ),
                            value: DuplicateFileDefaultAction.cancel,
                          ),
                        ],
                      ),
                    ),
                    const Divider(height: 28),
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Save transfer history'),
                      subtitle: const Text(
                        'Record files sent and received on this device.',
                      ),
                      value: _historyEnabled,
                      onChanged: (enabled) async {
                        await _setHistoryEnabled(enabled);
                        if (context.mounted) setDialogState(() {});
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
                              'Enter how many transfers to keep, or leave this '
                              'empty to keep them all.',
                        ),
                        onSubmitted: (value) async {
                          await _setHistoryLimitFromText(value);
                          if (context.mounted) setDialogState(() {});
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
                            if (context.mounted) setDialogState(() {});
                          },
                          child: const Text('Update limit'),
                        ),
                      ),
                    ],
                    const Divider(height: 28),
                    if (!kIsWeb && (Platform.isWindows || Platform.isAndroid))
                      SwitchListTile.adaptive(
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          !kIsWeb && Platform.isAndroid
                              ? 'Run in background'
                              : 'Run in tray',
                        ),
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
                                await _setStartupPreference(
                                  startInTray: enabled,
                                );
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

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _deviceSubscription?.cancel();
    _pendingFileConflict = null;
    _incomingBatchRevision.dispose();
    if (!kIsWeb && Platform.isWindows) {
      _unbindWindow();
      unawaited(_disposeTray());
    }
    _activationSubscription?.cancel();
    _activeServerPresetTimer?.cancel();
    _historyNotifier.dispose();
    if (!kIsWeb && Platform.isAndroid) {
      _platformChannel.setMethodCallHandler(null);
    }
    _serverLabelController.dispose();
    _serverAddressController.dispose();
    _serverPortController.dispose();
    _serverKeyController.dispose();
    _deviceNameController.dispose();
    _transferPortController.dispose();
    _historyLimitController.dispose();
    unawaited(_service.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isAndroid = !kIsWeb && Platform.isAndroid;
    final content = Scaffold(
      bottomNavigationBar: _buildTransferDock(),
      body: SafeArea(
        child: Column(
          children: [
            if (!isAndroid) _buildHeader(),
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final isLandscape =
                      MediaQuery.orientationOf(context) ==
                      Orientation.landscape;
                  final isWide = isAndroid
                      ? isLandscape
                      : constraints.maxWidth >= 900;
                  final devicesPanel = _buildDevicesPanel();
                  final queuedFiles = _pendingItems.isNotEmpty
                      ? _buildQueuedFilesPanel()
                      : null;
                  final panels = isWide
                      ? Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              flex: 6,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  _buildFileControls(),
                                  if (queuedFiles != null) ...[
                                    const SizedBox(height: 16),
                                    queuedFiles,
                                  ],
                                ],
                              ),
                            ),
                            const SizedBox(width: 20),
                            Expanded(flex: 4, child: devicesPanel),
                          ],
                        )
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            _buildFileControls(),
                            const SizedBox(height: 20),
                            devicesPanel,
                            if (queuedFiles != null) ...[
                              const SizedBox(height: 20),
                              queuedFiles,
                            ],
                          ],
                        );
                  return Align(
                    alignment: Alignment.topCenter,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 1180),
                      child: SingleChildScrollView(
                        padding: isAndroid
                            ? const EdgeInsets.only(bottom: 28)
                            : const EdgeInsets.fromLTRB(24, 20, 24, 28),
                        child: isAndroid
                            ? Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  _buildHeader(),
                                  const SizedBox(height: 4),
                                  Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 24,
                                    ),
                                    child: panels,
                                  ),
                                ],
                              )
                            : panels,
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
    Widget body = content;
    if (!kIsWeb && Platform.isWindows) {
      body = DropTarget(
        onDragDone: (details) {
          unawaited(_handleDrop(details.files));
        },
        onDragEntered: (_) => setState(() => _isHovering = true),
        onDragExited: (_) => setState(() => _isHovering = false),
        child: content,
      );
    }
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyV, control: true): () =>
            unawaited(_pasteFromClipboard()),
        const SingleActivator(LogicalKeyboardKey.keyV, meta: true): () =>
            unawaited(_pasteFromClipboard()),
      },
      child: Focus(autofocus: true, child: body),
    );
  }

  Widget _buildTransferDock() {
    final cards = <Widget>[];
    if (_receivingFile != null) {
      final batch = _receivingBatchId == null
          ? null
          : _incomingBatches[_receivingBatchId];
      VoidCallback? onShowFiles;
      String? filesLabel;
      if (batch != null && batch.total > 1) {
        final batchId = batch.id;
        onShowFiles = () => unawaited(_showIncomingBatchDialog(batchId));
        filesLabel = 'Files (${batch.completed.length}/${batch.total})';
      }
      cards.add(
        _TransferProgressCard(
          fileName: _receivingFile!,
          progress: _receiveProgress,
          receiving: true,
          onCancel: _cancelReceive,
          onShowFiles: onShowFiles,
          filesLabel: filesLabel,
        ),
      );
    }
    if (_sendingFile != null) {
      cards.add(
        _TransferProgressCard(
          fileName: _sendingFile!,
          progress: _transferProgress,
          onCancel: _cancelSend,
        ),
      );
    }
    if (cards.isEmpty) return const SizedBox.shrink();
    return SafeArea(
      top: false,
      child: Container(
        width: double.infinity,
        decoration: const BoxDecoration(
          color: Color(0xFF13171A),
          border: Border(top: BorderSide(color: Color(0xFF303438))),
        ),
        padding: const EdgeInsets.fromLTRB(24, 12, 24, 16),
        child: Align(
          alignment: Alignment.topCenter,
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1180),
            child: SizedBox(
              width: double.infinity,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var index = 0; index < cards.length; index++) ...[
                    if (index > 0) const SizedBox(height: 10),
                    cards[index],
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeader() {
    final hasError = _serviceError != null;
    final isAndroid = !kIsWeb && Platform.isAndroid;
    final isAndroidLandscape =
        isAndroid && MediaQuery.orientationOf(context) == Orientation.landscape;
    final activePreset = _activeServerPreset;
    final statusLabel = activePreset != null && _useServer
        ? 'Server - ${activePreset.label}'
        : (hasError ? 'OFFLINE' : 'LOCAL');
    final statusColor = activePreset != null && _useServer
        ? _serverPresetStateColor(_activeServerPresetStatus?.state)
        : (hasError ? _statusOfflineColor : _statusOnlineColor);
    final statusPill = _StatusPill(label: statusLabel, color: statusColor);
    final historyButton = _historyEnabled
        ? IconButton(
            onPressed: _showTransferHistory,
            tooltip: 'Transfer history',
            icon: const Icon(Icons.history_rounded),
          )
        : const SizedBox.shrink();
    final settingsButton = IconButton(
      onPressed: _showSettings,
      tooltip: 'Settings',
      icon: const Icon(Icons.settings_outlined),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 18, 24, 16),
      child: Row(
        crossAxisAlignment: isAndroid && !isAndroidLandscape
            ? CrossAxisAlignment.start
            : CrossAxisAlignment.center,
        children: [
          if (!isAndroid) ...[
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
                  'port ${_service.isRunning ? _service.transferPort : (_autoTransferPort ? 'automatic' : _transferPort)}',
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
          if (isAndroid) ...[
            if (isAndroidLandscape)
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  statusPill,
                  const SizedBox(width: 8),
                  historyButton,
                  settingsButton,
                ],
              )
            else
              Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [historyButton, settingsButton],
                  ),
                  const SizedBox(height: 2),
                  statusPill,
                ],
              ),
          ] else ...[
            statusPill,
            const SizedBox(width: 8),
            historyButton,
            settingsButton,
          ],
        ],
      ),
    );
  }

  Widget _buildFileControls() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionHeading(title: 'Send files or clipboard'),
        const SizedBox(height: 14),
        _buildDropArea(),
        const SizedBox(height: 16),
        SizedBox(
          height: 50,
          child: FilledButton.icon(
            onPressed:
                _selectedDevices.isNotEmpty &&
                    _pendingItems.isNotEmpty &&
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
                  (_selectedDevices.isEmpty
                      ? 'Choose a device to continue'
                      : _selectedDevices.length == 1
                      ? 'Send to ${_selectedDevice!.name}'
                      : 'Send to ${_selectedDevices.length} devices'),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildQueuedFilesPanel() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text('Queued files', style: Theme.of(context).textTheme.titleSmall),
            const Spacer(),
            TextButton(
              onPressed: _sendingFile == null ? _clearPendingItems : null,
              child: const Text('Clear'),
            ),
          ],
        ),
        Card(
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 360),
            child: ListView.separated(
              // Keep the nested list from claiming page drags when it fits;
              // otherwise dragging over a short queue cannot scroll the page.
              primary: false,
              shrinkWrap: true,
              padding: EdgeInsets.zero,
              itemCount: _pendingItems.length,
              separatorBuilder: (context, index) =>
                  const Divider(height: 1, indent: 16, endIndent: 16),
              itemBuilder: (context, index) {
                final item = _pendingItems[index];
                return _PendingItemRow(
                  item: item,
                  completedCount: _sendCompletedFiles[item.path] ?? 0,
                  onRemove: _sendingFile == null
                      ? () => _removePendingItem(index)
                      : null,
                );
              },
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildDropArea() {
    final isWindows = !kIsWeb && Platform.isWindows;
    final area = AnimatedContainer(
      duration: const Duration(milliseconds: 120),
      constraints: const BoxConstraints(minHeight: 214),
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
            _isHovering
                ? 'Drop to add files or folders'
                : isWindows
                ? 'Drop files or folders anywhere'
                : 'Add files or folders',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 5),
          Text(
            isWindows
                ? 'Press Ctrl+V, or choose below'
                : 'Or paste from the clipboard',
            textAlign: TextAlign.center,
            style: const TextStyle(color: Color(0xFFADB3B7), fontSize: 13),
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.center,
            children: [
              OutlinedButton.icon(
                onPressed: _sendingFile == null ? _pickFiles : null,
                icon: const Icon(Icons.insert_drive_file_outlined, size: 18),
                label: const Text('Choose files'),
              ),
              OutlinedButton.icon(
                onPressed: _sendingFile == null ? _pickFolder : null,
                icon: const Icon(Icons.folder_open_outlined, size: 18),
                label: const Text('Choose folder'),
              ),
              OutlinedButton.icon(
                onPressed: _sendingFile == null && !_clipboardPasteInProgress
                    ? _pasteFromClipboard
                    : null,
                icon: const Icon(Icons.content_paste_outlined, size: 18),
                label: const Text('Paste clipboard'),
              ),
            ],
          ),
        ],
      ),
    );

    return area;
  }

  Widget _buildDevicesPanel() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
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
            message:
                'Could not connect to server: ${_service.serverError}\n'
                'Local network discovery is active until the server is reachable.',
          ),
        StreamBuilder<List<NearbyDevice>>(
          stream: _service.devices,
          initialData: const [],
          builder: (context, snapshot) {
            final devices = snapshot.data ?? const <NearbyDevice>[];
            final discoveryError = _service.discoveryError;
            if (discoveryError != null && _serviceError == null) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _SectionHeading(title: 'Nearby devices'),
                  const SizedBox(height: 14),
                  _MessageCard(
                    icon: Icons.wifi_off_rounded,
                    message: 'Discovery is not working: $discoveryError',
                    actionLabel: 'Try again',
                    onAction: _retryService,
                  ),
                ],
              );
            }
            final favourites = devices.where(_isFavouriteDevice).toList();
            final nearby = devices
                .where((d) => !_isFavouriteDevice(d))
                .toList();
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (favourites.isNotEmpty) ...[
                  _buildDeviceHeading('Favourite devices'),
                  const SizedBox(height: 14),
                  for (final device in favourites)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: _buildDeviceTile(device),
                    ),
                  const SizedBox(height: 18),
                ],
                favourites.isEmpty
                    ? _buildDeviceHeading('Nearby devices')
                    : const _SectionHeading(title: 'Nearby devices'),
                const SizedBox(height: 14),
                if (nearby.isEmpty)
                  _MessageCard(
                    icon: Icons.devices_other_outlined,
                    message: favourites.isEmpty
                        ? 'No devices found.'
                        : 'No other devices found.',
                  )
                else
                  for (final device in nearby)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: _buildDeviceTile(device),
                    ),
              ],
            );
          },
        ),
      ],
    );
  }

  Widget _buildDeviceHeading(String title) {
    return Row(
      children: [
        Expanded(child: _SectionHeading(title: title)),
        FilterChip(
          label: const Text('Multi-send'),
          selected: _multiSelectEnabled,
          visualDensity: VisualDensity.compact,
          onSelected: _sendingFile == null ? _setMultiSelectEnabled : null,
        ),
      ],
    );
  }

  Widget _buildDeviceTile(NearbyDevice device) {
    return _DeviceTile(
      device: device,
      selected: _selectedDevices.containsKey(device.id),
      favourite: _isFavouriteDevice(device),
      onToggleFavourite: () => _toggleFavouriteDevice(device),
      onTap: () => _toggleDeviceSelection(device),
    );
  }
}

const _statusOnlineColor = Color(0xFFB7E27A);
const _statusOfflineColor = Color(0xFFFF8B80);
const _statusKeyRejectedColor = Color(0xFFFFC66D);
const _statusUnknownColor = Color(0xFFADB3B7);

Color _serverPresetStateColor(ServerPresetState? state) => switch (state) {
  null => _statusUnknownColor,
  ServerPresetState.online => _statusOnlineColor,
  ServerPresetState.offline => _statusOfflineColor,
  ServerPresetState.keyRejected => _statusKeyRejectedColor,
};

class _StatusPill extends StatelessWidget {
  const _StatusPill({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: const BoxConstraints(maxWidth: 240),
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
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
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
    this.onShowFiles,
    this.filesLabel,
  });

  final String fileName;
  final TransferProgress? progress;
  final bool receiving;
  final VoidCallback? onCancel;
  final VoidCallback? onShowFiles;
  final String? filesLabel;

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
              if (onShowFiles != null)
                TextButton(
                  onPressed: onShowFiles,
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, 44),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    foregroundColor: const Color(0xFFB7E27A),
                    tapTargetSize: MaterialTapTargetSize.padded,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.list_alt_rounded, size: 18),
                      const SizedBox(width: 8),
                      Text(
                        filesLabel ?? 'Files',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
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

class _PendingItemRow extends StatelessWidget {
  const _PendingItemRow({
    required this.item,
    required this.onRemove,
    this.completedCount = 0,
  });

  final _SendItem item;
  final VoidCallback? onRemove;
  final int completedCount;

  @override
  Widget build(BuildContext context) {
    final completed = completedCount >= item.fileCount && item.fileCount > 0;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      child: Row(
        children: [
          Icon(
            item.isFolder
                ? Icons.folder_outlined
                : Icons.insert_drive_file_outlined,
            size: 20,
            color: const Color(0xFFB7E27A),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(item.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                const SizedBox(height: 3),
                if (item.isFolder)
                  Text(
                    completedCount > 0 && !completed
                        ? '$completedCount of ${item.fileCount} sent'
                        : '${item.fileCount} '
                              '${item.fileCount == 1 ? 'file' : 'files'}',
                    style: const TextStyle(
                      color: Color(0xFFADB3B7),
                      fontSize: 12,
                    ),
                  )
                else
                  FutureBuilder<int>(
                    future: item.fileSizeFuture,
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
          if (completed)
            const Padding(
              padding: EdgeInsets.only(right: 4),
              child: Icon(
                Icons.check_circle_rounded,
                color: Color(0xFFB7E27A),
                size: 20,
              ),
            ),
          if (!completed || onRemove != null)
            IconButton(
              onPressed: onRemove,
              tooltip: item.isFolder ? 'Remove folder' : 'Remove file',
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
    required this.favourite,
    required this.onToggleFavourite,
    required this.onTap,
  });

  final NearbyDevice device;
  final bool selected;
  final bool favourite;
  final VoidCallback onToggleFavourite;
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
                          ? '${device.address}:${device.port}'
                          : 'Via server · ${device.address}',
                      style: const TextStyle(
                        color: Color(0xFFADB3B7),
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                onPressed: onToggleFavourite,
                tooltip: favourite
                    ? 'Remove from favourites'
                    : 'Add to favourites',
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  favourite ? Icons.star_rounded : Icons.star_border_rounded,
                  color: favourite
                      ? const Color(0xFFFFD166)
                      : const Color(0xFFADB3B7),
                  size: 21,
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

const String _firewallScript = r'''
param([string]$ExecutablePath)

$ErrorActionPreference = 'Stop'
$logPath = Join-Path $env:TEMP 'localdrop-firewall.log'

try {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'This helper must run as Administrator.'
    }

    if (-not $ExecutablePath -or -not (Test-Path -LiteralPath $ExecutablePath)) {
        throw "The LocalDrop executable could not be found: $ExecutablePath"
    }
    $ExecutablePath = (Resolve-Path -LiteralPath $ExecutablePath).Path
    Write-Host "Allowing LocalDrop through Windows Firewall: $ExecutablePath"

    foreach ($rule in @(
        @{ Name = 'LocalDrop (TCP)'; Protocol = 'TCP' },
        @{ Name = 'LocalDrop (UDP)'; Protocol = 'UDP' }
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

    Write-Host 'Done. Restart LocalDrop on this device, then try the transfer again.'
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

String _baseName(String path) {
  final segments = path.split(RegExp(r'[/\\]'));
  for (var i = segments.length - 1; i >= 0; i--) {
    if (segments[i].isNotEmpty) return segments[i];
  }
  return path;
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

enum _SendOutcome { sent, cancelled, conflicted, failed }

class _IncomingBatch {
  _IncomingBatch({
    required this.id,
    required this.total,
    required this.files,
    this.senderName,
  });

  final String id;
  String? senderName;
  int total;
  List<String> files;
  final Set<int> completed = <int>{};
  final Set<int> failed = <int>{};
  final Map<int, ReceivedFile> received = <int, ReceivedFile>{};
  int? activeIndex;
  TransferProgress? activeProgress;
  bool notificationShown = false;

  bool get isComplete => completed.length + failed.length >= total;
}

class _PendingFileConflict {
  _PendingFileConflict({
    required this.notificationId,
    required this.conflict,
    required this.resolve,
  });

  final int notificationId;
  final IncomingFileConflict conflict;
  final void Function(IncomingFileConflictChoice choice) resolve;
  String get suggestedName => conflict.suggestedName;
  bool notificationShown = false;
}

class _SendItem {
  _SendItem.file(this.file, {this.temporary = false})
    : folder = null,
      folderFiles = null;

  _SendItem.folder(this.folder, List<File> files, {this.temporary = false})
    : file = null,
      folderFiles = List<File>.of(files);

  final File? file;
  final Directory? folder;
  final List<File>? folderFiles;

  /// True when this item lives in LocalDrop's temporary clipboard folder.
  final bool temporary;

  bool get isFolder => folder != null;

  String get path => (file ?? folder)!.absolute.path;

  String get name => _baseName((file ?? folder)!.absolute.path);

  int get fileCount => folderFiles?.length ?? (file == null ? 0 : 1);

  late final Future<int> fileSizeFuture = file!.length();
}

/// The server preset picker shown in Settings. Preset statuses are only
/// polled while this widget is mounted, which means only while the Settings
/// popup is open. The selected preset is also monitored by [HomeScreen].
class _ServerPresetList extends StatefulWidget {
  const _ServerPresetList({
    super.key,
    required this.presets,
    required this.activePresetId,
    required this.activeStatus,
    required this.checkPreset,
    required this.onSelect,
    required this.onDelete,
  });

  final List<ServerPreset> presets;
  final String? activePresetId;
  final ServerPresetStatus? activeStatus;
  final Future<ServerPresetStatus> Function(ServerPreset preset) checkPreset;
  final Future<void> Function(ServerPreset preset) onSelect;
  final Future<void> Function(ServerPreset preset) onDelete;

  @override
  State<_ServerPresetList> createState() => _ServerPresetListState();
}

class _ServerPresetListState extends State<_ServerPresetList> {
  static const _refreshInterval = Duration(seconds: 10);
  final Map<String, ServerPresetStatus> _statuses = {};
  Timer? _timer;
  bool _checking = false;
  bool _refreshQueued = false;

  @override
  void initState() {
    super.initState();
    _seedActiveStatus();
    unawaited(_refreshStatuses());
    _timer = Timer.periodic(
      _refreshInterval,
      (_) => unawaited(_refreshStatuses()),
    );
  }

  @override
  void didUpdateWidget(covariant _ServerPresetList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_samePresetSet(oldWidget.presets, widget.presets)) {
      _forgetChangedStatuses(oldWidget.presets);
      unawaited(_refreshStatuses());
    }
    _seedActiveStatus();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  static bool _samePresetSet(
    List<ServerPreset> previous,
    List<ServerPreset> current,
  ) {
    if (previous.length != current.length) return false;
    for (var index = 0; index < previous.length; index++) {
      final left = previous[index];
      final right = current[index];
      if (left.id != right.id ||
          left.address != right.address ||
          left.port != right.port ||
          left.accessKey != right.accessKey ||
          left.useTls != right.useTls) {
        return false;
      }
    }
    return true;
  }

  void _forgetChangedStatuses(List<ServerPreset> previous) {
    final ids = widget.presets.map((preset) => preset.id).toSet();
    _statuses.removeWhere((id, _) => !ids.contains(id));
    final previousById = {for (final preset in previous) preset.id: preset};
    for (final preset in widget.presets) {
      final old = previousById[preset.id];
      if (old == null ||
          old.address != preset.address ||
          old.port != preset.port ||
          old.accessKey != preset.accessKey ||
          old.useTls != preset.useTls) {
        _statuses.remove(preset.id);
      }
    }
  }

  void _seedActiveStatus() {
    final id = widget.activePresetId;
    final status = widget.activeStatus;
    if (id != null && status != null) {
      _statuses[id] = status;
    }
  }

  void refreshStatuses() {
    unawaited(_refreshStatuses());
  }

  Future<void> _refreshStatuses() async {
    if (_checking) {
      _refreshQueued = true;
      return;
    }
    if (widget.presets.isEmpty) return;
    _checking = true;
    final presets = List<ServerPreset>.of(widget.presets);
    try {
      final results = await Future.wait([
        for (final preset in presets)
          widget
              .checkPreset(preset)
              .then((status) => MapEntry(preset.id, status)),
      ]);
      if (!mounted) return;
      setState(() {
        final ids = widget.presets.map((preset) => preset.id).toSet();
        _statuses.removeWhere((id, _) => !ids.contains(id));
        for (final result in results) {
          _statuses[result.key] = result.value;
        }
      });
    } finally {
      _checking = false;
      if (_refreshQueued) {
        _refreshQueued = false;
        if (mounted) unawaited(_refreshStatuses());
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return RadioGroup<String>(
      groupValue: widget.activePresetId,
      onChanged: (id) {
        if (id == null) return;
        for (final preset in widget.presets) {
          if (preset.id == id) {
            unawaited(widget.onSelect(preset));
            return;
          }
        }
      },
      child: Column(
        children: [
          for (final preset in widget.presets)
            Row(
              children: [
                Expanded(
                  child: RadioListTile<String>(
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      preset.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: _buildStatusLine(preset),
                    value: preset.id,
                  ),
                ),
                IconButton(
                  tooltip: 'Delete preset',
                  onPressed: () => unawaited(widget.onDelete(preset)),
                  icon: const Icon(Icons.delete_outline),
                ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildStatusLine(ServerPreset preset) {
    final status = _statuses[preset.id];
    final state = status?.state;
    final color = _serverPresetStateColor(state);
    final label = switch (state) {
      null => 'Checking…',
      ServerPresetState.online => 'Online',
      ServerPresetState.offline => 'Offline',
      ServerPresetState.keyRejected => 'Access key rejected',
    };
    return Wrap(
      spacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            ),
            const SizedBox(width: 6),
            Tooltip(
              message: status?.message ?? label,
              child: Text(label, style: TextStyle(color: color, fontSize: 12)),
            ),
          ],
        ),
        Text(
          '${preset.address}:${preset.port}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ],
    );
  }
}
