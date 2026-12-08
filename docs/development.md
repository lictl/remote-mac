# Developing RemoteMac

## Conventions

**English is the development language.** Code, identifiers, comments, log messages, commit
messages, documentation and the source text of UI strings are written in English. Simplified
Chinese exists only as a translation in the String Catalogs (see [Localization](#localization)).

Much of the code inherited from ZhiKong still has Chinese comments and log messages. Translate
them to English when you touch that code; new code is English only.

### Commit messages

Release notes are built from commit subjects, so subjects follow
[Conventional Commits](https://www.conventionalcommits.org):

```text
type(scope): description
```

| Type | Use for | In the release notes |
|---|---|---|
| `feat` | Something new a user can see or use | **New** |
| `fix` | A bug fix | **Fixes** |
| `perf` | Faster, or uses less | **Performance** |
| `revert` | Undoing an earlier commit | **Reverted** |
| `refactor`, `docs`, `test`, `build`, `ci`, `chore`, `style` | Internal work | Left out |

- The scope is optional, lower case, and names the area: `host`, `client`, `relay`, `ui`,
  `release`. For example: `fix(host): keep video flowing on a static screen`.
- A breaking change gets a `!` after the type or scope (`feat!: drop macOS 14 support`), or a
  `BREAKING CHANGE:` line in the body. It goes under **Breaking changes**, whatever its type.
- Write the description in the imperative, like a command: `add`, not `added` or `adds`. The
  release notes capitalize its first letter.
- Keep the subject within 72 characters, and wrap body lines at 72.
- Write it for the person reading the release notes: what changed for them, not which files
  changed.
- A PR's title follows the same rule, because a squash merge uses it as the subject.

The [Commit messages](../.github/workflows/commits.yml) workflow checks new commits and PR titles
on `main` with `scripts/check-commits.sh`. Merge commits, `Revert "…"` subjects that git writes,
and `fixup!`/`squash!` commits are allowed. To check each commit as you write it, turn on the
hook once per clone:

```sh
git config core.hooksPath .githooks
```

Commits from before this rule don't follow it. The release notes sort those by their first word:
`Add …` goes under **New**, `Fix …` under **Fixes**, and anything else under **Other changes**.

## Requirements

- macOS 14 (Sonoma) or later, Apple Silicon recommended.
- Xcode 16 or later (XcodeGen's project format doesn't open in Xcode 15).
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`.
- To preview release notes: [git-cliff](https://git-cliff.org) (`brew install git-cliff`).
- For releases only: the Developer ID certificate and fastlane (`brew install fastlane`, used
  for certificate renewal).

## Build and run

The Xcode project is generated from `project.yml` and isn't checked in.

```sh
xcodegen generate
xcodebuild -project RemoteMac.xcodeproj -scheme RemoteMac \
           -configuration Debug -derivedDataPath build build
open build/Build/Products/Debug/RemoteMac.app
```

`project.yml` signs with the project's Developer ID Application certificate (team
`792V9HMJW3`). Without it, sign ad-hoc by appending `CODE_SIGN_IDENTITY="-" DEVELOPMENT_TEAM=""`
to the `xcodebuild` command. macOS then treats every rebuild as a new app, so the Host's
permissions have to be granted again after each build.

Skip the role picker while developing, for example to run a Host and a Controller on one Mac:

```sh
open --env REMOTEMAC_ROLE=host   -n build/Build/Products/Debug/RemoteMac.app
open --env REMOTEMAC_ROLE=client -n build/Build/Products/Debug/RemoteMac.app
```

Settings have no environment variables; these developer-only switches do:
`REMOTEMAC_ROLE` (above), `REMOTEMAC_ROOM` (fixed room code), `REMOTEMAC_AUDIO_PCM=1`
(uncompressed audio), `REMOTEMAC_WAN_KEYFRAME`, `REMOTEMAC_WAN_BITRATE_MIN` /
`REMOTEMAC_WAN_BITRATE_MAX` (adaptive bitrate bounds) and `REMOTEMAC_GESTURE_PROBE=1` (logs
raw trackpad gesture events). User-facing settings are listed in the [README](../README.md#settings).

## Tests

```sh
xcodebuild test -project RemoteMac.xcodeproj -scheme RemoteMac -destination 'platform=macOS' \
  CODE_SIGN_IDENTITY="-" DEVELOPMENT_TEAM=""
```

Socket-level integration tests (a real `HostServer` and `ClientConnection` over Bonjour and over
a local relay) are skipped by default so CI stays deterministic. Run them with:

```sh
TEST_RUNNER_REMOTEMAC_NET_TESTS=1 TEST_RUNNER_REMOTEMAC_RELAY_SCRIPT=$PWD/server/remotemac-relay.py \
  xcodebuild test -project RemoteMac.xcodeproj -scheme RemoteMac -destination 'platform=macOS' \
  CODE_SIGN_IDENTITY="-" DEVELOPMENT_TEAM=""
```

The unit-test host is the app itself; it stays inert under XCTest (no role is started).

CI ([`ci.yml`](../.github/workflows/ci.yml)) runs the unit tests on every push and pull request
to `main`, on `macos-latest`.

## Project layout

```
Sources/App      entry point, role picker, Settings window, lifecycle (login item, relaunch),
                 String Catalogs (Localizable / InfoPlist .xcstrings)
Sources/Host     capture, HEVC encode, audio, input injection, server,
                 menu bar, permission guide
Sources/Client   connection, Host discovery, decode/display, input & gesture capture
Sources/Shared   wire protocol, crypto, codecs, framing, pacing, settings and config
Tests            unit tests + opt-in network integration tests
server           remotemac-relay.py (asyncio relay), systemd unit, relay.conf.example
scripts          release.sh (build/sign/notarize), developer-id.sh (certificate), app icon
fastlane         App Store Connect API lanes used by developer-id.sh
docs             this file, security.md
project.yml      XcodeGen project definition
```

## Architecture

```
            Controller                                   Host
 ┌──────────────────────────┐                 ┌──────────────────────────────┐
 │ decode + display         │  video / audio  │ ScreenCaptureKit capture      │
 │ (AVSampleBufferDisplay-  │◀────────────────│  → VideoToolbox HEVC encode   │
 │  Layer, display on decode)│                 │  → AAC audio                  │
 │ input & gesture capture  │──── input ─────▶│ inject via CGEvent            │
 │ clipboard ⇄, frame acks  │◀── clipboard ──▶│ clipboard ⇄, send pacing      │
 └────────────┬─────────────┘                 └───────────────┬──────────────┘
              │      authenticated ChaCha20-Poly1305 (end to end)  │
              └───────────────────────┬───────────────────────────┘
                 LAN (Bonjour)        │        or internet via your relay
                                 ┌────┴────┐
                                 │  relay  │  forwards whole frames; sees only lengths,
                                 │ (Python)│  room code, room token and ciphertext
                                 └─────────┘
```

**Wire format.** Everything shares one TCP connection of 4-byte length-prefixed frames
(`StreamFramer`). The first byte of a frame is its type: handshake (`HELLO` / `CHALLENGE` /
`CONFIRM`) or encrypted `DATA` (see [security.md](security.md)). Inside `DATA`, payloads are
told apart by a 4-byte magic: `ZKV1` video, `ZKA1` audio, `ZKC1` clipboard, `ZKFB` fps feedback,
`ZKKR` keyframe request, `ZKAK` frame acknowledgement; input events use a 1-byte tag. The
relay's own plaintext frames are `ZKRL` (peer presence) and `ZKRX` (join rejected). The `ZK`
prefixes and the relay's `ZKRELAY` handshake line date from ZhiKong and are kept for protocol
stability.

**Latency.** The Controller shows each frame as soon as it's decoded ("Smoother video"
switches to a jitter buffer). It acknowledges every frame; `VideoPacer` on the Host skips
*encoding* new frames while the oldest unacknowledged frame has waited longer than the baseline
round trip plus 35 ms, so queues don't build up during fast motion. The encoder uses Apple's
ultra-low-latency settings. The Host logs the measured round trip every 5 s
(`[RemoteMac][latency]`).

**Capture.** ScreenCaptureKit runs only while an authenticated Controller is connected (plus a
5 s grace period), at up to 60 fps. When the screen is static, the last frame is re-sent as a
keyframe every 0.5 s so a newly joined Controller sees a picture immediately.

**Input.** Mouse and keyboard become `CGEvent`s on the Host. Trackpad scrolling keeps its
gesture and momentum phases, so the Host doesn't accelerate it a second time. Space switching
and Mission Control go through System Events. `HeldInputTracker` releases held keys and buttons
when a session ends or the Controller window loses focus.

**LAN discovery.** Each Host advertises `_remotemac._tcp` over Bonjour under its computer name.
The Controller lists them (`HostBrowser`) and stores one pairing secret per Host name in the
Keychain.

## Localization

English is the development language; Simplified Chinese is a full translation.

- Every user-visible string is `String(localized: "…")` with English source text.
- Translations live in `Sources/App/Localizable.xcstrings`; Info.plist strings (permission
  prompts) in `Sources/App/InfoPlist.xcstrings`.
- `LocalizationTests` fails when a string has no Chinese translation, when a catalog entry is no
  longer used, or when placeholder counts differ between languages.
- Interpolated values become `%@` keys, for example `"Connecting to “\(name)”…"` is the catalog
  key `Connecting to “%@”…`.

## Releasing

Push a version tag and [`release.yml`](../.github/workflows/release.yml) does the rest:

```sh
git tag v1.2.3 && git push origin v1.2.3
```

The workflow runs the tests, imports the certificate into a temporary keychain, builds a
universal Release, signs it with Developer ID (hardened runtime, secure timestamp), notarizes
and staples it, packs it into a DMG, which it also signs, notarizes and staples. It then
publishes `remote-mac-1.2.3.dmg` plus a SHA-256 checksum as a GitHub Release. A tag with a
suffix (`v1.2.3-beta.1`) becomes a pre-release. To build and notarize without publishing, run
the workflow manually (**Actions › Release › Run workflow**) with a version number; the DMG is
attached to the run as an artifact.

The release description is generated by `scripts/release-notes.sh` with git-cliff
(`cliff.toml`) from the [commit subjects](#commit-messages) since the previous release. Notes for
a stable release cover everything since the previous stable release, betas included. Notes for a
pre-release cover only what's new since the tag right before it. Every run shows the notes in its
summary, so a manual run is a preview. To preview them locally:

```sh
scripts/release-notes.sh v1.2.3 HEAD
```

To change the notes after a release is published, edit the release on GitHub.

### In-app updates

`UpdateController` uses [AppUpdater](https://github.com/mxcl/AppUpdater) (pinned in
`project.yml`) to read this repository's GitHub Releases. Builds from the Release configuration
check at launch and then once a day. Debug builds don't check automatically, but the
**Check for Updates…** menu item works in every build. The release layout is the contract, so
keep it when you change `release.sh` or `release.yml`:

- The asset is named `<repository name>-<version>.dmg`, so `remote-mac-1.2.3.dmg` (set by
  `ASSET_PREFIX` in `release.sh`). AppUpdater ignores ZIPs and other names.
- The DMG's top level holds exactly one app, `RemoteMac.app`. The `Applications` link is fine.
- The tag's version must be newer than the installed `CFBundleShortVersionString`. AppUpdater
  skips pre-releases and drafts.
- The new app must have the same Developer ID team, signing identifier and bundle ID as the
  installed one. That's why an ad-hoc Debug build can check for updates but can't install them.

AppUpdater can also require GitHub build-provenance attestations. That check needs every release
built from one fixed ref, but releases here come from tag pushes, so it is off.

The same pipeline runs locally:

```sh
VERSION=1.2.3 NOTARY_KEY_PATH=~/AuthKey_XXXXXXXXXX.p8 NOTARY_KEY_ID=XXXXXXXXXX \
  NOTARY_ISSUER_ID=… scripts/release.sh
```

If your keychain holds more than one Developer ID certificate, pick one with
`SIGN_IDENTITY=<SHA-1>` (from `security find-identity -v -p codesigning`).

Repository secrets used by the workflow:

| Secret | What |
|---|---|
| `MACOS_CERT_P12` / `MACOS_CERT_PASSWORD` | Developer ID Application certificate and key (base64 `.p12`) and its password |
| `NOTARY_KEY_P8` / `NOTARY_KEY_ID` / `NOTARY_ISSUER_ID` | App Store Connect API key (base64 `.p8`), its key ID and issuer ID |

The build version comes from the tag (`MARKETING_VERSION`) and the workflow run number
(`CURRENT_PROJECT_VERSION`).

## Signing certificate

Releases are signed with a Developer ID Application certificate whose private key lives in
`~/.remotemac-signing/` on the maintainer's Mac and, inside the encrypted `.p12`, in the CI
secrets. Apple currently issues these certificates for about a year; the release workflow logs
the expiry on every run and warns when fewer than 90 days remain. Builds that are already
notarized keep working after the certificate expires.

`scripts/developer-id.sh` handles the lifecycle:

| Command | What it does |
|---|---|
| `status` | Lists the team's Developer ID certificates and expiry dates (read-only, App Store Connect API) |
| `csr` | Creates a private key and a certificate signing request |
| `install <file.cer>` | Checks the certificate against the key, imports it into the login keychain and updates the two certificate secrets |
| `renew` | `csr` → submit through the App Store Connect API (fastlane) → download → `install` |

Apple only lets the **Account Holder** create Developer ID certificates. A team API key is
refused, so `renew` needs the Account Holder's individual API key:

```sh
ASC_INDIVIDUAL=1 ASC_KEY_ID=XXXXXXXXXX scripts/developer-id.sh renew
```

If Apple refuses, nothing changes. Renew manually instead: `scripts/developer-id.sh csr`, upload
the request at developer.apple.com › Certificates › **Developer ID Application** (G2 Sub-CA),
then `scripts/developer-id.sh install <downloaded .cer>`.

## Relay server

`server/remotemac-relay.py` is a single-file asyncio relay (Python 3.7+, no dependencies). It
pairs a Host and a Controller by room code, admits them by room token, forwards whole frames,
and drops video frames when a receiver falls behind (more than 1 MB queued). See
[security.md](security.md#relay) for its admission rules.
