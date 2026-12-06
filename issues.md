# Issues

- Make transfer progress appear anchored at the bottom of the screen.
- Add "favourite devices" (star button) where any device you favourite appear in a separate list above the nearby devices list.
- Add a toggle in settings to have only favourite devices have unattended transfers (with a separate toggle to enable all devices unattended transfers).
- When the "windows firewall allowed" message pops up, the settings popup extends horizontally by a few pixels.
- Make the notification popups at the bottom have a dark background + white text instead of a white background + black text.
- Change the "run in background" setting text to be "Run in tray".
- Entering long text strings in the settings popup makes the popup expand horizontally.
- Expand the horizontal length of the settings popup a bit more.
- The client program keeps saying the server's details are not correct (connecting to the server on my pc from my pc).
- Add the ability to connect to servers running on the same machine as the client trying to connect to it.
- Check if the server supports the latest additions (primarily folder support).
- Add a firewall script to the server executable with the button to run the scripts in the server executable.
- Move some settings in the server to a settings popup (run in tray, start on boot, firewall script).
- Add a server label (this is a label for server management, this will not be used for anything else. do not make the server label be used in the client.) to the settings popup in the server program (server name appears under the localdrop server text).

### patchnotes (v1.2.0)
- Transfer progress now stays anchored at the bottom of the window while sending or receiving.
- Added favourite devices: use the star button on a device to pin it to a separate **Favourite devices** list above the nearby devices list.
- Added separate unattended-transfer toggles for favourite devices and for all devices.
- The settings popup now has a fixed width, so the firewall status message and long values no longer make it resize horizontally.
- The settings popup is wider, giving labels, server presets, and text fields more room.
- Bottom notification popups now use a dark background with white text.
- Renamed the Windows **Run in background** setting to **Run in tray**.
- The client can now connect to a LocalDrop Server running on the same PC by automatically using the loopback address when the server host is local.
- Server presets now accept addresses entered with an `http://` or `https://` prefix.
- The client now checks the server's advertised capabilities and warns before sending folders to a server that does not support folder transfers.
- Clients now advertise folder and compression support to nearby devices and through LocalDrop Server. Folder transfers to an older device are blocked with an update message, and compression is skipped automatically when the recipient does not support it.
- Added a firewall helper script and **Allow through firewall** button to LocalDrop Server, using server-specific firewall rules.
- Moved the server's tray, startup, and firewall settings into a new settings popup, accessible from the gear button.
- Added an editable server label that appears under the **LocalDrop Server** title. The label is server-only and is never sent to clients.
- Added clipboard sending: press **Ctrl+V** while the LocalDrop window is active, or use **Paste clipboard**, to add clipboard text, images, files, or folders to **Ready to send**.
- Clipboard text is sent as a `.txt` file, and clipboard images are sent as image files. Copied files and folders keep their original names.