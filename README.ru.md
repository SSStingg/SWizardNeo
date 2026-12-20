<!-- SWizardNeo: macOS Nintendo Switch file transfer and game installer with MTP file manager, DBIbackend USB install, FTP wireless install and Hekate USB one-click Atmosphere pack upgrade. Keywords: macOS, Nintendo Switch, file transfer, MTP, DBI, DBIbackend, FTP, Hekate, Atmosphere, NSP, NSZ, XCI, XCZ, Apple Silicon. -->

<div align="center">
  <img src="Assets/logo.png" width="120" alt="SWizardNeo logo" />
  <h1>SWizardNeo</h1>
  <p><b>Универсальный инструмент для macOS: передача файлов и установка игр на Nintendo Switch — MTP, DBIbackend, FTP и Hekate USB в одном приложении.</b></p>
</div>

[English](README.md) · [简体中文](README.zh-Hans.md) · [繁體中文](README.zh-Hant.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Français](README.fr.md) · [Español](README.es.md) · [हिन्दी](README.hi.md) · [العربية](README.ar.md) · [Deutsch](README.de.md) · [Italiano](README.it.md) · [Português](README.pt.md) · [Nederlands](README.nl.md) · [Русский](README.ru.md)

<div align="center">
<h2>Одно приложение для всего между Mac и Switch.</h2>
<p><b>Подключение · Передача файлов · Установка игр · Обновление пакета Atmosphere</b></p>
<p>Больше никаких разных инструментов. SWizardNeo подключает Mac к Switch, управляет файлами, устанавливает игры и обновляет пакет Atmosphere — всё в одном месте.</p>
</div>


## Возможности

- **Четыре режима подключения** в одном приложении — один всегда сработает
- Перетаскивание `.nsp` / `.nsz` / `.xci` / `.xcz`, очередь установки с повтором
- Скорость передачи и оставшееся время в реальном времени
- Чистая отмена — Switch никогда не зависает в ожидании
- Сведения об устройстве: модель, прошивка, версии Atmosphere и hekate, занятость хранилища

![Device info](docs/screenshots/device-info.png)

## Четыре режима передачи

### MTP — полноценный файловый менеджер

Просмотр всех разделов DBI (SD-карта, внутренняя память, установленные игры, сохранения, альбом, картридж): загрузка, скачивание, переименование, удаление, создание папок. Перетащите игру на **пункты установки 5 / 6**, чтобы установить. Работает на Apple Silicon + macOS Tahoe, где другие MTP-инструменты не работают; пароль администратора запрашивается один раз за подключение.

- На Switch: DBI → **Run MTP responder**

![MTP](docs/screenshots/mtp.png)

### DBIbackend — самая быстрая установка по USB

Перетащите игры и устанавливайте по USB: очередь, повтор и автопереподключение. Пароль администратора не нужен.

- На Switch: DBI → **Run DBI backend**

![DBIbackend](docs/screenshots/dbibackend.png)

### FTP — беспроводная установка

Установка по Wi-Fi, без кабеля. Сохраняйте профили устройств (имя + адрес) для нескольких Switch.

- На Switch: DBI → **Start FTP**

<!-- Screenshot placeholder: docs/screenshots/ftp.png -->
<!-- ![ftp](docs/screenshots/ftp.png) -->

_Скриншот скоро появится._

### Hekate USB — обновление пака в один клик

SD-карта монтируется как диск: управляйте файлами, не вынимая карту, или обновите пак Atmosphere в один клик с предпросмотром — `switch`, `Nintendo` и `emuMMC` сохраняются, читы объединяются. В папке пака должны быть `atmosphere` и `bootloader`. Безопасное извлечение, пароль администратора не нужен.

- На Switch: hekate → **Tools → USB Mass Storage → SD Card**

![Hekate USB](docs/screenshots/hekate-usb.png)

![One-click upgrade](docs/screenshots/upgrade.png)

## Языки

14 языков, определяются из macOS и переключаются в правом верхнем углу (арабский — RTL):

English · 简体中文 · 繁體中文 · 日本語 · 한국어 · Français · Español · हिन्दी · العربية (RTL) · Deutsch · Italiano · Português · Nederlands · Русский

![Languages](docs/screenshots/languages.png)

## Сборка и установка

Требуется macOS 15 или новее (Apple Silicon), Xcode и зависимости Homebrew.

Клонируйте репозиторий, установите зависимости и соберите:

```bash
git clone https://github.com/SSStingg/SWizardNeo.git
cd SWizardNeo
brew install libusb libmtp pkg-config
./Build-SWizardNeo.command
```

Скрипт собирает приложение, устанавливает его в `/Applications` и запускает.

- Первое подключение по FTP: macOS запросит доступ к локальной сети — нажмите «Разрешить».
- Если macOS блокирует первый запуск скачанной копии: `xattr -dr com.apple.quarantine /Applications/SWizardNeo.app` (при самостоятельной сборке скрипт уже снимает карантин).

### Решение проблем (новый Mac)

- **`brew: command not found`** — сам Homebrew ещё не установлен. Установите его и загрузите в оболочку:
  ```bash
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> ~/.zprofile
  eval "$(/opt/homebrew/bin/brew shellenv)"
  ```
- **`git` просит инструменты разработчика, или ошибки `invalid developer directory` / лицензии** — установите **Xcode** из App Store (одних Command Line Tools мало: скрипт и режим MTP используют `/Applications/Xcode.app`), откройте один раз и выполните:
  ```bash
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  sudo xcodebuild -license accept
  xcodebuild -runFirstLaunch
  ```
  Если `swift build` ругается на версию Swift tools, обновите Xcode в App Store (Xcode 16 или новее).
- **`libmtp.h` / `libusb.h` file not found** — нет зависимостей или Homebrew не нативный для Apple Silicon (режим MTP ищет в `/opt/homebrew`). Проверьте `which brew` = `/opt/homebrew/bin/brew` и `uname -m` = `arm64` (не Rosetta-терминал), затем:
  ```bash
  brew install libusb libmtp pkg-config
  pkg-config --modversion libusb-1.0 libmtp
  ```
- **`Permission denied` у скрипта** (например, скачали zip):
  ```bash
  chmod +x Build-SWizardNeo.command scripts/build-app.sh scripts/bundle-dylibs.sh
  ```
- **Сборка падает без видимой ошибки** — скрипт собирает тихо; запустите вручную:
  ```bash
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build -c release 2>&1 | grep -E 'error:' | head -30
  ```
- **Установка в `/Applications` не удаётся** — закройте запущенный SWizardNeo и собирайте из учётной записи администратора. Не используйте `sudo ./Build-SWizardNeo.command` (файлы root ломают следующие сборки).
- **FTP не подключается и запроса разрешения не было** — разрешите вручную: Системные настройки → Конфиденциальность и безопасность → Локальная сеть → включите SWizardNeo.

## Благодарности

Особая благодарность исходному проекту [Flagrare/swizard](https://github.com/Flagrare/swizard) и его автору **Flagrare** — SWizardNeo — модифицированная версия на основе их работы. Спасибо! Сопровождает **SSStingg**.

## Лицензия

Лицензия GNU GPL v3.
