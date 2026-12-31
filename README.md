<!-- SWizardNeo: macOS Nintendo Switch file transfer and game installer with MTP file manager, DBIbackend USB install, FTP wireless install and Hekate USB one-click Atmosphere pack upgrade. Keywords: macOS, Nintendo Switch, file transfer, MTP, DBI, DBIbackend, FTP, Hekate, Atmosphere, NSP, NSZ, XCI, XCZ, Apple Silicon. -->

<div align="center">
  <img src="Assets/logo.png" width="120" alt="SWizardNeo logo" />
  <h1>SWizardNeo</h1>
  <p><b>The all-in-one macOS file-transfer and game-install tool for Nintendo Switch — MTP, DBIbackend, FTP and Hekate USB in one app.</b></p>
</div>

[English](README.md) · [简体中文](README.zh-Hans.md) · [繁體中文](README.zh-Hant.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Français](README.fr.md) · [Español](README.es.md) · [हिन्दी](README.hi.md) · [العربية](README.ar.md) · [Deutsch](README.de.md) · [Italiano](README.it.md) · [Português](README.pt.md) · [Nederlands](README.nl.md) · [Русский](README.ru.md)

<div align="center">
<h2>One app for everything between your Mac and your Switch.</h2>
<p><b>Connect · Transfer files · Install games · Upgrade Atmosphere packs</b></p>
<p>No more juggling tools. SWizardNeo connects your Mac to your Switch, manages every file, installs your games, and upgrades your Atmosphere pack — all in one place.</p>
</div>


## Highlights

- **Four connection modes** in one app — one of them always works
- Drag & drop `.nsp` / `.nsz` / `.xci` / `.xcz`, install queue with retry
- Live transfer speed and time remaining
- Clean cancel — the Switch is never left waiting
- Device info: model, firmware, Atmosphere & hekate versions, storage usage

![Device info](docs/screenshots/device-info.png)

## Four transfer modes

### MTP — full file manager

Browse every DBI storage partition (SD card, internal storage, installed games, saves, album, cartridge): upload, download, rename, delete, create folders. Drag a game onto the **5 / 6 install entries** to install it. Works on Apple Silicon + macOS Tahoe where other MTP tools fail; asks for your admin password once per connection.

- On the Switch: DBI → **Run MTP responder**

![MTP](docs/screenshots/mtp.png)

### DBIbackend — fastest USB install

Drag games in and install over USB, with queue, retry and auto-reconnect. No admin password needed.

- On the Switch: DBI → **Run DBI backend**

![DBIbackend](docs/screenshots/dbibackend.png)

### FTP — wireless install

Install over Wi-Fi, no cable. Save device profiles (name + address) for multiple Switches and pick one from the list.

- On the Switch: DBI → **Start FTP**

<!-- Screenshot placeholder: docs/screenshots/ftp.png -->
<!-- ![ftp](docs/screenshots/ftp.png) -->

_Screenshot coming soon._

### Hekate USB — one-click pack upgrade

The SD card mounts as a drive: manage files without removing the card, or upgrade your Atmosphere pack in one click with a preview first — `switch`, `Nintendo` and `emuMMC` are kept, cheats are merged. The pack folder must contain `atmosphere` and `bootloader`. Safe-eject when done, no admin password.

- On the Switch: hekate → **Tools → USB Mass Storage → SD Card**

![Hekate USB](docs/screenshots/hekate-usb.png)

![One-click upgrade](docs/screenshots/upgrade.png)

## Languages

14 languages, auto-detected from macOS and switchable in the top-right corner (Arabic is RTL):

English · 简体中文 · 繁體中文 · 日本語 · 한국어 · Français · Español · हिन्दी · العربية (RTL) · Deutsch · Italiano · Português · Nederlands · Русский

![Languages](docs/screenshots/languages.png)

## Build & install

Requires macOS 15 or later (Apple Silicon). The downloaded app needs no Homebrew or other dependencies — MTP libraries are bundled. Building from source requires Xcode and Homebrew dependencies.

Clone the repository, install the dependencies, then build:

```bash
git clone https://github.com/SSStingg/SWizardNeo.git
cd SWizardNeo
brew install libusb libmtp pkg-config
./Build-SWizardNeo.command
```

The script builds the app, installs it to `/Applications`, and launches it.

