<!-- SWizardNeo: macOS Nintendo Switch file transfer and game installer with MTP file manager, DBIbackend USB install, FTP wireless install and Hekate USB one-click Atmosphere pack upgrade. Keywords: macOS, Nintendo Switch, file transfer, MTP, DBI, DBIbackend, FTP, Hekate, Atmosphere, NSP, NSZ, XCI, XCZ, Apple Silicon. -->

<div align="center">
  <img src="Assets/logo.png" width="120" alt="SWizardNeo logo" />
  <h1>SWizardNeo</h1>
  <p><b>macOS용 Nintendo Switch 파일 전송·게임 설치 올인원 도구 — MTP, DBIbackend, FTP, Hekate USB 4가지 모드.</b></p>
</div>

[English](README.md) · [简体中文](README.zh-Hans.md) · [繁體中文](README.zh-Hant.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Français](README.fr.md) · [Español](README.es.md) · [हिन्दी](README.hi.md) · [العربية](README.ar.md) · [Deutsch](README.de.md) · [Italiano](README.it.md) · [Português](README.pt.md) · [Nederlands](README.nl.md) · [Русский](README.ru.md)

<div align="center">
<h2>Mac과 Switch 사이의 모든 것을 앱 하나로.</h2>
<p><b>연결 · 파일 전송 · 게임 설치 · Atmosphere 팩 업그레이드</b></p>
<p>더 이상 도구를 바꿔 가며 쓸 필요가 없습니다. SWizardNeo 하나로 Mac과 Switch를 연결하고, 파일 관리부터 게임 설치, Atmosphere 팩 업그레이드까지 모두 해결하세요.</p>
</div>


## 주요 기능

- **4가지 연결 모드**를 한 앱에 — 하나는 반드시 됩니다
- `.nsp` / `.nsz` / `.xci` / `.xcz` 드래그 앤 드롭, 재시도 가능한 설치 대기열
- 실시간 전송 속도와 남은 시간
- 깔끔한 취소 — Switch가 기다리며 멈추지 않습니다
- 기기 정보: 모델, 펌웨어, Atmosphere·hekate 버전, 저장 공간 사용량

![Device info](docs/screenshots/device-info.png)

## 4가지 전송 모드

### MTP — 전체 파티션 파일 관리

DBI의 모든 저장 파티션(SD 카드, 본체 메모리, 설치된 게임, 세이브, 앨범, 카트리지) 탐색: 업로드, 다운로드, 이름 변경, 삭제, 폴더 만들기. 게임을 **5 / 6 설치 항목**에 끌어다 놓으면 설치됩니다. 다른 MTP 도구가 안 되는 Apple Silicon + macOS Tahoe에서도 동작하며, 연결할 때마다 관리자 암호를 한 번 입력합니다.

- Switch에서: DBI → **Run MTP responder**

![MTP](docs/screenshots/mtp.png)

### DBIbackend — 가장 빠른 USB 설치

게임을 끌어다 놓고 USB로 설치. 대기열, 재시도, 자동 재연결 지원. 관리자 암호 불필요.

- Switch에서: DBI → **Run DBI backend**

![DBIbackend](docs/screenshots/dbibackend.png)

### FTP — 무선 설치

Wi-Fi로 설치, 케이블 불필요. 여러 대의 Switch용 기기 프로필(이름+주소)을 저장해 선택할 수 있습니다.

- Switch에서: DBI → **Start FTP**

<!-- Screenshot placeholder: docs/screenshots/ftp.png -->
<!-- ![ftp](docs/screenshots/ftp.png) -->

_스크린샷은 추후 추가 예정입니다._

### Hekate USB — 원클릭 팩 업그레이드

SD 카드가 드라이브로 마운트됩니다: 카드를 빼지 않고 파일 관리, 또는 미리보기 후 원클릭으로 Atmosphere 팩 업그레이드 — `switch`, `Nintendo`, `emuMMC`는 유지, 치트는 병합. 팩 폴더에는 `atmosphere`와 `bootloader`가 있어야 합니다. 끝나면 안전하게 추출, 관리자 암호 불필요.

