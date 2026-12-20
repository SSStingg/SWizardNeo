<!-- SWizardNeo: macOS Nintendo Switch file transfer and game installer with MTP file manager, DBIbackend USB install, FTP wireless install and Hekate USB one-click Atmosphere pack upgrade. Keywords: macOS, Nintendo Switch, file transfer, MTP, DBI, DBIbackend, FTP, Hekate, Atmosphere, NSP, NSZ, XCI, XCZ, Apple Silicon. -->

<div align="center">
  <img src="Assets/logo.png" width="120" alt="SWizardNeo logo" />
  <h1>SWizardNeo</h1>
  <p><b>أداة macOS الشاملة لنقل الملفات وتثبيت الألعاب على Nintendo Switch — MTP وDBIbackend وFTP وHekate USB في تطبيق واحد.</b></p>
</div>

[English](README.md) · [简体中文](README.zh-Hans.md) · [繁體中文](README.zh-Hant.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Français](README.fr.md) · [Español](README.es.md) · [हिन्दी](README.hi.md) · [العربية](README.ar.md) · [Deutsch](README.de.md) · [Italiano](README.it.md) · [Português](README.pt.md) · [Nederlands](README.nl.md) · [Русский](README.ru.md)

<div dir="rtl" lang="ar">

<div align="center">
<h2>تطبيق واحد لكل شيء بين Mac وSwitch.</h2>
<p><b>الاتصال · نقل الملفات · تثبيت الألعاب · ترقية حزمة Atmosphere</b></p>
<p>لا حاجة بعد اليوم للتنقل بين الأدوات. يصل SWizardNeo جهاز Mac بجهاز Switch، ويدير ملفاتك، ويثبّت ألعابك، ويرقّي حزمة Atmosphere — كل ذلك في مكان واحد.</p>
</div>


## أبرز الميزات

- **أربعة أوضاع اتصال** في تطبيق واحد — أحدها يعمل دائمًا
- اسحب وأفلت `.nsp` / `.nsz` / `.xci` / `.xcz`، مع قائمة تثبيت وإعادة محاولة
- سرعة النقل والوقت المتبقي مباشرة
- إلغاء نظيف — لا يبقى Switch عالقًا في الانتظار
- معلومات الجهاز: الطراز، البرنامج الثابت، إصدارا Atmosphere وhekate، استخدام التخزين

![Device info](docs/screenshots/device-info.png)

## أوضاع النقل الأربعة

### MTP — مدير ملفات كامل

تصفّح كل أقسام تخزين DBI (بطاقة SD، الذاكرة الداخلية، الألعاب المثبتة، الحفظ، الألبوم، الخرطوشة): رفع، تنزيل، إعادة تسمية، حذف، إنشاء مجلدات. اسحب اللعبة إلى **مدخلي التثبيت 5 / 6** لتثبيتها. يعمل على Apple Silicon + macOS Tahoe حيث تفشل أدوات MTP الأخرى؛ يطلب كلمة مرور المسؤول مرة واحدة لكل اتصال.

- على Switch: DBI → **Run MTP responder**

![MTP](docs/screenshots/mtp.png)

### DBIbackend — أسرع تثبيت عبر USB

اسحب الألعاب وثبّتها عبر USB، مع قائمة انتظار وإعادة محاولة وإعادة اتصال تلقائية. دون كلمة مرور مسؤول.

- على Switch: DBI → **Run DBI backend**

![DBIbackend](docs/screenshots/dbibackend.png)

### FTP — تثبيت لاسلكي

ثبّت عبر Wi-Fi دون كابل. احفظ ملفات تعريف الأجهزة (الاسم + العنوان) لعدة أجهزة Switch.

- على Switch: DBI → **Start FTP**

<!-- Screenshot placeholder: docs/screenshots/ftp.png -->
<!-- ![ftp](docs/screenshots/ftp.png) -->

_لقطة الشاشة قادمة قريبًا._

### Hekate USB — ترقية الحزمة بنقرة واحدة

تُركَّب بطاقة SD كقرص: أدِر الملفات دون إخراج البطاقة، أو رقِّ حزمة Atmosphere بنقرة واحدة مع معاينة أولًا — يُحتفظ بـ `switch` و`Nintendo` و`emuMMC` وتُدمج الغشّات. يجب أن يحتوي مجلد الحزمة على `atmosphere` و`bootloader`. إخراج آمن عند الانتهاء، دون كلمة مرور مسؤول.

