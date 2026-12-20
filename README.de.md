<!-- SWizardNeo: macOS Nintendo Switch file transfer and game installer with MTP file manager, DBIbackend USB install, FTP wireless install and Hekate USB one-click Atmosphere pack upgrade. Keywords: macOS, Nintendo Switch, file transfer, MTP, DBI, DBIbackend, FTP, Hekate, Atmosphere, NSP, NSZ, XCI, XCZ, Apple Silicon. -->

<div align="center">
  <img src="Assets/logo.png" width="120" alt="SWizardNeo logo" />
  <h1>SWizardNeo</h1>
  <p><b>Das All-in-one-Tool für macOS: Dateien übertragen und Spiele auf der Nintendo Switch installieren — MTP, DBIbackend, FTP und Hekate USB in einer App.</b></p>
</div>

[English](README.md) · [简体中文](README.zh-Hans.md) · [繁體中文](README.zh-Hant.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Français](README.fr.md) · [Español](README.es.md) · [हिन्दी](README.hi.md) · [العربية](README.ar.md) · [Deutsch](README.de.md) · [Italiano](README.it.md) · [Português](README.pt.md) · [Nederlands](README.nl.md) · [Русский](README.ru.md)

<div align="center">
<h2>Eine App für alles zwischen Mac und Switch.</h2>
<p><b>Verbinden · Dateien übertragen · Spiele installieren · Atmosphere-Paket aktualisieren</b></p>
<p>Kein Werkzeugwechsel mehr. SWizardNeo verbindet deinen Mac mit der Switch, verwaltet alle Dateien, installiert deine Spiele und aktualisiert dein Atmosphere-Paket — alles an einem Ort.</p>
</div>


## Highlights

- **Vier Verbindungsmodi** in einer App — einer funktioniert immer
- `.nsp` / `.nsz` / `.xci` / `.xcz` per Drag & Drop, Installationswarteschlange mit Wiederholung
- Live-Übertragungsgeschwindigkeit und Restzeit
- Sauberer Abbruch — die Switch bleibt nie wartend hängen
- Geräteinfos: Modell, Firmware, Atmosphere- & hekate-Versionen, Speicherbelegung

![Device info](docs/screenshots/device-info.png)

## Vier Übertragungsmodi

### MTP — vollständiger Dateimanager

Alle DBI-Speicherpartitionen durchsuchen (SD-Karte, interner Speicher, installierte Spiele, Spielstände, Album, Modul): hochladen, herunterladen, umbenennen, löschen, Ordner anlegen. Spiel auf die **Installations-Einträge 5 / 6** ziehen, um es zu installieren. Läuft auf Apple Silicon + macOS Tahoe, wo andere MTP-Tools versagen; fragt pro Verbindung einmal nach dem Admin-Passwort.

- Auf der Switch: DBI → **Run MTP responder**

![MTP](docs/screenshots/mtp.png)

### DBIbackend — schnellste USB-Installation

Spiele hineinziehen und per USB installieren, mit Warteschlange, Wiederholung und Auto-Reconnect. Kein Admin-Passwort nötig.

- Auf der Switch: DBI → **Run DBI backend**

![DBIbackend](docs/screenshots/dbibackend.png)

### FTP — kabellose Installation

Per Wi-Fi installieren, ohne Kabel. Geräteprofile (Name + Adresse) für mehrere Switch-Konsolen speichern.

- Auf der Switch: DBI → **Start FTP**

<!-- Screenshot placeholder: docs/screenshots/ftp.png -->
<!-- ![ftp](docs/screenshots/ftp.png) -->

_Screenshot folgt._

### Hekate USB — Pack-Upgrade mit einem Klick

Die SD-Karte wird als Laufwerk gemountet: Dateien ohne Kartenentnahme verwalten oder das Atmosphere-Pack mit Vorschau per Klick aktualisieren — `switch`, `Nintendo` und `emuMMC` bleiben, Cheats werden zusammengeführt. Der Pack-Ordner muss `atmosphere` und `bootloader` enthalten. Sicheres Auswerfen, kein Admin-Passwort.

