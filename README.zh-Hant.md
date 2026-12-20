<!-- SWizardNeo: macOS Nintendo Switch file transfer and game installer with MTP file manager, DBIbackend USB install, FTP wireless install and Hekate USB one-click Atmosphere pack upgrade. Keywords: macOS, Nintendo Switch, file transfer, MTP, DBI, DBIbackend, FTP, Hekate, Atmosphere, NSP, NSZ, XCI, XCZ, Apple Silicon. -->

<div align="center">
  <img src="Assets/logo.png" width="120" alt="SWizardNeo logo" />
  <h1>SWizardNeo</h1>
  <p><b>macOS 上 Nintendo Switch 傳檔案、裝遊戲一站式工具——MTP、DBIbackend、FTP、Hekate USB 四模式合一。</b></p>
</div>

[English](README.md) · [简体中文](README.zh-Hans.md) · [繁體中文](README.zh-Hant.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Français](README.fr.md) · [Español](README.es.md) · [हिन्दी](README.hi.md) · [العربية](README.ar.md) · [Deutsch](README.de.md) · [Italiano](README.it.md) · [Português](README.pt.md) · [Nederlands](README.nl.md) · [Русский](README.ru.md)

<div align="center">
<h2>一個程式，搞定 Mac 與 Switch 的一切。</h2>
<p><b>連接 · 傳檔案 · 裝遊戲 · 升級大氣層整合包</b></p>
<p>不用再換來換去。SWizardNeo 連接 Mac 與 Switch，檔案管理、遊戲安裝、大氣層整合包升級，一站全部解決。</p>
</div>


## 功能亮點

- **四種連接模式**合一，總有一種能用
- 拖放 `.nsp` / `.nsz` / `.xci` / `.xcz`，安裝佇列可重試
- 即時傳輸速度與剩餘時間
- 取消乾淨，Switch 不會卡在等待
- 裝置資訊：型號、韌體、大氣層與 hekate 版本、儲存用量

![Device info](docs/screenshots/device-info.png)

## 四種傳輸模式

### MTP — 全分割區檔案管理

瀏覽 DBI 全部儲存分割區（SD 卡、主機記憶體、已安裝遊戲、存檔、相簿、卡帶）：上傳、下載、改名、刪除、新增資料夾。把遊戲拖到 **5 / 6 安裝入口**即安裝。Apple Silicon + macOS Tahoe 上其他 MTP 工具失效時它能用；每次連接輸入一次管理員密碼。

- Switch 上: DBI → **Run MTP responder**

![MTP](docs/screenshots/mtp.png)

### DBIbackend — USB 裝遊戲最快

拖入遊戲，USB 直接安裝，帶佇列、重試與斷線重連。不用管理員密碼。

- Switch 上: DBI → **Run DBI backend**

![DBIbackend](docs/screenshots/dbibackend.png)

### FTP — 無線裝遊戲

Wi-Fi 無線安裝，不用插線。多台 Switch 可存裝置檔案（名稱+位址），下拉選擇即可。

- Switch 上: DBI → **Start FTP**

<!-- Screenshot placeholder: docs/screenshots/ftp.png -->
<!-- ![ftp](docs/screenshots/ftp.png) -->

_截圖待補。_

### Hekate USB — 一鍵升級整合包

SD 卡掛成隨身碟：不用拔卡管理檔案，或一鍵升級大氣層整合包（先預覽再確認）——保留 `switch`、`Nintendo`、`emuMMC` 不動，金手指合併保留。整合包資料夾須含 `atmosphere` 與 `bootloader`。完成後安全退出，不用管理員密碼。

- Switch 上: hekate → **Tools → USB Mass Storage → SD Card**

![Hekate USB](docs/screenshots/hekate-usb.png)

![One-click upgrade](docs/screenshots/upgrade.png)

## 多語言

14 種語言，自動識別 Mac 系統語言，右上角可切換（阿拉伯語 RTL）：

English · 简体中文 · 繁體中文 · 日本語 · 한국어 · Français · Español · हिन्दी · العربية (RTL) · Deutsch · Italiano · Português · Nederlands · Русский

![Languages](docs/screenshots/languages.png)

## 建置與安裝

需要 macOS 15 或更高（Apple Silicon）、Xcode 與 Homebrew 相依套件。

複製儲存庫、安裝相依套件，然後建置：

```bash
git clone https://github.com/SSStingg/SWizardNeo.git
cd SWizardNeo
brew install libusb libmtp pkg-config
./Build-SWizardNeo.command
```

腳本會建置應用程式、安裝到 `/Applications` 並啟動。

- 首次 FTP 連接 macOS 會詢問本地網路權限，點允許。
- 若 macOS 攔截下載版首次啟動，執行 `xattr -dr com.apple.quarantine /Applications/SWizardNeo.app`（自己建置安裝的，腳本已自動清除隔離屬性）。

### 常見問題（全新 Mac）

- **`brew: command not found`**——還沒裝 Homebrew 本身。先裝它，再載入終端機：
  ```bash
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> ~/.zprofile
  eval "$(/opt/homebrew/bin/brew shellenv)"
  ```
- **`git` 提示安裝開發者工具，或報 `invalid developer directory` / 授權協議錯誤**——從 App Store 裝 **Xcode**（只裝 Command Line Tools 不夠：建置腳本和 MTP 模式都用 `/Applications/Xcode.app`），打開一次後執行：
  ```bash
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  sudo xcodebuild -license accept
  xcodebuild -runFirstLaunch
  ```
  若 `swift build` 報 Swift tools 版本問題，在 App Store 更新 Xcode（需要 Xcode 16 或更高）。
- **`libmtp.h` / `libusb.h` file not found**——相依套件沒裝，或 Homebrew 不是 Apple Silicon 原生版（MTP 模式找的是 `/opt/homebrew`）。確認 `which brew` 輸出 `/opt/homebrew/bin/brew`、`uname -m` 輸出 `arm64`（終端機沒開 Rosetta），然後：
  ```bash
  brew install libusb libmtp pkg-config
  pkg-config --modversion libusb-1.0 libmtp
  ```
- **執行建置腳本報 `Permission denied`**（例如下載的是 zip 包）：
  ```bash
  chmod +x Build-SWizardNeo.command scripts/build-app.sh scripts/bundle-dylibs.sh
  ```
- **建置失敗但看不到錯誤**——腳本是靜默建置，手動跑一遍看真錯誤：
  ```bash
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build -c release 2>&1 | grep -E 'error:' | head -30
  ```
- **裝到 `/Applications` 失敗**——先結束正在執行的 SWizardNeo，並用管理員帳號建置。不要用 `sudo ./Build-SWizardNeo.command`（建置檔案變 root 所有，後續建置會壞）。
- **FTP 連不上且沒跳權限視窗**——手動放行：系統設定 → 隱私權與安全性 → 本地網路 → 開啟 SWizardNeo。

## 致謝

特別感謝上游項目 [Flagrare/swizard](https://github.com/Flagrare/swizard) 及原作者 **Flagrare**，SWizardNeo 是在其基礎上修改，謝謝！維護者 **SSStingg**。

## 授權

[GNU General Public License v3.0](LICENSE)