- Switch에서: hekate → **Tools → USB Mass Storage → SD Card**

![Hekate USB](docs/screenshots/hekate-usb.png)

![One-click upgrade](docs/screenshots/upgrade.png)

## 언어

14개 언어, macOS 언어를 자동 감지하고 오른쪽 위에서 전환 가능(아랍어는 RTL):

English · 简体中文 · 繁體中文 · 日本語 · 한국어 · Français · Español · हिन्दी · العربية (RTL) · Deutsch · Italiano · Português · Nederlands · Русский

![Languages](docs/screenshots/languages.png)

## 빌드 및 설치

macOS 15 이상(Apple Silicon), Xcode, Homebrew 의존성이 필요합니다.

저장소를 클론하고 의존성을 설치한 뒤 빌드합니다:

```bash
git clone https://github.com/SSStingg/SWizardNeo.git
cd SWizardNeo
brew install libusb libmtp pkg-config
./Build-SWizardNeo.command
```

스크립트가 앱을 빌드해 `/Applications`에 설치하고 실행합니다.

- 첫 FTP 연결 시 macOS가 로컬 네트워크 권한을 묻습니다 — 허용하세요.
- 다운로드한 복사본의 첫 실행을 macOS가 막으면 `xattr -dr com.apple.quarantine /Applications/SWizardNeo.app`를 실행하세요(직접 빌드해 설치한 경우 스크립트가 격리 속성을 이미 제거합니다).

### 문제 해결(새 Mac)

- **`brew: command not found`** — Homebrew 자체가 아직 설치되지 않았습니다. 설치한 뒤 셸에 불러오세요:
  ```bash
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> ~/.zprofile
  eval "$(/opt/homebrew/bin/brew shellenv)"
  ```
- **`git`이 개발자 도구 설치를 요구하거나 `invalid developer directory` / 라이선스 오류** — App Store에서 **Xcode**를 설치하세요(Command Line Tools만으로는 부족합니다: 빌드 스크립트와 MTP 모드는 `/Applications/Xcode.app`를 사용). 한 번 연 뒤 실행:
  ```bash
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  sudo xcodebuild -license accept
  xcodebuild -runFirstLaunch
  ```
  `swift build`가 Swift tools 버전 오류를 내면 App Store에서 Xcode를 업데이트하세요(Xcode 16 이상).
- **`libmtp.h` / `libusb.h` file not found** — 의존성이 없거나 Homebrew가 Apple Silicon 네이티브가 아닙니다(MTP 모드는 `/opt/homebrew`를 찾습니다). `which brew`가 `/opt/homebrew/bin/brew`, `uname -m`이 `arm64`(Rosetta 터미널 아님)인지 확인 후:
  ```bash
  brew install libusb libmtp pkg-config
  pkg-config --modversion libusb-1.0 libmtp
  ```
- **빌드 스크립트 `Permission denied`**(zip으로 받은 경우 등):
  ```bash
  chmod +x Build-SWizardNeo.command scripts/build-app.sh scripts/bundle-dylibs.sh
  ```
- **빌드 실패인데 오류가 안 보임** — 스크립트는 조용히 빌드합니다. 직접 실행해 실제 오류를 보세요:
  ```bash
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build -c release 2>&1 | grep -E 'error:' | head -30
  ```
- **`/Applications` 설치 실패** — 실행 중인 SWizardNeo를 종료하고 관리자 계정으로 빌드하세요. `sudo ./Build-SWizardNeo.command`는 쓰지 마세요(빌드 파일이 root 소유가 되어 다음 빌드가 깨집니다).
- **FTP 연결 안 되고 권한 창도 안 뜸** — 수동 허용: 시스템 설정 → 개인정보 보호 및 보안 → 로컬 네트워크 → SWizardNeo 켜기.

## 감사

업스트림 프로젝트 [Flagrare/swizard](https://github.com/Flagrare/swizard)와 원작자 **Flagrare**에게 특별히 감사드립니다. SWizardNeo는 그 작업을 바탕으로 수정한 것입니다. 감사합니다! 유지보수: **SSStingg**.

## 라이선스

[GNU General Public License v3.0](LICENSE)
