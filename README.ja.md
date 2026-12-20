<!-- SWizardNeo: macOS Nintendo Switch file transfer and game installer with MTP file manager, DBIbackend USB install, FTP wireless install and Hekate USB one-click Atmosphere pack upgrade. Keywords: macOS, Nintendo Switch, file transfer, MTP, DBI, DBIbackend, FTP, Hekate, Atmosphere, NSP, NSZ, XCI, XCZ, Apple Silicon. -->

<div align="center">
  <img src="Assets/logo.png" width="120" alt="SWizardNeo logo" />
  <h1>SWizardNeo</h1>
  <p><b>macOS 用 Nintendo Switch ファイル転送・ゲームインストール統合ツール — MTP、DBIbackend、FTP、Hekate USB の4モード搭載。</b></p>
</div>

[English](README.md) · [简体中文](README.zh-Hans.md) · [繁體中文](README.zh-Hant.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Français](README.fr.md) · [Español](README.es.md) · [हिन्दी](README.hi.md) · [العربية](README.ar.md) · [Deutsch](README.de.md) · [Italiano](README.it.md) · [Português](README.pt.md) · [Nederlands](README.nl.md) · [Русский](README.ru.md)

<div align="center">
<h2>Mac と Switch のすべてを、ひとつのアプリで。</h2>
<p><b>接続 · ファイル転送 · ゲームインストール · Atmosphere パック更新</b></p>
<p>ツールの使い分けは不要。SWizardNeo は Mac と Switch をつなぎ、ファイル管理、ゲームのインストール、Atmosphere パックの更新まで、すべてを一か所で完結します。</p>
</div>


## 特長

- **4つの接続モード**を1つのアプリに — どれかは必ず使えます
- `.nsp` / `.nsz` / `.xci` / `.xcz` をドラッグ＆ドロップ、再試行できるインストールキュー
- 転送速度と残り時間をリアルタイム表示
- キャンセルもクリーンに — Switch を待たせません
- デバイス情報：モデル、ファームウェア、Atmosphere / hekate バージョン、容量使用量

![Device info](docs/screenshots/device-info.png)

## 4つの転送モード

### MTP — 全パーティションのファイル管理

DBI の全ストレージパーティション（SDカード、本体メモリ、インストール済みゲーム、セーブ、アルバム、カートリッジ）を閲覧：アップロード、ダウンロード、名前変更、削除、フォルダ作成。ゲームを **5 / 6 インストール先**にドラッグすればインストール。他の MTP ツールが使えない Apple Silicon + macOS Tahoe でも動作。接続ごとに管理者パスワードを1回入力します。

- Switch 側: DBI → **Run MTP responder**

![MTP](docs/screenshots/mtp.png)

### DBIbackend — 最速の USB インストール

ゲームをドラッグして USB でインストール。キュー、再試行、自動再接続付き。管理者パスワード不要。

- Switch 側: DBI → **Run DBI backend**

![DBIbackend](docs/screenshots/dbibackend.png)

### FTP — ワイヤレスインストール

Wi-Fi 経由でインストール、ケーブル不要。複数台の Switch 用にデバイスプロファイル（名前＋アドレス）を保存できます。

- Switch 側: DBI → **Start FTP**

<!-- Screenshot placeholder: docs/screenshots/ftp.png -->
<!-- ![ftp](docs/screenshots/ftp.png) -->

_スクリーンショットは後日追加予定。_

### Hekate USB — ワンクリックでパック更新

SDカードがドライブとしてマウント：カードを抜かずにファイル管理、またはプレビュー付きワンクリックで Atmosphere パックを更新 — `switch`、`Nintendo`、`emuMMC` は保持、チートはマージ。パックフォルダには `atmosphere` と `bootloader` が必要。完了後は安全に取り出し、管理者パスワード不要。

- Switch 側: hekate → **Tools → USB Mass Storage → SD Card**

![Hekate USB](docs/screenshots/hekate-usb.png)

![One-click upgrade](docs/screenshots/upgrade.png)

## 言語

14言語。macOS の言語を自動検出し、右上で切替可能（アラビア語は RTL）：

English · 简体中文 · 繁體中文 · 日本語 · 한국어 · Français · Español · हिन्दी · العربية (RTL) · Deutsch · Italiano · Português · Nederlands · Русский

![Languages](docs/screenshots/languages.png)

## ビルドとインストール

macOS 15 以降（Apple Silicon）、Xcode、Homebrew 依存関係が必要です。

リポジトリをクローンし、依存関係をインストールしてビルドします：

```bash
git clone https://github.com/SSStingg/SWizardNeo.git
cd SWizardNeo
brew install libusb libmtp pkg-config
./Build-SWizardNeo.command
```

スクリプトがアプリをビルドし、`/Applications` にインストールして起動します。

- 初回 FTP 接続時、macOS がローカルネットワーク権限を聞きます — 許可してください。
- ダウンロード版の初回起動を macOS にブロックされたら `xattr -dr com.apple.quarantine /Applications/SWizardNeo.app` を実行（自分でビルドした場合はスクリプトが隔離属性を自動で解除します）。

### トラブルシューティング（新しい Mac）

- **`brew: command not found`** — Homebrew 自体が未インストールです。インストールしてシェルに読み込みます：
  ```bash
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> ~/.zprofile
  eval "$(/opt/homebrew/bin/brew shellenv)"
  ```
- **`git` が開発者ツールのインストールを求める、`invalid developer directory` やライセンスのエラー** — App Store から **Xcode** をインストールしてください（Command Line Tools だけでは不足：ビルドスクリプトと MTP モードは `/Applications/Xcode.app` を使います）。一度開いてから：
  ```bash
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  sudo xcodebuild -license accept
  xcodebuild -runFirstLaunch
  ```
  `swift build` が Swift tools のバージョンで文句を言う場合は App Store で Xcode を更新（Xcode 16 以降）。
- **`libmtp.h` / `libusb.h` file not found** — 依存関係が無いか、Homebrew が Apple Silicon ネイティブ版ではありません（MTP モードは `/opt/homebrew` を探します）。`which brew` が `/opt/homebrew/bin/brew`、`uname -m` が `arm64`（Rosetta ターミナルでない）ことを確認して：
  ```bash
  brew install libusb libmtp pkg-config
  pkg-config --modversion libusb-1.0 libmtp
  ```
- **ビルドスクリプトで `Permission denied`**（zip でダウンロードした場合など）：
  ```bash
  chmod +x Build-SWizardNeo.command scripts/build-app.sh scripts/bundle-dylibs.sh
  ```
- **ビルド失敗だがエラーが見えない** — スクリプトは静かにビルドします。手動で実行して本当のエラーを見ます：
  ```bash
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build -c release 2>&1 | grep -E 'error:' | head -30
  ```
- **`/Applications` へのインストール失敗** — 実行中の SWizardNeo を終了し、管理者アカウントでビルドしてください。`sudo ./Build-SWizardNeo.command` は使わないでください（ビルドファイルが root 所有になり次回壊れます）。
- **FTP が繋がらず権限ダイアログも出ない** — 手動で許可：システム設定 → プライバシーとセキュリティ → ローカルネットワーク → SWizardNeo を有効化。

## 謝辞

上流プロジェクト [Flagrare/swizard](https://github.com/Flagrare/swizard) と原作者 **Flagrare** に心から感謝します。SWizardNeo はその成果をもとに改変したものです。ありがとうございます！メンテナ：**SSStingg**。

## ライセンス

[GNU General Public License v3.0](LICENSE)
