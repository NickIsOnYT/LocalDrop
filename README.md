# LocalDrop

LocalDrop shares files directly between Windows and Android devices on the
same local network. It does not require an account or an external server.

## Features

- Discovers open LocalDrop devices on the local network.
- Reuses the running window instead of opening a second copy.
- Lets you retry local discovery if it could not start.
- Lets you select one recipient for each send.
- Adds files or whole folders through the file picker or drag and drop. Folders
  are recreated with their contents under the receive folder.
- Requests approval on the receiving device before saving each file.
- Offers an optional unattended mode that accepts incoming transfers without prompts.
- Shows progress while files are being sent or received.
- Lets you cancel an active transfer.
- Sends a notification when a file is sent or received.
- Opens the saved file's location when a received-file notification is clicked.
- Lets you rename your device as it appears to nearby devices and on transfer prompts.
- Compresses outgoing files on request.
- Lets you choose a destination folder for received files.
- Can continue in the Windows tray or Android with unrestricted battery access.
- Chooses another free transfer port automatically or lets you set one.
- Supports saved optional server presets for discovery or relayed transfers.
- Uses a dark, compact interface.

Compression is off by default. Received files are restored before saving.
Background mode is off by default. On Windows, LocalDrop hides to the system
tray. On Android, background mode asks for unrestricted battery access so
LocalDrop can keep running without a persistent notification. Windows can also
be configured to open at sign-in, optionally starting hidden in the tray.
Notifications require the notification permission on Android 13 and later.

Transfers use plain HTTP on the local network. Use LocalDrop only on a network
you trust. By default, the receiving device must have the app open and approve
each transfer. Unattended mode is off by default; when enabled, any LocalDrop
device on the network can send files without confirmation. If Windows Firewall
asks, allow LocalDrop on your private network.

If devices can see each other but a transfer stays at "Waiting for approval…",
Windows Firewall is the usual cause. Open Settings in LocalDrop and press
**Allow through firewall** to launch the helper with a UAC prompt, or
double-click `allow-firewall.cmd` (or run `.\allow-firewall.ps1` in an elevated
PowerShell) on each Windows device. The helper allows the running LocalDrop
executable through the firewall on the Private and Domain profiles.

Alternatively, allow `LocalDrop-Windows.exe` when Windows shows its firewall
prompt. The rule must allow inbound TCP and UDP on the active network profile
(Private for most home networks).

The optional Windows server can relay files between connected devices or act
as a discovery-only rendezvous server for direct transfers. It can also run in
the system tray and start automatically at sign-in. It is LAN-only by default
and requires a shared access key. Internet access requires a trusted TLS
certificate and the same shared key on each client. Internet hosting also
requires appropriate DNS, firewall, and router configuration.

## Supported builds

- Android 7.0 (API 24) and later: `armeabi-v7a`, `arm64-v8a`, and `x86_64`
  (Chromebooks).
- Windows x64. Flutter does not provide a Windows x86 (32-bit) desktop target.

Run the build script to compile the Windows x64 app and all three Android APKs,
then copy the distributable files into `builds`:

```powershell
.\build.ps1
```

The script places the main Windows app in `builds\windows-x64`, the Windows
server app in `builds\server-windows-x64`, and the Android installers in
`builds\android`.
Launch `builds\windows-x64\LocalDrop-Windows.exe` on Windows.
Run `builds\server-windows-x64\LocalDrop-Server.exe` to host a server.

If you keep a separate installed copy (for example in a `Program` folder),
replace its files with the contents of `builds\windows-x64` after rebuilding.
Running an older installed copy is the most common reason a change appears not
to work. The current build shows the active transfer port next to your device
name in the header; older builds show only the device name.

Local discovery uses UDP port `45822`. File transfers use an automatically chosen
free TCP port by default, and each device advertises its current port to nearby
devices. You can turn off automatic selection in Settings to use a fixed port
instead. Both devices need to be on the same network, and network isolation or
firewall rules must allow those connections.
The server defaults to TCP port `45823`.
