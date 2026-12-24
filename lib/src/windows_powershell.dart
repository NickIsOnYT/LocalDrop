import 'dart:io';

/// Returns the full path to Windows PowerShell when it is available.
///
/// `Process.run('powershell.exe', ...)` depends on the `WindowsPowerShell`
/// directory being on `PATH`. Some Windows setups (and launchers that replace
/// `PATH`) omit it, causing CreateProcess to fail with "The system cannot find
/// the file specified". Resolving the executable from `SystemRoot` avoids that.
String windowsPowerShellPath() {
  final root =
      Platform.environment['SystemRoot'] ??
      Platform.environment['windir'] ??
      r'C:\Windows';
  final candidate = '$root\\System32\\WindowsPowerShell\\v1.0\\powershell.exe';
  if (File(candidate).existsSync()) return candidate;
  return 'powershell.exe';
}
