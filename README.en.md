# Remote Window

[简体中文](README.md) · English

Remote Window is a native macOS app for remote desktop control, single-window sharing, and device management. The client and the Host helper support macOS 14 or later on Apple silicon and Intel Macs.

Both apps support English and Simplified Chinese. To set a language for either app, add it under **System Settings → General → Language & Region → Applications**, select a language, and reopen the app.

## Connect to a Mac

1. On the remote Mac, open **System Settings → General → Sharing** and turn on **Screen Sharing**. In its details, allow the Mac account you will use to connect. [Apple’s Screen Sharing guide](https://support.apple.com/guide/mac-help/turn-screen-sharing-on-or-off-mh11848/mac)
2. In Remote Window, add the device with its hostname or IP address and VNC port, which defaults to `5900`. Select **Control Desktop** or **View Desktop**, then enter the remote Mac login. Use **Quick Connect** for an unsaved device.
3. During a session, you can toggle control, view-only mode, and full screen. The client keeps one display session per address and brings the existing window forward when you connect again. Select several devices and choose **View Desktop** to observe up to 12 devices in one window. Click **Control Desktop** above a preview to move that device to its own window. Devices can use their individual saved credentials or the same credentials entered for that session.

The desktop toolbar lets you switch between control and view-only modes, open the remote app list or Mission Control, show the remote desktop, exchange clipboard text, and toggle full screen. The app list uses Spotlight’s Apps view on macOS Tahoe and later. The app list, Mission Control, and Show Desktop require their corresponding keyboard shortcuts on the remote Mac.

**Connection Details** shows the resolution, received encodings, RFB download traffic, update and draw rates, and which capabilities the server has confirmed. If the server sends a standard RFB Cursor shape, the client renders the pointer locally in control mode. [RFB Cursor specification](https://www.rfc-editor.org/rfc/rfc6143.html#section-7.8.1)

**Local Zoom** offers Fit to Window, Actual Pixels (100%), and 200% zoom. Hold Option and drag to pan a zoomed image.

Use **Connection Mode** to switch between **Standard** and **Low Latency**. The client reconnects in the same window using the current connection method and login. Low Latency uses continuous updates when the server offers the RFB ContinuousUpdates extension and falls back to per-frame requests otherwise. The VNC image uses SDR.

**Dynamic Resolution** requires a server that offers a resizable single-display layout through RFB ExtendedDesktopSize. Click the toolbar button to see whether it is enabled or supported.

**Save Login** stores one login per host and VNC port in this Mac’s Keychain after a successful connection. The same saved desktop login is available through an SSH tunnel. Use **Clear Saved Login** to remove it.

Choose **VNC Password** for servers that offer legacy VNC authentication. A direct VNC session does not encrypt the image or keystrokes, and standard VNC authentication uses the first eight password bytes. Use an SSH tunnel to encrypt the session. Full-desktop clipboard sharing uses standard VNC text messages and supports Latin-1. [RFB specification](https://www.rfc-editor.org/rfc/rfc6143.html)

## Use SSH

Enable **Remote Login** under **System Settings → General → Sharing** on the remote Mac and allow the management account. Enter the SSH account and port in the device settings. On first connection, verify the SSH host fingerprint against the remote Mac before choosing **Trust and Save**. A changed host key requires verification before proceeding. The client tries SSH keys first and can prompt for a password when the server permits it. Authenticated SSH sessions may be reused and expire after two minutes of inactivity. [Apple’s Remote Login guide](https://support.apple.com/guide/mac-help/allow-a-remote-computer-to-access-your-mac-mchlp1066/mac)

Choose **Connect Via → SSH · Full Desktop** to tunnel the Mac’s VNC service through SSH. The remote VNC service must be running. **Connect Via → Apple Screen Sharing** opens the system app, which offers Apple’s Standard and High Performance modes on compatible Macs. For a direct connection, Remote Window negotiates ZRLE, Zlib, or other available encodings. Standard VNC does not expose a fixed target bitrate.

## Share a single window

1. Copy **Remote Window Host.app** to the remote Mac and open it in the logged-in user’s desktop session. Allow **Screen Recording**, then quit and reopen Host. Allow **Accessibility** if you want to control the window.
2. Click **Start Sharing**. Use the pairing code on the Host window if the client asks for one.
3. Select the device in the client and click **Open Remote Window**. Client and Host versions 0.2.21 or later can pair automatically when the SSH account is the same Mac account running Host. Choose an open remote app window to display it in a separate local window. Its toolbar offers control mode, Unicode clipboard text, chat, and full screen. The remote user can reply in Host’s chat window.

The full desktop session stays open while you pair and choose a window. With an older Host, the client can try to read the pairing code from the visible Host window. You can switch back to the full desktop while entering a code manually.

Use **Input Method** to choose a local input source or send keystrokes directly. The local input method shows candidates on this Mac and sends the committed text to the remote window.

Choose **Standard** (up to 1600 pixels on the longest side) or **High Definition** (Retina-scale capture, up to 2560 pixels) when opening a window. High Definition requires client and Host versions 0.2.22 or later. Client versions 0.2.23 and later preserve the last frame and try to reconnect to the same window after a connection drops. If SSH authentication expires, sign in again when prompted.

Host uses ScreenCaptureKit to capture the selected window at up to 30 frames per second. When hardware H.264 is available, Host pushes video frames without waiting for a separate request for each frame. The session falls back to Tight JPEG if H.264 is unavailable or fails. The title bar shows the active codec. In **High Performance · H.264**, enter a target of 300–20,000 kbps or leave it blank for automatic bitrate selection. Actual traffic depends on the image. **Compatibility · Tight JPEG** is also available. Occluding windows are excluded. The selected window must be on the current desktop. Separate pop-ups, system menus, and minimized windows do not appear in the stream. Host may bring the selected window forward when you control it. [Apple’s ScreenCaptureKit documentation](https://developer.apple.com/documentation/screencapturekit/sccontentfilter/init(desktopindependentwindow:))

If you set up an SSH port forward manually, use **Quick Connect → Single Window** and enter the local forwarded port. Replace the example account and hostname with those of the remote Mac.

```sh
ssh -N -o ExitOnForwardFailure=yes -L 127.0.0.1:5901:127.0.0.1:5901 user@remote-mac.example
```

## Devices and tasks

- **Device Settings** holds the address, ports, groups, notes, and SSH account. The device list supports search, groups, and Bonjour discovery. Connection diagnostics tests VNC and SSH TCP ports separately.
- **Files and software** tasks include uploading and downloading, dragging local files onto a device, installing flat PKG packages, opening files and apps, quitting apps, creating folders, and moving items to Trash. Downloads are organized by device.
- **Remote actions** include showing messages, locking the screen, sleeping, Wake on LAN, restarting, shutting down, and logging out. Wake on LAN requires a MAC and IPv4 broadcast address in the device settings. GUI actions depend on the remote account’s desktop session and permissions. Installing PKGs, restarting, and shutting down require the account to have non-interactive sudo access.
- **Task Results** offers an overview and raw output. You can inspect connection latency, hardware, storage, installed apps, Spotlight results, login records, and network settings. Results can be exported as CSV.
- Tasks can run on several devices, use saved templates, or run once at a scheduled time. Pending tasks can be canceled. The client runs scheduled tasks and resumes overdue ones on the next launch. If a connection drops while a task is running, check the remote state before retrying.
- Devices, templates, and task history are stored in `~/Library/Application Support/Remote Window/fleet.json`. Mac passwords, VNC passwords, and pairing codes are kept out of that file.

## Apple Remote Desktop compatibility

Remote Window delegates Apple-specific High Performance screen sharing to macOS Screen Sharing. Apple Remote Desktop also offers features outside this project’s current scope, including Curtain Mode, broadcasting a screen to multiple Macs, full-desktop chat, a dedicated Task Server, offline inventory, directory-service authorization, and AppleScript and Automator integration. Remote Window uses predefined management tasks. Administrators can run their own commands in a separate SSH terminal. [Apple Remote Desktop User Guide](https://support.apple.com/guide/remote-desktop/welcome/mac)

## Build from source

Install Xcode or Xcode Command Line Tools and run this from the repository root:

```sh
./build.sh
open "build/Remote Window.app"
```

The universal client and Host apps are placed in `build/`. The build uses ad-hoc signing by default. Set `REMOTE_WINDOW_SIGN_IDENTITY` to use your own signing identity. macOS may ask you to grant Host permissions again after rebuilding or changing the signing identity.

## License

[MIT](LICENSE)