- Auf der Switch: hekate → **Tools → USB Mass Storage → SD Card**

![Hekate USB](docs/screenshots/hekate-usb.png)

![One-click upgrade](docs/screenshots/upgrade.png)

## Sprachen

14 Sprachen, automatisch aus macOS erkannt und oben rechts umschaltbar (Arabisch RTL):

English · 简体中文 · 繁體中文 · 日本語 · 한국어 · Français · Español · हिन्दी · العربية (RTL) · Deutsch · Italiano · Português · Nederlands · Русский

![Languages](docs/screenshots/languages.png)

## Bauen & installieren

Erfordert macOS 15 oder neuer (Apple Silicon), Xcode und Homebrew-Abhängigkeiten.

Repository klonen, Abhängigkeiten installieren, dann bauen:

```bash
git clone https://github.com/SSStingg/SWizardNeo.git
cd SWizardNeo
brew install libusb libmtp pkg-config
./Build-SWizardNeo.command
```

Das Skript baut die App, installiert sie in `/Applications` und startet sie.

- Erste FTP-Verbindung: macOS fragt nach lokaler Netzwerkberechtigung — Erlauben klicken.
- Blockiert macOS den ersten Start einer heruntergeladenen Kopie: `xattr -dr com.apple.quarantine /Applications/SWizardNeo.app` (bei selbst gebauter Installation entfernt das Skript die Quarantäne bereits).

### Fehlerbehebung (neuer Mac)

- **`brew: command not found`** — Homebrew selbst ist noch nicht installiert. Installieren und in die Shell laden:
  ```bash
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> ~/.zprofile
  eval "$(/opt/homebrew/bin/brew shellenv)"
  ```
- **`git` verlangt Entwicklertools, oder `invalid developer directory` / Lizenzfehler** — **Xcode** aus dem App Store installieren (nur Command Line Tools reichen nicht: Skript und MTP-Modus nutzen `/Applications/Xcode.app`), einmal öffnen, dann:
  ```bash
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  sudo xcodebuild -license accept
  xcodebuild -runFirstLaunch
  ```
  Meckert `swift build` über die Swift-Tools-Version, Xcode im App Store aktualisieren (Xcode 16 oder neuer).
- **`libmtp.h` / `libusb.h` file not found** — Abhängigkeiten fehlen oder Homebrew ist nicht die native Apple-Silicon-Version (MTP-Modus sucht in `/opt/homebrew`). Prüfen: `which brew` = `/opt/homebrew/bin/brew`, `uname -m` = `arm64` (kein Rosetta-Terminal), dann:
  ```bash
  brew install libusb libmtp pkg-config
  pkg-config --modversion libusb-1.0 libmtp
  ```
- **`Permission denied` beim Skript** (z. B. als Zip geladen):
  ```bash
  chmod +x Build-SWizardNeo.command scripts/build-app.sh scripts/bundle-dylibs.sh
  ```
- **Build schlägt fehl, kein Fehler sichtbar** — das Skript baut leise; manuell ausführen:
  ```bash
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build -c release 2>&1 | grep -E 'error:' | head -30
  ```
- **Installation nach `/Applications` schlägt fehl** — laufendes SWizardNeo beenden und mit Admin-Konto bauen. Nicht `sudo ./Build-SWizardNeo.command` (Root-Dateien brechen spätere Builds).
- **FTP verbindet nicht, keine Berechtigungsabfrage** — manuell erlauben: Systemeinstellungen → Datenschutz & Sicherheit → Lokales Netzwerk → SWizardNeo aktivieren.

## Danksagung

Besonderer Dank an das Upstream-Projekt [Flagrare/swizard](https://github.com/Flagrare/swizard) und seinen Autor **Flagrare** — SWizardNeo ist eine auf ihrer Arbeit basierende, modifizierte Version. Vielen Dank! Gepflegt von **SSStingg**.

## Lizenz

[GNU General Public License v3.0](LICENSE)
