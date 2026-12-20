<!-- SWizardNeo: macOS Nintendo Switch file transfer and game installer with MTP file manager, DBIbackend USB install, FTP wireless install and Hekate USB one-click Atmosphere pack upgrade. Keywords: macOS, Nintendo Switch, file transfer, MTP, DBI, DBIbackend, FTP, Hekate, Atmosphere, NSP, NSZ, XCI, XCZ, Apple Silicon. -->

<div align="center">
  <img src="Assets/logo.png" width="120" alt="SWizardNeo logo" />
  <h1>SWizardNeo</h1>
  <p><b>Lo strumento tutto-in-uno per macOS: trasferire file e installare giochi su Nintendo Switch — MTP, DBIbackend, FTP e Hekate USB in un'unica app.</b></p>
</div>

[English](README.md) · [简体中文](README.zh-Hans.md) · [繁體中文](README.zh-Hant.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Français](README.fr.md) · [Español](README.es.md) · [हिन्दी](README.hi.md) · [العربية](README.ar.md) · [Deutsch](README.de.md) · [Italiano](README.it.md) · [Português](README.pt.md) · [Nederlands](README.nl.md) · [Русский](README.ru.md)

<div align="center">
<h2>Un'unica app per tutto tra Mac e Switch.</h2>
<p><b>Collega · Trasferisci file · Installa giochi · Aggiorna Atmosphere</b></p>
<p>Basta saltare da uno strumento all'altro. SWizardNeo collega il Mac alla Switch, gestisce i file, installa i giochi e aggiorna il pack Atmosphere — tutto in un unico posto.</p>
</div>


## Punti di forza

- **Quattro modalità di connessione** in un'app — una funziona sempre
- Trascina `.nsp` / `.nsz` / `.xci` / `.xcz`, coda di installazione con riprova
- Velocità di trasferimento e tempo rimanente in tempo reale
- Annullamento pulito — la Switch non resta mai in attesa
- Info dispositivo: modello, firmware, versioni Atmosphere e hekate, spazio usato

![Device info](docs/screenshots/device-info.png)

## Quattro modalità di trasferimento

### MTP — file manager completo

Sfoglia tutte le partizioni DBI (scheda SD, memoria interna, giochi installati, salvataggi, album, cartuccia): carica, scarica, rinomina, elimina, crea cartelle. Trascina un gioco sulle **voci di installazione 5 / 6** per installarlo. Funziona su Apple Silicon + macOS Tahoe dove altri strumenti MTP falliscono; chiede la password amministratore una volta per connessione.

- Sulla Switch: DBI → **Run MTP responder**

![MTP](docs/screenshots/mtp.png)

### DBIbackend — installazione USB più veloce

Trascina i giochi e installa via USB, con coda, riprova e riconnessione automatica. Nessuna password amministratore.

- Sulla Switch: DBI → **Run DBI backend**

![DBIbackend](docs/screenshots/dbibackend.png)

### FTP — installazione wireless

Installa via Wi-Fi, senza cavo. Salva profili dispositivo (nome + indirizzo) per più Switch.

- Sulla Switch: DBI → **Start FTP**

<!-- Screenshot placeholder: docs/screenshots/ftp.png -->
<!-- ![ftp](docs/screenshots/ftp.png) -->

_Screenshot in arrivo._

### Hekate USB — aggiornamento pack con un clic

La SD si monta come disco: gestisci i file senza estrarre la scheda, oppure aggiorna il pack Atmosphere con un clic e anteprima — `switch`, `Nintendo` ed `emuMMC` restano, i trucchi vengono uniti. La cartella del pack deve contenere `atmosphere` e `bootloader`. Espulsione sicura, nessuna password amministratore.

- Sulla Switch: hekate → **Tools → USB Mass Storage → SD Card**

![Hekate USB](docs/screenshots/hekate-usb.png)

![One-click upgrade](docs/screenshots/upgrade.png)

## Lingue

14 lingue, rilevate da macOS e cambiabili in alto a destra (arabo RTL):

English · 简体中文 · 繁體中文 · 日本語 · 한국어 · Français · Español · हिन्दी · العربية (RTL) · Deutsch · Italiano · Português · Nederlands · Русский

![Languages](docs/screenshots/languages.png)

## Compila e installa

Richiede macOS 15 o successivo (Apple Silicon), Xcode e dipendenze Homebrew.

Clona il repository, installa le dipendenze e compila:

```bash
git clone https://github.com/SSStingg/SWizardNeo.git
cd SWizardNeo
brew install libusb libmtp pkg-config
./Build-SWizardNeo.command
```

Lo script compila l'app, la installa in `/Applications` e la avvia.

- Prima connessione FTP: macOS chiede il permesso per la rete locale — clicca Consenti.
- Se macOS blocca il primo avvio di una copia scaricata: `xattr -dr com.apple.quarantine /Applications/SWizardNeo.app` (per le installazioni compilate da te lo script rimuove già la quarantena).

### Risoluzione problemi (Mac nuovo)

- **`brew: command not found`** — Homebrew stesso non è ancora installato. Installalo e caricalo nella shell:
  ```bash
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> ~/.zprofile
  eval "$(/opt/homebrew/bin/brew shellenv)"
  ```
- **`git` chiede gli strumenti sviluppatore, o errori `invalid developer directory` / licenza** — installa **Xcode** dall'App Store (i soli Command Line Tools non bastano: script e modalità MTP usano `/Applications/Xcode.app`), aprilo una volta, poi:
  ```bash
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  sudo xcodebuild -license accept
  xcodebuild -runFirstLaunch
  ```
  Se `swift build` si lamenta della versione degli Swift tools, aggiorna Xcode nell'App Store (Xcode 16 o successivo).
- **`libmtp.h` / `libusb.h` file not found** — dipendenze mancanti o Homebrew non nativo Apple Silicon (la modalità MTP cerca in `/opt/homebrew`). Controlla `which brew` = `/opt/homebrew/bin/brew` e `uname -m` = `arm64` (niente terminale Rosetta), poi:
  ```bash
  brew install libusb libmtp pkg-config
  pkg-config --modversion libusb-1.0 libmtp
  ```
- **`Permission denied` sullo script** (scaricato come zip, ad esempio):
  ```bash
  chmod +x Build-SWizardNeo.command scripts/build-app.sh scripts/bundle-dylibs.sh
  ```
- **Compilazione fallita senza errore visibile** — lo script compila in silenzio; eseguilo a mano:
  ```bash
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build -c release 2>&1 | grep -E 'error:' | head -30
  ```
- **Installazione in `/Applications` fallita** — chiudi SWizardNeo se è aperto e compila da un account admin. Non usare `sudo ./Build-SWizardNeo.command` (file di root che rompono le compilazioni successive).
- **FTP non si connette e nessun avviso di permesso** — consenti a mano: Impostazioni di Sistema → Privacy e sicurezza → Rete locale → attiva SWizardNeo.

## Ringraziamenti

Un ringraziamento speciale al progetto originale [Flagrare/swizard](https://github.com/Flagrare/swizard) e al suo autore **Flagrare**: SWizardNeo è una versione modificata basata sul loro lavoro. Grazie! Mantenuto da **SSStingg**.

## Licenza

Licenza GNU GPL v3.
