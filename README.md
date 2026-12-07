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

A low-latency, native macOS remote-desktop app: one Mac controls another over LAN or
the internet, with end-to-end encryption. Built from scratch with ScreenCaptureKit,
VideoToolbox (HEVC), and Network.framework — no third-party SDKs.

> Single app, two roles: the **Controller** drives, the **Host** shares its screen and accepts
> input. Available in English and Simplified Chinese (follows the system language).
> Forked from [gityuantao/zhikong](https://github.com/gityuantao/zhikong) (*直控 / ZhiKong*).

**Download:** grab the notarized `RemoteMac-x.y.z.zip` from
[Releases](https://github.com/lictl/remote-mac/releases), unzip, and move `RemoteMac.app` to
Applications.

---

## ⚠️ Status & honest disclaimers

- **Personal project, provided as-is.** No warranty, no support guarantees (MIT). It works
  well for the author's own use; it has not been hardened for hostile/multi-tenant deployment.
- **Uses private/undocumented Apple APIs** (low-level CoreGraphics event injection and the
  CGS gesture path used for Mission Control / Spaces swipes). As a result it will **not pass
  Mac App Store review** — it is intended for self-build or Developer-ID / notarized
  distribution only.
- **Remote control is powerful.** Only run the Host on machines you own and control. Treat the
  room code and pairing secret like credentials.
- **Security rests on the pairing secret** — see [Security model](#security-model). The in-app
  generated secret is strong (~99 bits); a custom `REMOTEMAC_SECRET` is only as strong as you make it.
  There is no per-connection "allow this person?" prompt yet (the Host gates service behind an
  *"允许远程控制"* toggle).

---

## Features

- **Native HEVC pipeline** — ScreenCaptureKit capture → VideoToolbox hardware HEVC encode
  (Apple's ultra-low-latency settings) → `AVSampleBufferDisplayLayer`. Frames are displayed as
  soon as they're decoded (an optional jitter buffer is available).
- **Latency-first pacing** — the Controller acknowledges every frame. While frames are waiting
  too long in flight (Wi-Fi or relay queueing), the Host skips *encoding* new frames instead of
  piling them into the send buffer, so latency doesn't build up during fast motion such as
  dragging a window. The Host logs the measured video round trip every 5 s (`[RemoteMac][latency]`).
- **LAN with no server** — each Host advertises itself over Bonjour under its Mac's name. The
  Controller lists every Host it finds. Pick one and paste that Host's pairing secret once; the
  Controller remembers it per Host in the Keychain, and paired Hosts show "✓ 已配对". It only
  connects to the Host you picked.
- **Internet via your own relay** — a tiny Python relay (`server/`) you host; the app ships
  with **no built-in relay address** (you point it at yours).
- **Always-on, authenticated end-to-end encryption** — a mutual challenge-response handshake per
  connection, per-session per-direction ChaCha20-Poly1305 keys, counter nonces (anti-replay).
  The same protocol on LAN and over the relay; the relay only ever sees ciphertext.
- **In-app pairing** — the Host generates a strong pairing secret on first run (Keychain);
  regenerate it to revoke every paired Controller.
- **Refreshable 6-char room code** — random, unambiguous alphabet (no `0/O/1/I/L`); regenerate
  on demand so the old code dies immediately.
- **Peer presence** — the relay reports whether the other end is online, so you get
  *"Host offline"* instead of a black screen.
- **Audio** — system audio captured via ScreenCaptureKit, AAC-compressed (~128 kbps).
- **Clipboard sync** — bidirectional plain-text, over the same encrypted channel.
- **Adaptive bitrate** (opt-in) — client reports received FPS; the Host runs a protective
  AIMD controller to back off under congestion.
- **Fast recovery** — the client requests an instant keyframe when it can't decode (mid-stream
  join, loss); the Host forces one for new viewers; capture auto-restarts with backoff if
  ScreenCaptureKit dies (display deep-sleep, logout), so the resident Host heals itself.
- **Screen recorded only while a Controller is connected**: capture starts when a Controller
  authenticates and stops 5 s after it leaves, so macOS's screen-recording indicator is off
  while the Host is idle.
- **Always-on Host in the menu bar** — the Host role is remembered and can launch at login.
  It runs as a menu bar app (no Dock icon) showing status, room code, copy pairing secret,
  pause/resume, refresh code, permissions and quit.
- **Input passthrough** — mouse, keyboard, scroll, and Mission Control / Spaces gestures.
  Trackpad scrolling is forwarded as continuous scroll events with gesture and momentum phases,
  so the Host doesn't accelerate it a second time. Mouse-wheel scrolling is sent in lines.
  Held keys and mouse buttons are released when a session ends or the Controller window loses
  focus, so nothing stays stuck on the Host.
- **~109 unit tests** covering the handshake/crypto, framing, codecs, layout, and config parsing,
  plus opt-in socket-level integration tests (see [Tests](#tests)).

## Screenshots

<p align="center">
  <img src="assets/screenshots/role-picker.png" alt="Pick a role on launch" width="380">
  &nbsp;&nbsp;
  <img src="assets/screenshots/host.png" alt="Host window" width="380">
</p>

<p align="center"><em>Left: pick a role on launch. Right: the Host (被控端) window — remote code, refresh, and the “允许远程控制” toggle.</em></p>

> Controller session view (控制端 viewing the remote screen): screenshot to be added.

## How it works

```
                Controller (控制端)                       Host (被控端)
            ┌────────────────────────┐              ┌────────────────────────────┐
            │ decode + display       │   video/     │ ScreenCaptureKit capture    │
            │ (AVSampleBufferLayer)   │◀── audio ────│  → VideoToolbox HEVC encode │
            │                        │   (HEVC/AAC) │  → AAC audio                │
            │ capture input/gestures │── input ────▶│ inject via CGEvent          │
            │ clipboard ⇄            │   clipboard  │ clipboard ⇄                 │
            └───────────┬────────────┘              └──────────────┬──────────────┘
                        │       ChaCha20-Poly1305 (E2E)            │
                        └──────────────┬───────────────────────────┘
                       LAN (Bonjour)   │   or   WAN via your relay (opaque bytes)
                                  ┌─────┴─────┐
                                  │  relay    │  sees only: 4-byte length prefix,
                                  │ (Python)  │  room code, ciphertext. Cannot decrypt.
                                  └───────────┘
```

All streams share one length-prefixed connection and are demuxed by a 4-byte magic:
`ZKV1` video · `ZKA1` audio · `ZKC1` clipboard · `ZKFB` fps feedback · `ZKKR` keyframe request,
all inside encrypted v2 `DATA` frames; the relay's own plaintext frames are `ZKRL` presence and `ZKRX` reject.

## Requirements

- **macOS 14 (Sonoma) or later**, Apple Silicon recommended.
- **Xcode 15+** (macOS 14 SDK).
- **[XcodeGen](https://github.com/yonaskolb/XcodeGen)** — `brew install xcodegen`.

## Build & run

```sh
xcodegen generate
xcodebuild -project RemoteMac.xcodeproj -scheme RemoteMac \
           -configuration Debug -derivedDataPath build build
open build/Build/Products/Debug/RemoteMac.app
```

> **Signing:** `project.yml` signs with the project's *Developer ID Application* certificate
> (team `792V9HMJW3`). Without it, sign ad-hoc by appending
> `CODE_SIGN_IDENTITY="-" DEVELOPMENT_TEAM=""` to the `xcodebuild` command. macOS then treats
> each rebuild as a new app, so permissions have to be granted again.

## Releasing

Push a version tag and [`release.yml`](.github/workflows/release.yml) does the rest. It runs
the tests, builds a universal Release, signs it with Developer ID (hardened runtime and a
secure timestamp), notarizes and staples it, and publishes `RemoteMac-x.y.z.zip` plus a
SHA-256 checksum as a GitHub Release:

```sh
git tag v1.2.3 && git push origin v1.2.3
```

The same pipeline runs locally with `scripts/release.sh`; see the header of that script for the
environment variables. The workflow needs these repository secrets:

| Secret | What |
|---|---|
| `MACOS_CERT_P12` / `MACOS_CERT_PASSWORD` | Developer ID Application certificate + key (base64 `.p12`) and its password |
| `NOTARY_KEY_P8` / `NOTARY_KEY_ID` / `NOTARY_ISSUER_ID` | App Store Connect API key (base64 `.p8`), key ID, issuer ID |

The workflow warns when the certificate has fewer than 90 days left. Apple currently issues
Developer ID certificates for about a year, so expect to renew annually. Run
`scripts/developer-id.sh status` to list the team's certificates and their expiry dates. To renew:

- **Automated:** `ASC_INDIVIDUAL=1 ASC_KEY_ID=… scripts/developer-id.sh renew`. It creates a key
  and CSR, submits the CSR through the App Store Connect API (fastlane), downloads the certificate,
  and imports it and updates the CI secrets. Apple lets only the **Account Holder** create
  Developer ID certificates, so this needs the Account Holder's *individual* API key; a team
  key is refused.
- **Manual:** `scripts/developer-id.sh csr`, upload the request in the Apple Developer portal,
  then `scripts/developer-id.sh install <downloaded .cer>`.

Builds that are already notarized keep working after the certificate expires.

Launch the app and pick a role, or skip the picker with an env var:

```sh
REMOTEMAC_ROLE=host   open -n build/Build/Products/Debug/RemoteMac.app   # run as Host
REMOTEMAC_ROLE=client open -n build/Build/Products/Debug/RemoteMac.app   # run as Controller
```

**Permissions** (Host machine): *Screen Recording*, *Accessibility* (input injection), and
optionally *Automation → System Events* (Mission Control / Spaces gestures). Choosing the Host
role opens a permission guide with a status for each permission and a button that jumps to the
right System Settings pane. Screen Recording only takes effect after a restart: use the
guide's **Restart RemoteMac** button or the system's "Quit & Reopen". The app comes back as Host
and continues where it left off.

## LAN vs. internet (relay)

- **Pairing (both modes):** the Host window shows a **配对口令** (pairing secret). On first
  connect, paste it into the Controller's connect window; after a successful connection it is
  saved in the Controller's Keychain. Click **重新生成** on the Host to revoke all Controllers.
- **LAN:** no server. The Controller's connect window lists the Hosts on the network by Mac name.
  Secrets are remembered per Host name, so renaming a Host Mac means pasting its secret once more.
- **Internet:** run the relay on a server both machines can reach, then point the app at it.
  The relay must be the current `server/remotemac-relay.py` (protocol v2); older relays reject v2 apps.

```sh
# on your server
python3 server/remotemac-relay.py 7777
# (or install server/remotemac-relay.service as a systemd unit for auto-start)
```

Then on **both** Macs, either set env vars or create `~/.remotemac/relay.conf`
(see [`server/relay.conf.example`](server/relay.conf.example)):

```
your-relay-host:7777
```

An optional second field sets a fixed pairing secret instead of the in-app one (for unattended
setups); it must be identical on both Macs and long and random.

## Configuration (environment variables)

| Variable | Meaning |
|---|---|
| `REMOTEMAC_ROLE` | `host` or `client` — skip the role picker |
| `REMOTEMAC_LAN` | `1` — force LAN (Bonjour), ignore any relay config |
| `REMOTEMAC_RELAY` | `host:port` — relay address (unset ⇒ LAN) |
| `REMOTEMAC_SECRET` | fixed pairing secret, overriding the in-app (Keychain) one; **never sent to the relay**. Compared case-insensitively, ignoring spaces and `-` |
| `REMOTEMAC_ROOM` | fixed room code (testing; default is dynamic) |
| `REMOTEMAC_ADAPTIVE` | `1` — enable adaptive bitrate |
| `REMOTEMAC_WAN_BITRATE` / `..._MAXDIM` / `..._KEYFRAME` / `..._BITRATE_MAX` | encoder tuning for WAN |
| `REMOTEMAC_AUDIO_PCM` | `1` — disable AAC, send uncompressed audio |
| `REMOTEMAC_SCROLL_SCALE` | scroll speed multiplier on the Host (default `1` = same feel as the Controller's trackpad) |
| `REMOTEMAC_FILL_HEIGHT` | `1` (Controller) — fill the window height and pan at the left/right edges instead of fitting the whole screen in the window |
| `REMOTEMAC_SMOOTH` | `1` (Controller) — use the 25–160 ms jitter buffer instead of display-on-decode (smoother video, more latency) |

Precedence: env vars > `~/.remotemac/relay.conf` > LAN default.

## Security model

Protocol v2 (see `Sources/Shared/SecureChannel.swift`):

- **Pairing secret.** The Host generates `XXXXX-XXXXX-XXXXX-XXXXX` (20 chars from a 31-letter
  alphabet, ~99 bits) and keeps it in the Keychain; the Controller stores it after the first
  successful connection. `REMOTEMAC_SECRET` / `relay.conf` field 2 override it. Encryption can no
  longer be turned off, and the old "key derived from the room code" fallback is gone.
- **Authenticated handshake per connection.** Client → `HELLO(nonceC)`, Host →
  `CHALLENGE(nonceH, HMAC("H"…))`, Client → `CONFIRM(HMAC("C"…))`. The Client checks the Host's
  MAC before it reveals its own. Until `CONFIRM` checks out, a connection cannot inject input
  and cannot replace the current session. A Host that sees a wrong secret drops the connection.
- **Session keys.** HKDF from the secret and both nonces, one key per direction, so every
  session has fresh keys. Data frames use ChaCha20-Poly1305 with a strictly increasing 64-bit
  counter as the nonce. Replayed or reordered frames are rejected within a session, and frames
  recorded in an older session cannot be opened. Gaps (the relay dropping video frames) are allowed.
- **Relay admission.** The relay handshake carries a room token derived from the secret. The
  relay remembers the Host's token for each room (in memory, 7 days after last use), so while the
  Host is briefly offline nobody else can take its place or kick the waiting Controller. If the
  token doesn't match, the relay sends a `ZKRX` reject and closes the connection, without
  evicting anyone. On a room no Host has used yet, the Host's token beats a waiting Controller's,
  so a mis-paired Controller can't lock the Host out. The relay never forwards relay-control-looking
  frames from a peer. The token cannot be turned into session keys, and the relay still sees
  only ciphertext. Regenerating the pairing secret also rotates the room code.
- **Why not TLS:** the relay forwards and drops *whole frames*, and a Controller can join
  mid-stream. TLS records are chained, so the relay could neither drop them nor let a peer start
  mid-stream.
- **Limits:** a short custom secret can be guessed offline, either from a recorded `CHALLENGE`
  (by someone posing as a Controller) or from the plaintext room token (by anyone on the network
  path to the relay). Use the generated secret or a long random one. The relay connection
  itself is not TLS, so an on-path attacker can replay the token to get into the room and
  disrupt it (denial of service, not access). Someone who learns a *new* room code before the
  Host first uses it could squat it; the Host then shows "远控码被占用", and refreshing fixes it.
  No PAKE yet, and no per-connection "allow?" prompt on the Host.

## Project layout

```
Sources/App      entry point, role picker, String Catalogs (Localizable / InfoPlist .xcstrings)
Sources/Host     capture, HEVC encode, audio, input injection, server
Sources/Client   connection, decode/display, input & gesture capture
Sources/Shared   wire protocol, crypto, codecs, RelayConfig/RoomCode
Tests            unit tests
server           remotemac-relay.py (asyncio relay) + systemd unit + relay.conf.example
scripts          release.sh (build/sign/notarize), developer-id.sh (certificate), app icon
project.yml      XcodeGen project definition
```

**Localization:** English is the development language. Every UI string is
`String(localized: "…")` with a Simplified Chinese translation in `Sources/App/Localizable.xcstrings`.
`LocalizationTests` fails if a string is missing its translation or a catalog entry goes unused.

## Tests

```sh
xcodebuild test -project RemoteMac.xcodeproj -scheme RemoteMac -destination 'platform=macOS'
```

Socket-level integration tests (real `HostServer` ↔ `ClientConnection` over Bonjour and over a
local relay) are skipped by default. To run them:

```sh
TEST_RUNNER_REMOTEMAC_NET_TESTS=1 TEST_RUNNER_REMOTEMAC_RELAY_SCRIPT=$PWD/server/remotemac-relay.py \
  xcodebuild test -project RemoteMac.xcodeproj -scheme RemoteMac -destination 'platform=macOS'
```

## License

[MIT](LICENSE) © 2026 Lucas.

Based on [ZhiKong](https://github.com/gityuantao/zhikong) by White, also MIT-licensed.

---

## 中文简介

**RemoteMac**(源自 [直控 / ZhiKong](https://github.com/gityuantao/zhikong))是一个原生 macOS 远程桌面 app,界面支持简体中文与英文(跟随系统语言):用一台 Mac 远程控制另一台,局域网与外网都可用,端到端加密。
全程自研(ScreenCaptureKit 采集 + VideoToolbox HEVC 硬编 + Network.framework 传输),不依赖任何第三方 SDK。

单 app、启动选角色:**控制端**操控、**被控端**共享屏幕并接受输入。局域网零配置(Bonjour 自动发现);
外网需要你**自建**一台中转(见 `server/`),app 不内置任何中转地址。所有会话**强制端到端加密并双向认证**:
被控端首次运行生成**配对口令**(存钥匙串),控制端首次连接时粘贴一次;口令**绝不发给中转**,
中转只能看到密文、房间码与由口令派生的房间令牌。

> 注意:本项目使用了部分私有/未公开的 Apple API(手势注入等),**大概率无法上架 Mac App Store**,适合自行编译或
> 开发者 ID 公证分发;且属个人项目,按现状提供、不作担保。务必只在你自己拥有控制权的机器上运行被控端。
