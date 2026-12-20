<!-- SWizardNeo: macOS Nintendo Switch file transfer and game installer with MTP file manager, DBIbackend USB install, FTP wireless install and Hekate USB one-click Atmosphere pack upgrade. Keywords: macOS, Nintendo Switch, file transfer, MTP, DBI, DBIbackend, FTP, Hekate, Atmosphere, NSP, NSZ, XCI, XCZ, Apple Silicon. -->

<div align="center">
  <img src="Assets/logo.png" width="120" alt="SWizardNeo logo" />
  <h1>SWizardNeo</h1>
  <p><b>La herramienta todo en uno para macOS: transferir archivos e instalar juegos en Nintendo Switch — MTP, DBIbackend, FTP y Hekate USB.</b></p>
</div>

[English](README.md) · [简体中文](README.zh-Hans.md) · [繁體中文](README.zh-Hant.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Français](README.fr.md) · [Español](README.es.md) · [हिन्दी](README.hi.md) · [العربية](README.ar.md) · [Deutsch](README.de.md) · [Italiano](README.it.md) · [Português](README.pt.md) · [Nederlands](README.nl.md) · [Русский](README.ru.md)

<div align="center">
<h2>Una sola app para todo entre tu Mac y tu Switch.</h2>
<p><b>Conectar · Transferir archivos · Instalar juegos · Actualizar Atmosphere</b></p>
<p>Se acabó cambiar de herramienta. SWizardNeo conecta tu Mac con tu Switch, gestiona tus archivos, instala tus juegos y actualiza tu pack de Atmosphere, todo en un solo lugar.</p>
</div>


## Destacados

- **Cuatro modos de conexión** en una app: uno siempre funciona
- Arrastra `.nsp` / `.nsz` / `.xci` / `.xcz`, cola de instalación con reintentos
- Velocidad de transferencia y tiempo restante en vivo
- Cancelación limpia: la Switch nunca se queda esperando
- Info del dispositivo: modelo, firmware, versiones de Atmosphere y hekate, almacenamiento

![Device info](docs/screenshots/device-info.png)

## Cuatro modos de transferencia

### MTP — gestor de archivos completo

Explora todas las particiones de DBI (tarjeta SD, memoria interna, juegos instalados, partidas, álbum, cartucho): subir, descargar, renombrar, borrar, crear carpetas. Arrastra un juego a las **entradas de instalación 5 / 6** para instalarlo. Funciona en Apple Silicon + macOS Tahoe donde otras herramientas MTP fallan; pide la contraseña de administrador una vez por conexión.

- En la Switch: DBI → **Run MTP responder**

![MTP](docs/screenshots/mtp.png)

### DBIbackend — instalación USB más rápida

Arrastra los juegos e instala por USB, con cola, reintentos y reconexión automática. Sin contraseña de administrador.

- En la Switch: DBI → **Run DBI backend**

![DBIbackend](docs/screenshots/dbibackend.png)

### FTP — instalación inalámbrica

Instala por Wi-Fi, sin cable. Guarda perfiles de dispositivo (nombre + dirección) para varias Switch.

- En la Switch: DBI → **Start FTP**

<!-- Screenshot placeholder: docs/screenshots/ftp.png -->
<!-- ![ftp](docs/screenshots/ftp.png) -->

_Captura de pantalla próximamente._

### Hekate USB — actualizar el pack con un clic

La SD se monta como disco: gestiona archivos sin sacar la tarjeta o actualiza tu pack de Atmosphere con un clic y vista previa: se conservan `switch`, `Nintendo` y `emuMMC`, y se fusionan los trucos. La carpeta del pack debe contener `atmosphere` y `bootloader`. Expulsión segura, sin contraseña de administrador.

- En la Switch: hekate → **Tools → USB Mass Storage → SD Card**

![Hekate USB](docs/screenshots/hekate-usb.png)

![One-click upgrade](docs/screenshots/upgrade.png)

## Idiomas

14 idiomas, detectados desde macOS y cambiables arriba a la derecha (árabe RTL):

English · 简体中文 · 繁體中文 · 日本語 · 한국어 · Français · Español · हिन्दी · العربية (RTL) · Deutsch · Italiano · Português · Nederlands · Русский

![Languages](docs/screenshots/languages.png)

## Compilar e instalar

Requiere macOS 15 o posterior (Apple Silicon), Xcode y dependencias de Homebrew.

Clona el repositorio, instala las dependencias y compila:

```bash
git clone https://github.com/SSStingg/SWizardNeo.git
cd SWizardNeo
brew install libusb libmtp pkg-config
./Build-SWizardNeo.command
```

El script compila la app, la instala en `/Applications` y la abre.

- Primera conexión FTP: macOS pide permiso de red local; pulsa Permitir.
- Si macOS bloquea el primer inicio de una copia descargada: `xattr -dr com.apple.quarantine /Applications/SWizardNeo.app` (el script ya elimina la cuarentena en las instalaciones compiladas por ti).

### Solución de problemas (Mac nuevo)

- **`brew: command not found`** — Homebrew aún no está instalado. Instálalo y cárgalo en la shell:
  ```bash
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> ~/.zprofile
  eval "$(/opt/homebrew/bin/brew shellenv)"
  ```
- **`git` pide las herramientas de desarrollo, o errores `invalid developer directory` / licencia** — instala **Xcode** desde la App Store (solo Command Line Tools no basta: el script y el modo MTP usan `/Applications/Xcode.app`), ábrelo una vez y ejecuta:
  ```bash
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  sudo xcodebuild -license accept
  xcodebuild -runFirstLaunch
  ```
  Si `swift build` se queja de la versión de Swift tools, actualiza Xcode en la App Store (Xcode 16 o posterior).
- **`libmtp.h` / `libusb.h` file not found** — faltan dependencias o Homebrew no es el nativo de Apple Silicon (el modo MTP busca en `/opt/homebrew`). Comprueba que `which brew` da `/opt/homebrew/bin/brew` y `uname -m` da `arm64` (sin terminal Rosetta), y luego:
  ```bash
  brew install libusb libmtp pkg-config
  pkg-config --modversion libusb-1.0 libmtp
  ```
- **`Permission denied` al ejecutar el script** (descargado como zip, por ejemplo):
  ```bash
  chmod +x Build-SWizardNeo.command scripts/build-app.sh scripts/bundle-dylibs.sh
  ```
- **La compilación falla sin mostrar el error** — el script compila en silencio; ejecútalo en modo detallado:
  ```bash
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build -c release 2>&1 | grep -E 'error:' | head -30
  ```
- **Falla la instalación en `/Applications`** — cierra SWizardNeo si está abierto y compila desde una cuenta de administrador. No uses `sudo ./Build-SWizardNeo.command` (archivos de root que rompen compilaciones futuras).
- **FTP no conecta y no apareció el permiso** — permítelo a mano: Ajustes del Sistema → Privacidad y seguridad → Red local → activa SWizardNeo.

## Créditos

Un agradecimiento especial al proyecto original [Flagrare/swizard](https://github.com/Flagrare/swizard) y a su autor **Flagrare**: SWizardNeo es una versión modificada a partir de su trabajo. ¡Gracias! Mantenido por **SSStingg**.

## Licencia

Licencia GNU GPL v3.