- First FTP connection: macOS asks for local-network permission — click Allow.
- If macOS blocks the first launch of a downloaded copy, run `xattr -dr com.apple.quarantine /Applications/SWizardNeo.app` (the build script already clears quarantine for self-built installs).

### Troubleshooting (fresh Mac)

- **`brew: command not found`** — Homebrew itself is not installed yet. Install it, then load it into your shell:
  ```bash
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> ~/.zprofile
  eval "$(/opt/homebrew/bin/brew shellenv)"
  ```
- **`git` asks to install developer tools, or `invalid developer directory` / license errors** — install **Xcode** from the App Store (Command Line Tools alone are not enough: the build script and MTP mode use `/Applications/Xcode.app`), open it once, then run:
  ```bash
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  sudo xcodebuild -license accept
  xcodebuild -runFirstLaunch
  ```
  If `swift build` complains about the Swift tools version, update Xcode in the App Store (Xcode 16 or later).
- **`libmtp.h` / `libusb.h` file not found** — the dependencies are missing, or Homebrew is not the native Apple Silicon one (MTP mode looks in `/opt/homebrew`). Check `which brew` prints `/opt/homebrew/bin/brew` and `uname -m` prints `arm64` (not a Rosetta terminal), then:
  ```bash
  brew install libusb libmtp pkg-config
  pkg-config --modversion libusb-1.0 libmtp
  ```
- **`Permission denied` running the build script** (e.g. downloaded as a zip):
  ```bash
  chmod +x Build-SWizardNeo.command scripts/build-app.sh scripts/bundle-dylibs.sh
  ```
- **Build fails but shows no error** — the script builds quietly; run it verbosely to see the real error:
  ```bash
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build -c release 2>&1 | grep -E 'error:' | head -30
  ```
- **Installing to `/Applications` fails** — quit the running SWizardNeo first and build from an admin account. Do not use `sudo ./Build-SWizardNeo.command` (root-owned build files break later builds).
- **FTP cannot connect and no permission prompt appeared** — allow it manually: System Settings → Privacy & Security → Local Network → enable SWizardNeo.

## Changelog

### v1.0.7

- Reliability and safety fixes: upgrade staging errors are no longer mistaken for completion, file replacement is rollback-safe, and backup integrity is verified beyond the folder name.
- Cancellation is now explicit and works during large-folder expansion and Hekate pack merging, in every language.
- Large folder expansion and cross-volume copies run in the background, so the UI stays responsive.
- FTP hardening: response line cap, interrupted-read retry, and data-connection address fallback.
- External processes get timeouts; reconnect failures use the reconnect budget instead of failing the install.
- Completed missing localization keys across all 14 languages.
- UI synced with the web version: removed the duplicate mode row, slimmer mode cards, highlighted SD install entry, centered Title Mode banner, shorter default window.

### v1.0.6

- Fixed transfer speed dropping to zero during fast DBI/MTP installs.
- Resetting an install can no longer disconnect a newly started session.
- FTP cancellation is checked during send/receive to avoid writing to a reused socket.

### v1.0.5

- Upgrade safety: resume/rollback now verify the SD card identity, so swapping cards mid-dialog can no longer delete files on the wrong card.
- Aborting an upgrade keeps the staging folder and journal if restoring cheats fails, instead of deleting the only copy.
- Missing-backup and journal-write failures are reported honestly and stop before deleting the old pack.
- Privileged MTP helper hardening: strict install manifest validation, private staging permissions, zombie cleanup, symlink-safe daemon log.
- Self-update uses atomic replacement; the app never disappears mid-update.
- Dead code removed (unused MTP/HTTP/IOUSB paths); upload notices no longer show as red errors; language switching keeps window state.

### v1.0.4

- MTP works out of the box: helpers are prebuilt and libusb/libmtp are bundled, no Homebrew needed.
- One-click Atmosphere upgrade rebuilt around a staging folder: new pack is copied and verified on the card before anything old is removed, with a 6-step progress window.
- Interrupted upgrades can resume after reconnecting the cable; interruption prompts explain the likely cause, and slow cards are waited on instead of timed out.
- Upgrade dialogs are centered in the main window.


## Credits

Special thanks to the upstream project [Flagrare/swizard](https://github.com/Flagrare/swizard) and its author **Flagrare** — SWizardNeo is a modified version based on their work. Thank you! Maintained by **SSStingg**.

## License

[GNU General Public License v3.0](LICENSE). Upstream portions by Flagrare remain under the [MIT License](LICENSE-MIT).
