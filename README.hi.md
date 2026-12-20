<!-- SWizardNeo: macOS Nintendo Switch file transfer and game installer with MTP file manager, DBIbackend USB install, FTP wireless install and Hekate USB one-click Atmosphere pack upgrade. Keywords: macOS, Nintendo Switch, file transfer, MTP, DBI, DBIbackend, FTP, Hekate, Atmosphere, NSP, NSZ, XCI, XCZ, Apple Silicon. -->

<div align="center">
  <img src="Assets/logo.png" width="120" alt="SWizardNeo logo" />
  <h1>SWizardNeo</h1>
  <p><b>macOS पर Nintendo Switch के लिए ऑल-इन-वन फ़ाइल ट्रांसफ़र और गेम इंस्टॉल टूल — MTP, DBIbackend, FTP और Hekate USB एक ही ऐप में।</b></p>
</div>

[English](README.md) · [简体中文](README.zh-Hans.md) · [繁體中文](README.zh-Hant.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Français](README.fr.md) · [Español](README.es.md) · [हिन्दी](README.hi.md) · [العربية](README.ar.md) · [Deutsch](README.de.md) · [Italiano](README.it.md) · [Português](README.pt.md) · [Nederlands](README.nl.md) · [Русский](README.ru.md)

<div align="center">
<h2>आपके Mac और Switch के बीच सब कुछ, एक ही ऐप में।</h2>
<p><b>कनेक्ट · फ़ाइल ट्रांसफ़र · गेम इंस्टॉल · Atmosphere पैक अपग्रेड</b></p>
<p>अब अलग-अलग टूल नहीं। SWizardNeo आपके Mac को Switch से जोड़ता है, फ़ाइलें संभालता है, गेम इंस्टॉल करता है और Atmosphere पैक अपग्रेड करता है — सब एक ही जगह।</p>
</div>


## मुख्य विशेषताएँ

- एक ऐप में **चार कनेक्शन मोड** — कोई न कोई हमेशा काम करता है
- `.nsp` / `.nsz` / `.xci` / `.xcz` ड्रैग और ड्रॉप, रीट्राई वाली इंस्टॉल कतार
- लाइव ट्रांसफ़र गति और शेष समय
- साफ़ कैंसिल — Switch कभी इंतज़ार में नहीं अटकता
- डिवाइस जानकारी: मॉडल, फ़र्मवेयर, Atmosphere व hekate संस्करण, स्टोरेज उपयोग

![Device info](docs/screenshots/device-info.png)

## चार ट्रांसफ़र मोड

### MTP — पूरा फ़ाइल मैनेजर

DBI के सभी स्टोरेज पार्टिशन देखें (SD कार्ड, आंतरिक मेमोरी, इंस्टॉल गेम, सेव, एल्बम, कार्ट्रिज): अपलोड, डाउनलोड, नाम बदलें, हटाएँ, फ़ोल्डर बनाएँ। गेम को **5 / 6 इंस्टॉल एंट्री** पर ड्रैग करें तो इंस्टॉल हो जाएगा। Apple Silicon + macOS Tahoe पर भी चलता है जहाँ दूसरे MTP टूल फेल होते हैं; हर कनेक्शन पर एक बार एडमिन पासवर्ड माँगता है।

- Switch पर: DBI → **Run MTP responder**

![MTP](docs/screenshots/mtp.png)

### DBIbackend — सबसे तेज़ USB इंस्टॉल

गेम ड्रैग करें और USB से इंस्टॉल करें — कतार, रीट्राई और ऑटो-रीकनेक्ट के साथ। एडमिन पासवर्ड नहीं चाहिए।

- Switch पर: DBI → **Run DBI backend**

![DBIbackend](docs/screenshots/dbibackend.png)

### FTP — वायरलेस इंस्टॉल

Wi-Fi से इंस्टॉल, केबल नहीं। कई Switch के लिए डिवाइस प्रोफ़ाइल (नाम + पता) सेव करें।

- Switch पर: DBI → **Start FTP**

<!-- Screenshot placeholder: docs/screenshots/ftp.png -->
<!-- ![ftp](docs/screenshots/ftp.png) -->

_स्क्रीनशॉट जल्द आ रहा है।_

### Hekate USB — एक क्लिक में पैक अपग्रेड

SD कार्ड ड्राइव की तरह माउंट होता है: कार्ड निकाले बिना फ़ाइलें संभालें, या प्रीव्यू के साथ एक क्लिक में Atmosphere पैक अपग्रेड करें — `switch`, `Nintendo` और `emuMMC` सुरक्षित रहते हैं, चीट्स मर्ज होते हैं। पैक फ़ोल्डर में `atmosphere` और `bootloader` होना चाहिए। अंत में सुरक्षित इजेक्ट, एडमिन पासवर्ड नहीं।

