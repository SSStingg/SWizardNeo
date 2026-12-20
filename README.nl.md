<!-- SWizardNeo: macOS Nintendo Switch file transfer and game installer with MTP file manager, DBIbackend USB install, FTP wireless install and Hekate USB one-click Atmosphere pack upgrade. Keywords: macOS, Nintendo Switch, file transfer, MTP, DBI, DBIbackend, FTP, Hekate, Atmosphere, NSP, NSZ, XCI, XCZ, Apple Silicon. -->

<div align="center">
  <img src="Assets/logo.png" width="120" alt="SWizardNeo logo" />
  <h1>SWizardNeo</h1>
  <p><b>De alles-in-één macOS-tool om bestanden over te zetten en games te installeren op Nintendo Switch — MTP, DBIbackend, FTP en Hekate USB in één app.</b></p>
</div>

[English](README.md) · [简体中文](README.zh-Hans.md) · [繁體中文](README.zh-Hant.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Français](README.fr.md) · [Español](README.es.md) · [हिन्दी](README.hi.md) · [العربية](README.ar.md) · [Deutsch](README.de.md) · [Italiano](README.it.md) · [Português](README.pt.md) · [Nederlands](README.nl.md) · [Русский](README.ru.md)

<div align="center">
<h2>Eén app voor alles tussen je Mac en je Switch.</h2>
<p><b>Verbinden · Bestanden overdragen · Games installeren · Atmosphere-pack upgraden</b></p>
<p>Geen gedoe meer met losse tools. SWizardNeo verbindt je Mac met je Switch, beheert al je bestanden, installeert je games en upgradet je Atmosphere-pack — allemaal op één plek.</p>
</div>


## Hoogtepunten

- **Vier verbindingsmodi** in één app — één werkt altijd
- Sleep `.nsp` / `.nsz` / `.xci` / `.xcz`, installatiewachtrij met opnieuw proberen
- Live overdrachtssnelheid en resterende tijd
- Netjes annuleren — de Switch blijft nooit wachten
- Apparaatinfo: model, firmware, Atmosphere- en hekate-versies, opslaggebruik

![Device info](docs/screenshots/device-info.png)

## Vier overdrachtsmodi

### MTP — volledige bestandsbeheerder

Blader door alle DBI-opslagpartities (SD-kaart, intern geheugen, geïnstalleerde games, saves, album, cartridge): uploaden, downloaden, hernoemen, verwijderen, mappen maken. Sleep een game naar de **installatie-items 5 / 6** om te installeren. Werkt op Apple Silicon + macOS Tahoe waar andere MTP-tools falen; vraagt één keer per verbinding om je admin-wachtwoord.

- Op de Switch: DBI → **Run MTP responder**

![MTP](docs/screenshots/mtp.png)

### DBIbackend — snelste USB-installatie

Sleep games erin en installeer via USB, met wachtrij, opnieuw proberen en automatisch opnieuw verbinden. Geen admin-wachtwoord nodig.

- Op de Switch: DBI → **Run DBI backend**

![DBIbackend](docs/screenshots/dbibackend.png)

### FTP — draadloos installeren

Installeer via Wi-Fi, zonder kabel. Bewaar apparaatprofielen (naam + adres) voor meerdere Switch-consoles.

- Op de Switch: DBI → **Start FTP**

<!-- Screenshot placeholder: docs/screenshots/ftp.png -->
<!-- ![ftp](docs/screenshots/ftp.png) -->

_Screenshot volgt binnenkort._

### Hekate USB — pack upgraden met één klik

De SD-kaart wordt als schijf gemount: beheer bestanden zonder de kaart te verwijderen, of upgrade je Atmosphere-pack met één klik en voorbeeld — `switch`, `Nintendo` en `emuMMC` blijven behouden, cheats worden samengevoegd. De pack-map moet `atmosphere` en `bootloader` bevatten. Veilig uitwerpen, geen admin-wachtwoord.

- Op de Switch: hekate → **Tools → USB Mass Storage → SD Card**

![Hekate USB](docs/screenshots/hekate-usb.png)

![One-click upgrade](docs/screenshots/upgrade.png)

## Talen

14 talen, automatisch herkend uit macOS en rechtsboven te wisselen (Arabisch RTL):

English · 简体中文 · 繁體中文 · 日本語 · 한국어 · Français · Español · हिन्दी · العربية (RTL) · Deutsch · Italiano · Português · Nederlands · Русский

![Languages](docs/screenshots/languages.png)

## Bouwen & installeren

Vereist macOS 15 of nieuwer (Apple Silicon), Xcode en Homebrew-afhankelijkheden.

Kloon de repository, installeer de afhankelijkheden en bouw:

```bash
git clone https://github.com/SSStingg/SWizardNeo.git
cd SWizardNeo
brew install libusb libmtp pkg-config
./Build-SWizardNeo.command
```

Het script bouwt de app, installeert deze in `/Applications` en start deze.

- Eerste FTP-verbinding: macOS vraagt toestemming voor het lokale netwerk — klik Toestaan.
- Blokkeert macOS de eerste start van een gedownloade kopie: `xattr -dr com.apple.quarantine /Applications/SWizardNeo.app` (bij zelf gebouwde installatie verwijdert het script de quarantaine al).

### Problemen oplossen (nieuwe Mac)

- **`brew: command not found`** — Homebrew zelf is nog niet geïnstalleerd. Installeer het en laad het in de shell:
  ```bash
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> ~/.zprofile
  eval "$(/opt/homebrew/bin/brew shellenv)"
  ```
- **`git` vraagt ontwikkelaarstools, of `invalid developer directory` / licentiefouten** — installeer **Xcode** uit de App Store (alleen Command Line Tools is niet genoeg: script en MTP-modus gebruiken `/Applications/Xcode.app`), open het eenmaal en voer uit:
  ```bash
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  sudo xcodebuild -license accept
  xcodebuild -runFirstLaunch
  ```
  Klaagt `swift build` over de Swift-tools-versie, werk Xcode dan bij in de App Store (Xcode 16 of nieuwer).
- **`libmtp.h` / `libusb.h` file not found** — afhankelijkheden ontbreken of Homebrew is niet native Apple Silicon (MTP-modus zoekt in `/opt/homebrew`). Controleer `which brew` = `/opt/homebrew/bin/brew` en `uname -m` = `arm64` (geen Rosetta-terminal), daarna:
  ```bash
  brew install libusb libmtp pkg-config
  pkg-config --modversion libusb-1.0 libmtp
  ```
- **`Permission denied` bij het script** (bijv. als zip gedownload):
  ```bash
  chmod +x Build-SWizardNeo.command scripts/build-app.sh scripts/bundle-dylibs.sh
  ```
- **Build mislukt zonder zichtbare fout** — het script bouwt stil; voer handmatig uit:
  ```bash
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build -c release 2>&1 | grep -E 'error:' | head -30
  ```
- **Installatie naar `/Applications` mislukt** — sluit draaiend SWizardNeo en bouw met een admin-account. Gebruik geen `sudo ./Build-SWizardNeo.command` (root-bestanden breken latere builds).
- **FTP verbindt niet en geen toestemmingsvraag** — sta handmatig toe: Systeeminstellingen → Privacy en beveiliging → Lokaal netwerk → zet SWizardNeo aan.

## Dankwoord

Speciale dank aan het upstream-project [Flagrare/swizard](https://github.com/Flagrare/swizard) en de auteur **Flagrare** — SWizardNeo is een aangepaste versie op basis van hun werk. Bedankt! Onderhouden door **SSStingg**.

## Licentie

[GNU General Public License v3.0](LICENSE)
