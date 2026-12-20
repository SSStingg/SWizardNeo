<!-- SWizardNeo: macOS Nintendo Switch file transfer and game installer with MTP file manager, DBIbackend USB install, FTP wireless install and Hekate USB one-click Atmosphere pack upgrade. Keywords: macOS, Nintendo Switch, file transfer, MTP, DBI, DBIbackend, FTP, Hekate, Atmosphere, NSP, NSZ, XCI, XCZ, Apple Silicon. -->

<div align="center">
  <img src="Assets/logo.png" width="120" alt="SWizardNeo logo" />
  <h1>SWizardNeo</h1>
  <p><b>L'outil tout-en-un macOS pour transférer des fichiers et installer des jeux sur Nintendo Switch — MTP, DBIbackend, FTP et Hekate USB.</b></p>
</div>

[English](README.md) · [简体中文](README.zh-Hans.md) · [繁體中文](README.zh-Hant.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Français](README.fr.md) · [Español](README.es.md) · [हिन्दी](README.hi.md) · [العربية](README.ar.md) · [Deutsch](README.de.md) · [Italiano](README.it.md) · [Português](README.pt.md) · [Nederlands](README.nl.md) · [Русский](README.ru.md)

<div align="center">
<h2>Une seule app pour tout entre votre Mac et votre Switch.</h2>
<p><b>Connecter · Transférer · Installer · Mettre à jour Atmosphere</b></p>
<p>Fini le jonglage entre outils. SWizardNeo connecte votre Mac à votre Switch, gère vos fichiers, installe vos jeux et met à jour votre pack Atmosphere — tout au même endroit.</p>
</div>


## Points forts

- **Quatre modes de connexion** dans une seule app — l'un d'eux fonctionne toujours
- Glisser-déposer `.nsp` / `.nsz` / `.xci` / `.xcz`, file d'installation avec réessai
- Vitesse de transfert et temps restant en direct
- Annulation propre — la Switch ne reste jamais en attente
- Infos appareil : modèle, firmware, versions Atmosphere et hekate, stockage

![Device info](docs/screenshots/device-info.png)

## Quatre modes de transfert

### MTP — gestionnaire de fichiers complet

Parcourez toutes les partitions DBI (carte SD, mémoire interne, jeux installés, sauvegardes, album, cartouche) : envoi, téléchargement, renommage, suppression, dossiers. Déposez un jeu sur les **entrées d'installation 5 / 6** pour l'installer. Fonctionne sur Apple Silicon + macOS Tahoe là où les autres outils MTP échouent ; mot de passe admin demandé une fois par connexion.

- Sur la Switch: DBI → **Run MTP responder**

![MTP](docs/screenshots/mtp.png)

### DBIbackend — installation USB la plus rapide

Déposez vos jeux et installez par USB, avec file d'attente, réessai et reconnexion auto. Sans mot de passe admin.

- Sur la Switch: DBI → **Run DBI backend**

![DBIbackend](docs/screenshots/dbibackend.png)

### FTP — installation sans fil

Installez en Wi-Fi, sans câble. Enregistrez des profils d'appareil (nom + adresse) pour plusieurs Switch.

- Sur la Switch: DBI → **Start FTP**

<!-- Screenshot placeholder: docs/screenshots/ftp.png -->
<!-- ![ftp](docs/screenshots/ftp.png) -->

_Capture d’écran à venir._

### Hekate USB — mise à jour du pack en un clic

La carte SD se monte comme un disque : gérez les fichiers sans retirer la carte, ou mettez à jour votre pack Atmosphere en un clic avec aperçu — `switch`, `Nintendo` et `emuMMC` sont conservés, les cheats fusionnés. Le dossier du pack doit contenir `atmosphere` et `bootloader`. Éjection sécurisée, sans mot de passe admin.

- Sur la Switch: hekate → **Tools → USB Mass Storage → SD Card**

![Hekate USB](docs/screenshots/hekate-usb.png)

![One-click upgrade](docs/screenshots/upgrade.png)

## Langues

14 langues, détectées depuis macOS et changeables en haut à droite (arabe en RTL) :

English · 简体中文 · 繁體中文 · 日本語 · 한국어 · Français · Español · हिन्दी · العربية (RTL) · Deutsch · Italiano · Português · Nederlands · Русский

![Languages](docs/screenshots/languages.png)

## Compiler et installer

macOS 15 ou plus récent (Apple Silicon), Xcode et dépendances Homebrew.

Clonez le dépôt, installez les dépendances, puis compilez :

```bash
git clone https://github.com/SSStingg/SWizardNeo.git
cd SWizardNeo
brew install libusb libmtp pkg-config
./Build-SWizardNeo.command
```

Le script compile l'app, l'installe dans `/Applications` et la lance.

- Première connexion FTP : macOS demande l'accès au réseau local — cliquez sur Autoriser.
- Si macOS bloque le premier lancement d'une copie téléchargée : `xattr -dr com.apple.quarantine /Applications/SWizardNeo.app` (le script supprime déjà la quarantaine pour les installations compilées par vos soins).

### Dépannage (Mac neuf)

- **`brew: command not found`** — Homebrew lui-même n'est pas encore installé. Installez-le, puis chargez-le dans le shell :
  ```bash
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> ~/.zprofile
  eval "$(/opt/homebrew/bin/brew shellenv)"
  ```
- **`git` demande les outils de développement, ou erreurs `invalid developer directory` / licence** — installez **Xcode** depuis l'App Store (les Command Line Tools seuls ne suffisent pas : le script et le mode MTP utilisent `/Applications/Xcode.app`), ouvrez-le une fois, puis :
  ```bash
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  sudo xcodebuild -license accept
  xcodebuild -runFirstLaunch
  ```
  Si `swift build` se plaint de la version des Swift tools, mettez Xcode à jour dans l'App Store (Xcode 16 ou plus).
- **`libmtp.h` / `libusb.h` file not found** — dépendances absentes, ou Homebrew n'est pas la version native Apple Silicon (le mode MTP cherche dans `/opt/homebrew`). Vérifiez que `which brew` affiche `/opt/homebrew/bin/brew` et `uname -m` affiche `arm64` (pas de terminal Rosetta), puis :
  ```bash
  brew install libusb libmtp pkg-config
  pkg-config --modversion libusb-1.0 libmtp
  ```
- **`Permission denied` sur le script** (téléchargé en zip, par exemple) :
  ```bash
  chmod +x Build-SWizardNeo.command scripts/build-app.sh scripts/bundle-dylibs.sh
  ```
- **Échec de compilation sans erreur visible** — le script compile en silence ; lancez-le en verbeux :
  ```bash
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build -c release 2>&1 | grep -E 'error:' | head -30
  ```
- **Installation dans `/Applications` impossible** — quittez SWizardNeo s'il tourne et compilez depuis un compte admin. N'utilisez pas `sudo ./Build-SWizardNeo.command` (fichiers root qui cassent les builds suivants).
- **FTP ne se connecte pas et aucune demande d'autorisation** — autorisez à la main : Réglages Système → Confidentialité et sécurité → Réseau local → activez SWizardNeo.

## Remerciements

Un grand merci au projet en amont [Flagrare/swizard](https://github.com/Flagrare/swizard) et à son auteur **Flagrare** — SWizardNeo est une version modifiée à partir de leur travail. Merci ! Maintenu par **SSStingg**.

## Licence

Licence GNU GPL v3.
