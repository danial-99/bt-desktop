# bt-desktop

Mirror and control one Windows laptop from another over **Bluetooth**. No internet, no shared network and nothing to install.

It was made for a common problem: a full-tunnel VPN cuts off internet access on the laptop you work from. With `bt-desktop`, that laptop's screen opens in a window on a second laptop that is still online, so you can look things up there and paste commands straight into your session.

## Features

- Live view of the host's main screen
- Mouse and keyboard control
- Clipboard text shared in both directions
- File transfer from the viewer to the host, checked with SHA-256
- Reconnects with one click after the Bluetooth link drops
- One PowerShell script, no drivers and no admin rights

## Requirements

- Two Windows 10 or 11 laptops with Bluetooth, paired with each other
- Windows PowerShell 5.1 (included in Windows)

## Usage

Copy `bt-desktop.ps1` to both laptops. On each one, run:

```powershell
Unblock-File .\bt-desktop.ps1
powershell -ExecutionPolicy RemoteSigned -File .\bt-desktop.ps1
```

1. On the laptop you want to **share**, choose `1` (HOST). It shows a 6-digit code.
2. On the laptop you want to **work on**, choose `2` (VIEWER), pick the host from the list and type the code.

| Action | How |
|---|---|
| Paste a command | Copy it on the viewer, click into the mirror window, paste |
| Send a file | Drop it on the mirror window, or press `Shift+F11` |
| Full screen | `F11` |
| Reconnect | Click the mirror window |
| Stop | **Stop sharing** on the host |

Received files are saved in `Downloads\BT-Files` on the host. They are never opened or overwritten.

If Bluetooth reports that the channel is in use, add the same `-Channel` value (1 to 30) on both laptops.

## Security

- The Bluetooth link must be paired and encrypted.
- The host shows a new random 6-digit code each time it starts, and stops accepting connections after 5 wrong codes.
- The host always shows a window with its status, a **Stop sharing** button and a switch that turns control off.
- It is not a network bridge. The viewer gets no access to the host's VPN, and the host gets no internet access.
- Files travel only from the viewer to the host.

**The viewer gets full control of the host while connected.** Copied text is shared automatically, so do not copy passwords during a session.

Use this only on laptops you are allowed to control. If one of them belongs to an employer or is connected to a client's VPN, get permission first.

## Limitations

- Bluetooth is slow. It suits terminals and text, not video. Use a USB drive for large files.
- Only the main monitor is shown.
- The lock screen and UAC prompts are not visible, and apps running as administrator cannot be controlled.
- Folders must be zipped before sending.

## How it works

The script compiles a small C# program in memory and opens an RFCOMM socket between the laptops. The host compares each screenshot with the previous one in 64x64 pixel tiles and sends only the tiles that changed. Tiles with few colors, such as text, are sent as a compressed palette. The rest are sent as JPEG. The viewer confirms each update, so the picture does not fall far behind on a slow link.

## Status

Early version. Screen, input, clipboard and file transfer were tested under Wine over a local socket. Reports from real hardware are welcome in the issues.