- Switch पर: hekate → **Tools → USB Mass Storage → SD Card**

![Hekate USB](docs/screenshots/hekate-usb.png)

![One-click upgrade](docs/screenshots/upgrade.png)

## भाषाएँ

14 भाषाएँ, macOS से स्वतः पहचानी जाती हैं, ऊपर-दाएँ से बदल सकते हैं (अरबी RTL):

English · 简体中文 · 繁體中文 · 日本語 · 한국어 · Français · Español · हिन्दी · العربية (RTL) · Deutsch · Italiano · Português · Nederlands · Русский

![Languages](docs/screenshots/languages.png)

## बिल्ड और इंस्टॉल

macOS 15 या नया (Apple Silicon), Xcode और Homebrew डिपेंडेंसी चाहिए।

रिपॉज़िटरी क्लोन करें, डिपेंडेंसी इंस्टॉल करें, फिर बिल्ड करें:

```bash
git clone https://github.com/SSStingg/SWizardNeo.git
cd SWizardNeo
brew install libusb libmtp pkg-config
./Build-SWizardNeo.command
```

स्क्रिप्ट ऐप बिल्ड करके `/Applications` में इंस्टॉल करती है और चलाती है।

- पहले FTP कनेक्शन पर macOS लोकल नेटवर्क अनुमति माँगेगा — Allow दबाएँ।
- डाउनलोड की गई कॉपी को macOS पहली बार खुलने से रोके तो चलाएँ: `xattr -dr com.apple.quarantine /Applications/SWizardNeo.app` (खुद बिल्ड करके इंस्टॉल करने पर स्क्रिप्ट क्वारंटीन पहले ही हटा देती है)।

### समस्या समाधान (नया Mac)

- **`brew: command not found`** — Homebrew खुद अभी इंस्टॉल नहीं है। पहले उसे इंस्टॉल करें, फिर शेल में लोड करें:
  ```bash
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> ~/.zprofile
  eval "$(/opt/homebrew/bin/brew shellenv)"
  ```
- **`git` डेवलपर टूल्स इंस्टॉल करने को कहे, या `invalid developer directory` / लाइसेंस त्रुटि** — App Store से **Xcode** इंस्टॉल करें (केवल Command Line Tools काफी नहीं: स्क्रिप्ट और MTP मोड `/Applications/Xcode.app` इस्तेमाल करते हैं), एक बार खोलकर चलाएँ:
  ```bash
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  sudo xcodebuild -license accept
  xcodebuild -runFirstLaunch
  ```
  अगर `swift build` Swift tools वर्शन की शिकायत करे तो App Store में Xcode अपडेट करें (Xcode 16 या नया)।
- **`libmtp.h` / `libusb.h` file not found** — डिपेंडेंसी नहीं हैं, या Homebrew Apple Silicon नेटिव नहीं है (MTP मोड `/opt/homebrew` में ढूँढता है)। जाँचें `which brew` = `/opt/homebrew/bin/brew` और `uname -m` = `arm64` (Rosetta टर्मिनल नहीं), फिर:
  ```bash
  brew install libusb libmtp pkg-config
  pkg-config --modversion libusb-1.0 libmtp
  ```
- **स्क्रिप्ट पर `Permission denied`** (जैसे zip डाउनलोड किया हो):
  ```bash
  chmod +x Build-SWizardNeo.command scripts/build-app.sh scripts/bundle-dylibs.sh
  ```
- **बिल्ड फेल पर त्रुटि नहीं दिखती** — स्क्रिप्ट चुपचाप बिल्ड करती है; असली त्रुटि देखने के लिए खुद चलाएँ:
  ```bash
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build -c release 2>&1 | grep -E 'error:' | head -30
  ```
- **`/Applications` में इंस्टॉल फेल** — चल रहा SWizardNeo बंद करें और एडमिन खाते से बिल्ड करें। `sudo ./Build-SWizardNeo.command` न चलाएँ (root की फाइलें अगले बिल्ड तोड़ती हैं)।
- **FTP जुड़ नहीं रहा और अनुमति विंडो भी नहीं आई** — हाथ से अनुमति दें: System Settings → Privacy & Security → Local Network → SWizardNeo चालू करें।

## श्रेय

अपस्ट्रीम प्रोजेक्ट [Flagrare/swizard](https://github.com/Flagrare/swizard) और उसके लेखक **Flagrare** का विशेष धन्यवाद — SWizardNeo उन्हीं के काम पर आधारित एक संशोधित संस्करण है। धन्यवाद! रखरखाव: **SSStingg**।

## लाइसेंस

[GNU General Public License v3.0](LICENSE)
