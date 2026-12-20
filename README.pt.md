<!-- SWizardNeo: macOS Nintendo Switch file transfer and game installer with MTP file manager, DBIbackend USB install, FTP wireless install and Hekate USB one-click Atmosphere pack upgrade. Keywords: macOS, Nintendo Switch, file transfer, MTP, DBI, DBIbackend, FTP, Hekate, Atmosphere, NSP, NSZ, XCI, XCZ, Apple Silicon. -->

<div align="center">
  <img src="Assets/logo.png" width="120" alt="SWizardNeo logo" />
  <h1>SWizardNeo</h1>
  <p><b>A ferramenta tudo-em-um para macOS: transferir ficheiros e instalar jogos na Nintendo Switch — MTP, DBIbackend, FTP e Hekate USB numa só app.</b></p>
</div>

[English](README.md) · [简体中文](README.zh-Hans.md) · [繁體中文](README.zh-Hant.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Français](README.fr.md) · [Español](README.es.md) · [हिन्दी](README.hi.md) · [العربية](README.ar.md) · [Deutsch](README.de.md) · [Italiano](README.it.md) · [Português](README.pt.md) · [Nederlands](README.nl.md) · [Русский](README.ru.md)

<div align="center">
<h2>Uma só app para tudo entre o Mac e a Switch.</h2>
<p><b>Ligar · Transferir ficheiros · Instalar jogos · Atualizar o pack Atmosphere</b></p>
<p>Chega de trocar de ferramenta. O SWizardNeo liga o Mac à Switch, gere os ficheiros, instala os jogos e atualiza o pack Atmosphere — tudo num só sítio.</p>
</div>


## Destaques

- **Quatro modos de ligação** numa app — um funciona sempre
- Arrastar `.nsp` / `.nsz` / `.xci` / `.xcz`, fila de instalação com repetição
- Velocidade de transferência e tempo restante ao vivo
- Cancelamento limpo — a Switch nunca fica à espera
- Info do dispositivo: modelo, firmware, versões do Atmosphere e hekate, armazenamento

![Device info](docs/screenshots/device-info.png)

## Quatro modos de transferência

### MTP — gestor de ficheiros completo

Explore todas as partições DBI (cartão SD, memória interna, jogos instalados, saves, álbum, cartucho): enviar, descarregar, renomear, apagar, criar pastas. Arraste um jogo para as **entradas de instalação 5 / 6** para o instalar. Funciona em Apple Silicon + macOS Tahoe onde outras ferramentas MTP falham; pede a palavra-passe de administrador uma vez por ligação.

- Na Switch: DBI → **Run MTP responder**

![MTP](docs/screenshots/mtp.png)

### DBIbackend — instalação USB mais rápida

Arraste os jogos e instale por USB, com fila, repetição e reconexão automática. Sem palavra-passe de administrador.

- Na Switch: DBI → **Run DBI backend**

![DBIbackend](docs/screenshots/dbibackend.png)

### FTP — instalação sem fios

Instale por Wi-Fi, sem cabo. Guarde perfis de dispositivo (nome + endereço) para várias Switch.

- Na Switch: DBI → **Start FTP**

<!-- Screenshot placeholder: docs/screenshots/ftp.png -->
<!-- ![ftp](docs/screenshots/ftp.png) -->

_Captura de ecrã em breve._

### Hekate USB — atualizar o pack com um clique

O SD monta como disco: gira ficheiros sem retirar o cartão, ou atualize o pack Atmosphere com um clique e pré-visualização — `switch`, `Nintendo` e `emuMMC` são mantidos, os cheats fundidos. A pasta do pack deve conter `atmosphere` e `bootloader`. Ejeção segura, sem palavra-passe de administrador.

- Na Switch: hekate → **Tools → USB Mass Storage → SD Card**

![Hekate USB](docs/screenshots/hekate-usb.png)

![One-click upgrade](docs/screenshots/upgrade.png)

## Idiomas

14 idiomas, detetados do macOS e alternáveis no canto superior direito (árabe RTL):

English · 简体中文 · 繁體中文 · 日本語 · 한국어 · Français · Español · हिन्दी · العربية (RTL) · Deutsch · Italiano · Português · Nederlands · Русский

![Languages](docs/screenshots/languages.png)

## Compilar e instalar

Requer macOS 15 ou posterior (Apple Silicon), Xcode e dependências Homebrew.

Clone o repositório, instale as dependências e compile:

```bash
git clone https://github.com/SSStingg/SWizardNeo.git
cd SWizardNeo
brew install libusb libmtp pkg-config
./Build-SWizardNeo.command
```

O script compila o app, instala em `/Applications` e abre.

- Primeira ligação FTP: o macOS pede permissão de rede local — clique Permitir.
- Se o macOS bloquear a primeira abertura de uma cópia baixada: `xattr -dr com.apple.quarantine /Applications/SWizardNeo.app` (na instalação compilada por você, o script já remove a quarentena).

### Solução de problemas (Mac novo)

- **`brew: command not found`** — o próprio Homebrew ainda não está instalado. Instale-o e carregue-o no shell:
  ```bash
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> ~/.zprofile
  eval "$(/opt/homebrew/bin/brew shellenv)"
  ```
- **`git` pede as ferramentas de desenvolvedor, ou erros `invalid developer directory` / licença** — instale o **Xcode** da App Store (só Command Line Tools não chega: o script e o modo MTP usam `/Applications/Xcode.app`), abra-o uma vez e execute:
  ```bash
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  sudo xcodebuild -license accept
  xcodebuild -runFirstLaunch
  ```
  Se o `swift build` reclamar da versão das Swift tools, atualize o Xcode na App Store (Xcode 16 ou posterior).
- **`libmtp.h` / `libusb.h` file not found** — dependências em falta ou Homebrew não nativo Apple Silicon (o modo MTP procura em `/opt/homebrew`). Confirme `which brew` = `/opt/homebrew/bin/brew` e `uname -m` = `arm64` (sem terminal Rosetta), depois:
  ```bash
  brew install libusb libmtp pkg-config
  pkg-config --modversion libusb-1.0 libmtp
  ```
- **`Permission denied` no script** (baixado como zip, por exemplo):
  ```bash
  chmod +x Build-SWizardNeo.command scripts/build-app.sh scripts/bundle-dylibs.sh
  ```
- **Compilação falha sem mostrar o erro** — o script compila em silêncio; execute manualmente:
  ```bash
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build -c release 2>&1 | grep -E 'error:' | head -30
  ```
- **Instalação em `/Applications` falha** — feche o SWizardNeo se estiver aberto e compile com conta de administrador. Não use `sudo ./Build-SWizardNeo.command` (ficheiros de root partem compilações futuras).
- **FTP não liga e não apareceu o pedido de permissão** — permita manualmente: Ajustes do Sistema → Privacidade e Segurança → Rede Local → ative o SWizardNeo.

## Créditos

Um agradecimento especial ao projeto original [Flagrare/swizard](https://github.com/Flagrare/swizard) e ao seu autor **Flagrare** — o SWizardNeo é uma versão modificada baseada no trabalho deles. Obrigado! Mantido por **SSStingg**.

## Licença

Licença GNU GPL v3.
