<div align="center">
  <img src="assets/logo.png" alt="RemoteMac" width="120" />
  <h1>RemoteMac</h1>
  <p>
    <a href="https://github.com/lictl/remote-mac/actions/workflows/ci.yml"><img src="https://github.com/lictl/remote-mac/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
    <a href="https://github.com/lictl/remote-mac/releases/latest"><img src="https://img.shields.io/github/v/release/lictl/remote-mac" alt="Latest release" /></a>
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-yellow.svg" alt="License: MIT" /></a>
    <img src="https://img.shields.io/badge/Platform-macOS%2014%2B-blue.svg" alt="Platform: macOS 14+" />
  </p>
</div>

Control one Mac from another, on your local network or over the internet. RemoteMac is a
native, low-latency remote-desktop app: hardware HEVC video, audio, clipboard sync, keyboard
shortcuts and trackpad gestures, and end-to-end encryption on every connection.

It's one app with two roles. The **Host** is the Mac being controlled; it shares its screen
and accepts input. The **Controller** is the Mac you sit at. The interface is in English and
Simplified Chinese and follows your system language.

RemoteMac is a fork of [ZhiKong (直控)](https://github.com/gityuantao/zhikong) by White.

## Install

1. Download `remote-mac-x.y.z.dmg` from [Releases](https://github.com/lictl/remote-mac/releases).
   Builds are signed and notarized by Apple, so they open without security warnings.
2. Open it and drag `RemoteMac.app` to **Applications** on both Macs.

Requires macOS 14 (Sonoma) or later.

### Updates

RemoteMac checks GitHub Releases for a new version once a day. You can also check yourself:
choose **Check for Updates…** in the RemoteMac menu, or in the Host's menu-bar menu. When an
update is available, RemoteMac asks first. Choose **Install and Relaunch** to update now,
**Later** to be asked again next time, or **Skip This Version** to stop the daily reminder for
that version. While RemoteMac updates, it quits and reopens, and a Host stops sharing its
screen until it is back. A Host reopens to the menu bar as before.

RemoteMac installs an update only if it is signed by the same Developer ID as the copy you
have. If RemoteMac is in a folder you can't write to, macOS may ask for your password.

## Quick start

### On the Mac you want to control (Host)

1. Open RemoteMac and choose **Host**.
2. A permission guide opens. Click **Grant…** next to each item and switch RemoteMac on in
   the System Settings pane it opens:
   - **Screen Recording** (required): shares the screen.
   - **Accessibility** (required): lets the Controller's mouse and keyboard work.
   - **Automation › System Events** (optional): trackpad gestures for switching desktops and
     Mission Control.
3. Click **Restart RemoteMac**; Screen Recording only takes effect after a restart. RemoteMac
   reopens as the Host by itself.
4. Leave **Start the Host at login** checked if you want the Mac reachable after a restart.

The Host lives in the **menu bar**. Its window shows the **pairing secret** (click it to copy);
you'll need it once on each Controller.

### On the Mac you sit at (Controller)

1. Open RemoteMac and choose **Controller**.
2. Pick the Host from the list. Hosts appear under their Mac's name.
3. Paste the Host's pairing secret and click **Connect**. The secret is remembered, and paired
   Hosts show **✓ Paired** from then on.

A session window opens with the remote screen scaled to fit. Close it to disconnect.

## Using RemoteMac

- **Mouse, keyboard and shortcuts:** while the session window is in front, keyboard shortcuts
  such as ⌘Tab and ⌘Space go to the Host. Click another window on your own Mac to get them
  back. Held keys are released automatically when you switch away.
- **Trackpad:** two-finger scrolling feels the same as it does locally. Three/four-finger
  swipes switch desktops and open Mission Control on the Host (needs the Automation permission
  and the Host's "Move left/right a space" and "Mission Control" shortcuts enabled in System
  Settings › Keyboard › Keyboard Shortcuts).
- **Clipboard:** plain text you copy on either Mac can be pasted on the other.
- **Audio:** the Host's sound plays on the Controller.
- **Privacy:** the Host only records its screen while a Controller is connected, so the
  macOS screen-recording indicator is off when nobody is watching.

### The Host's menu bar menu

| Item | What it does |
|---|---|
| Status | Waiting, connected, or paused |
| Room code | Shown when using a relay; click to copy |
| Copy pairing secret | Copies the secret for a new Controller |
| Allow remote control | Pause or resume the Host |
| Refresh room code | New room code; the old one stops working (relay only) |
| Regenerate pairing secret… | New secret; every Controller must enter it again |
| Permissions… | Reopens the permission guide |
| Launch at login | Start the Host automatically |
| Switch to Controller… | Stop being a Host on this Mac |

## Connecting over the internet

On your local network nothing needs to be set up. To connect across networks, run the small
relay server included in this repository on a machine both Macs can reach (a cheap VPS is
enough). The relay only forwards encrypted data; it can't see the screen or the input.

1. On the server: `python3 server/remotemac-relay.py 7777`, and open TCP port 7777. A systemd
   unit is provided in [`server/remotemac-relay.service`](server/remotemac-relay.service).
2. On **both** Macs, open **Settings…**, set **Connect over** to **Relay server**, enter the
   relay address (for example `your-relay-host:7777`) and click **Restart RemoteMac**. A
   `~/.remotemac/relay.conf` containing the address also works
   (see [`server/relay.conf.example`](server/relay.conf.example)).
3. Open RemoteMac. The Host shows a 6-character **room code**; enter it on the Controller
   together with the pairing secret.

## Settings

Open **RemoteMac ▸ Settings…** (⌘,), or **Settings…** in the Host's menu bar menu. Most people
don't need to change anything. Changes are saved at once; most take effect after you click
**Restart RemoteMac**.

| Setting | Effect |
|---|---|
| Open RemoteMac as | Ask every time, or skip the role picker and start as Host or Controller |
| Connect over | Local network, or a relay server at `host:port` (replaces `relay.conf`) |
| Fixed pairing secret | A fixed secret for both Macs instead of the generated one; use a long random value |
| Scroll speed | Host: scroll speed multiplier (default `1`) |
| Video bitrate / Maximum resolution over a relay | Host: default 7 Mbps at native resolution |
| Lower the bitrate automatically | Host: reduce the bitrate when the connection struggles |
| Fill the window height | Controller: fill the window height and pan at the edges instead of fitting the whole screen |
| Smoother video | Controller: smoother video at the cost of 25–160 ms extra latency |

Each setting can also be set with an environment variable, which wins over the Settings
window (the window then shows it as read-only). For example
`open --env REMOTEMAC_SMOOTH=1 -a RemoteMac`, or `launchctl setenv REMOTEMAC_SMOOTH 1` to apply
it to every launch (including at login).

| Variable | Effect |
|---|---|
| `REMOTEMAC_ROLE` | `host` or `client`: skip the role picker |
| `REMOTEMAC_LAN` | `1`: ignore any relay configuration and use the local network |
| `REMOTEMAC_RELAY` | `host:port` of your relay |
| `REMOTEMAC_SECRET` | A fixed pairing secret for both Macs |
| `REMOTEMAC_SCROLL_SCALE` | Host: scroll speed multiplier |
| `REMOTEMAC_FILL_HEIGHT` | Controller `1`: fill the window height and pan at the edges |
| `REMOTEMAC_SMOOTH` | Controller `1`: smoother video with extra latency |
| `REMOTEMAC_WAN_BITRATE`, `REMOTEMAC_WAN_MAXDIM` | Host: video bitrate (bps) and maximum long side (pixels) over the relay |
| `REMOTEMAC_ADAPTIVE` | Host `1`: lower the bitrate automatically when the connection struggles |
| `REMOTEMAC_KEEP_AWAKE` | Host `0`: let the Mac idle-sleep (default `1`: keep it and its display awake) |

## Troubleshooting

- **The Controller connects but shows no picture:** on the Host, open **Permissions…** from the
  menu bar and check Screen Recording, then restart RemoteMac.
- **"Wrong pairing secret":** copy the secret again from the Host window. Regenerating it on the
  Host invalidates every Controller.
- **The Host isn't in the list:** both Macs must be on the same network, and the Host must have
  **Allow remote control** turned on.
- **Video feels laggy over the relay:** in **Settings…** on the Host, lower the video bitrate
  (for example to 4 Mbps) or the maximum resolution (for example to 1920 pixels).

## Security

- Every connection is end-to-end encrypted (ChaCha20-Poly1305) and both sides prove they know
  the pairing secret before anything else happens. Without the secret, a device on your network
  or on the relay can't connect, inject input or disconnect you.
- The pairing secret never leaves your Macs. The relay sees only encrypted data.
- Only run the Host on Macs you own, and treat the pairing secret like a password.

Details: [docs/security.md](docs/security.md).

> RemoteMac uses some undocumented macOS APIs (input injection and gesture handling), so it
> can't be distributed through the Mac App Store. It's a personal project provided as-is,
> without warranty.

## Development

RemoteMac is written in Swift with AppKit, ScreenCaptureKit, VideoToolbox and
Network.framework, and has no third-party dependencies. English is the development language.

```sh
brew install xcodegen
xcodegen generate
xcodebuild test -project RemoteMac.xcodeproj -scheme RemoteMac -destination 'platform=macOS'
```

Building, the architecture, testing, localization and releasing are covered in
[docs/development.md](docs/development.md).

## License

[MIT](LICENSE) © 2026 Lucas.

Based on [ZhiKong](https://github.com/gityuantao/zhikong) by White, also MIT-licensed.

---

## 中文简介

**RemoteMac**(源自 [直控 / ZhiKong](https://github.com/gityuantao/zhikong))是一个原生 macOS 远程桌面 app:
用一台 Mac 控制另一台,局域网与外网(经自建中转)都可用,所有连接强制端到端加密并双向认证。
界面支持简体中文与英文,跟随系统语言。

使用方法:两台 Mac 都安装后,被控的那台选「被控端」并按引导授权;操控的那台选「控制端」,
在列表里选中被控端、粘贴其窗口上显示的配对口令即可连接。详细说明见上方英文文档。
