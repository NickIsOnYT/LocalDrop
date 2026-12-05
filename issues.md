# No detected issues to fix currently

### patchnotes (v1.0.3)
- Missing destination folders are now created automatically, including nested folders from received folder transfers. (If a custom save folder or Android folder permission is unavailable, received files fall back to the default `LocalDrop Received` folder instead of failing the transfer.)
- Added drag-and-drop support for files and folders anywhere in the window.
- Added folder transfer support.
- Fixed an issue where the device name would not show up properly. (Again)
- The incoming transfer dialog now shows who sent the file.
- Fixed tapping a received-file notification on Android opening the app. (It opens the file now.)
- Added a button in settings to allow firewall access to the program.
- Discovery now recovers automatically after long periods in the tray or background by rebinding the discovery socket and detecting network changes.
- Discovery is refreshed when the window is restored or the app resumes.
- Discovery startup failures now show a "Try again" button.
- LocalDrop no longer creates a Start Menu shortcut for notifications.
- Transfers can now be cancelled when waiting for approval from the reciever.
- Incoming approval requests now time out instead of waiting indefinitely.
- The transfer port can be set manually as well as automatically.
- Added a discovery restart button in settings.
- Added the ability to transfer folders.