- على Switch: hekate → **Tools → USB Mass Storage → SD Card**

![Hekate USB](docs/screenshots/hekate-usb.png)

![One-click upgrade](docs/screenshots/upgrade.png)

## اللغات

14 لغة، تُكتشف تلقائيًا من macOS ويمكن تبديلها من الأعلى (العربية RTL):

English · 简体中文 · 繁體中文 · 日本語 · 한국어 · Français · Español · हिन्दी · العربية (RTL) · Deutsch · Italiano · Português · Nederlands · Русский

![Languages](docs/screenshots/languages.png)

## البناء والتثبيت

يتطلب macOS 15 أو أحدث (Apple Silicon) وXcode واعتماديات Homebrew.

استنسخ المستودع وثبّت الاعتماديات ثم ابنِ:

```bash
git clone https://github.com/SSStingg/SWizardNeo.git
cd SWizardNeo
brew install libusb libmtp pkg-config
./Build-SWizardNeo.command
```

يبني السكربت التطبيق ويثبّته في `/Applications` ويشغّله.

- عند أول اتصال FTP يطلب macOS إذن الشبكة المحلية — اضغط «السماح».
- إذا منع macOS التشغيل الأول لنسخة منزّلة: `xattr -dr com.apple.quarantine /Applications/SWizardNeo.app` (السكربت يزيل الحجر تلقائيًا عند البناء الذاتي).

### استكشاف الأخطاء (Mac جديد)

- **`brew: command not found`** — Homebrew نفسه غير مثبّت بعد. ثبّته ثم حمّله في الصدفة:
  ```bash
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> ~/.zprofile
  eval "$(/opt/homebrew/bin/brew shellenv)"
  ```
- **`git` يطلب أدوات المطوّر، أو أخطاء `invalid developer directory` / الترخيص** — ثبّت **Xcode** من App Store (أدوات Command Line Tools وحدها لا تكفي: السكربت ووضع MTP يستخدمان `/Applications/Xcode.app`)، افتحه مرة ثم:
  ```bash
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  sudo xcodebuild -license accept
  xcodebuild -runFirstLaunch
  ```
  إذا اشتكى `swift build` من إصدار Swift tools فحدّث Xcode في App Store (Xcode 16 أو أحدث).
- **`libmtp.h` / `libusb.h` file not found** — الاعتماديات ناقصة أو Homebrew ليس إصدار Apple Silicon الأصلي (وضع MTP يبحث في `/opt/homebrew`). تأكد أن `which brew` يعطي `/opt/homebrew/bin/brew` و`uname -m` يعطي `arm64` (ليس طرفية Rosetta)، ثم:
  ```bash
  brew install libusb libmtp pkg-config
  pkg-config --modversion libusb-1.0 libmtp
  ```
- **`Permission denied` عند تشغيل السكربت** (نزّلته zip مثلًا):
  ```bash
  chmod +x Build-SWizardNeo.command scripts/build-app.sh scripts/bundle-dylibs.sh
  ```
- **البناء يفشل دون إظهار الخطأ** — السكربت يبني بصمت؛ شغّله يدويًا لرؤية الخطأ الحقيقي:
  ```bash
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build -c release 2>&1 | grep -E 'error:' | head -30
  ```
- **فشل التثبيت في `/Applications`** — أغلق SWizardNeo إن كان يعمل وابنِ من حساب مسؤول. لا تستخدم `sudo ./Build-SWizardNeo.command` (ملفات root تكسّر البناءات التالية).
- **FTP لا يتصل ولم تظهر نافذة الإذن** — اسمح يدويًا: إعدادات النظام ← الخصوصية والأمن ← الشبكة المحلية ← فعّل SWizardNeo.

## الشكر

شكر خاص للمشروع الأصلي [Flagrare/swizard](https://github.com/Flagrare/swizard) ومؤلفه **Flagrare** — SWizardNeo نسخة معدّلة مبنية على عملهم. شكرًا! الصيانة: **SSStingg**.

## الترخيص

ترخيص GNU GPL v3.

</div>
