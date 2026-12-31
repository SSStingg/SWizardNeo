<!-- SWizardNeo: macOS Nintendo Switch file transfer and game installer with MTP file manager, DBIbackend USB install, FTP wireless install and Hekate USB one-click Atmosphere pack upgrade. Keywords: macOS, Nintendo Switch, file transfer, MTP, DBI, DBIbackend, FTP, Hekate, Atmosphere, NSP, NSZ, XCI, XCZ, Apple Silicon. -->

<div align="center">
  <img src="Assets/logo.png" width="120" alt="SWizardNeo logo" />
  <h1>SWizardNeo</h1>
  <p><b>macOS 上 Nintendo Switch 传文件、装游戏一站式工具——MTP、DBIbackend、FTP、Hekate USB 四模式合一。</b></p>
</div>

[English](README.md) · [简体中文](README.zh-Hans.md) · [繁體中文](README.zh-Hant.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Français](README.fr.md) · [Español](README.es.md) · [हिन्दी](README.hi.md) · [العربية](README.ar.md) · [Deutsch](README.de.md) · [Italiano](README.it.md) · [Português](README.pt.md) · [Nederlands](README.nl.md) · [Русский](README.ru.md)

<div align="center">
<h2>一个程序，搞定 Mac 与 Switch 的一切。</h2>
<p><b>连接 · 传文件 · 装游戏 · 升级大气层整合包</b></p>
<p>不用再换来换去。SWizardNeo 连接 Mac 与 Switch，文件管理、游戏安装、大气层整合包升级，一站全部解决。</p>
</div>


## 功能亮点

- **四种连接模式**合一，总有一种能用
- 拖放 `.nsp` / `.nsz` / `.xci` / `.xcz`，安装队列可重试
- 实时传输速度与剩余时间
- 取消干净，Switch 不会卡在等待
- 设备信息：型号、固件、大气层与 hekate 版本、存储用量

![Device info](docs/screenshots/device-info.png)

## 四种传输模式

### MTP — 全分区文件管理

浏览 DBI 全部存储分区（SD 卡、机身内存、已安装游戏、存档、相册、卡带）：上传、下载、改名、删除、新建文件夹。把游戏拖到 **5 / 6 安装入口**即安装。Apple Silicon + macOS Tahoe 上其他 MTP 工具失效时它能用；每次连接输一次管理员密码。

- Switch 上: DBI → **Run MTP responder**

![MTP](docs/screenshots/mtp.png)

### DBIbackend — USB 装游戏最快

拖入游戏，USB 直接安装，带队列、重试与断线重连。不用管理员密码。

- Switch 上: DBI → **Run DBI backend**

![DBIbackend](docs/screenshots/dbibackend.png)

### FTP — 无线装游戏

Wi-Fi 无线安装，不用插线。多台 Switch 可存设备档案（名称+地址），下拉选择即可。

- Switch 上: DBI → **Start FTP**

<!-- Screenshot placeholder: docs/screenshots/ftp.png -->
<!-- ![ftp](docs/screenshots/ftp.png) -->

_截图待补。_

### Hekate USB — 一键升级整合包

SD 卡挂成 U 盘：不用拔卡管理文件，或一键升级大气层整合包（先预览再确认）——保留 `switch`、`Nintendo`、`emuMMC` 不动，金手指合并保留。整合包文件夹须含 `atmosphere` 与 `bootloader`。完事安全弹出，不用管理员密码。

- Switch 上: hekate → **Tools → USB Mass Storage → SD Card**

![Hekate USB](docs/screenshots/hekate-usb.png)

![One-click upgrade](docs/screenshots/upgrade.png)

## 多语言

14 种语言，自动识别 Mac 系统语言，右上角可切换（阿拉伯语 RTL）：

English · 简体中文 · 繁體中文 · 日本語 · 한국어 · Français · Español · हिन्दी · العربية (RTL) · Deutsch · Italiano · Português · Nederlands · Русский

![Languages](docs/screenshots/languages.png)

## 构建与安装

需要 macOS 15 或更高（Apple Silicon）。下载的 App 无需 Homebrew 或其他依赖，MTP 库已随包打包；从源码构建需要 Xcode 与 Homebrew 依赖。

克隆仓库、安装依赖，然后构建：

```bash
git clone https://github.com/SSStingg/SWizardNeo.git
cd SWizardNeo
brew install libusb libmtp pkg-config
./Build-SWizardNeo.command
```

脚本会构建应用、安装到 `/Applications` 并启动。

- 首次 FTP 连接 macOS 会询问本地网络权限，点允许。
- 若 macOS 拦截下载版首次启动，运行 `xattr -dr com.apple.quarantine /Applications/SWizardNeo.app`（自己构建安装的，脚本已自动清除隔离属性）。

### 常见问题（全新 Mac）

- **`brew: command not found`**——还没装 Homebrew 本身。先装它，再加载到终端：
  ```bash
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> ~/.zprofile
  eval "$(/opt/homebrew/bin/brew shellenv)"
  ```
- **`git` 提示安装开发者工具，或报 `invalid developer directory` / 许可协议错误**——从 App Store 装 **Xcode**（只装 Command Line Tools 不够：构建脚本和 MTP 模式都用 `/Applications/Xcode.app`），打开一次后运行：
  ```bash
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  sudo xcodebuild -license accept
  xcodebuild -runFirstLaunch
  ```
  若 `swift build` 报 Swift tools 版本问题，在 App Store 更新 Xcode（需要 Xcode 16 或更高）。
- **`libmtp.h` / `libusb.h` file not found**——依赖没装，或 Homebrew 不是 Apple Silicon 原生版（MTP 模式找的是 `/opt/homebrew`）。确认 `which brew` 输出 `/opt/homebrew/bin/brew`、`uname -m` 输出 `arm64`（终端没开 Rosetta），然后：
  ```bash
  brew install libusb libmtp pkg-config
  pkg-config --modversion libusb-1.0 libmtp
  ```
- **运行构建脚本报 `Permission denied`**（比如下载的是 zip 包）：
  ```bash
  chmod +x Build-SWizardNeo.command scripts/build-app.sh scripts/bundle-dylibs.sh
  ```
- **构建失败但看不到错误**——脚本是静默构建，手动跑一遍看真错误：
  ```bash
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build -c release 2>&1 | grep -E 'error:' | head -30
  ```
- **装到 `/Applications` 失败**——先退出正在运行的 SWizardNeo，并用管理员账号构建。不要用 `sudo ./Build-SWizardNeo.command`（构建文件变 root 所有，后续构建会坏）。
- **FTP 连不上且没弹权限窗**——手动放行：系统设置 → 隐私与安全性 → 本地网络 → 打开 SWizardNeo。

## 版本记录

### v1.0.7

- 可靠性与安全修复：升级暂存读取失败不再误判完成，文件替换可回滚，备份完好判定不再只看目录名。
- 取消改为显式判定，大文件夹展开和 Hekate 整合包合并中可取消，所有语言一致。
- 大文件夹展开与跨卷拷贝移到后台，界面不再卡住。
- FTP 加固：响应行长上限、读中断重试、数据连接地址回退。
- 外部进程加超时；重连失败走重连预算，不再直接判安装失败。
- 补齐 14 种语言缺失的本地化文案。
- 界面与网页版同步：去掉重复的传输模式行、模式卡片调矮、SD 卡安装入口高亮、Title Mode 提示居中、默认窗口高度降低。

### v1.0.6

- 修复 DBI/MTP 高速安装时速度显示归零。
- 重置安装不再断开新启动的会话。
- FTP 发送/接收中检查取消，避免写入复用的 socket。

### v1.0.5

- 升级安全：续做/回滚校验 SD 卡身份，弹窗期间换卡不会再删错卡文件。
- 中止升级时移回金手指失败保留暂存与记录，不再删掉唯一副本。
- 备份缺失与记录落盘失败如实报错，删旧前中止。
- 特权 MTP 助手加固：安装清单严格校验、暂存权限、僵尸进程回收、日志防符号链接。
- 自更新原子替换，更新途中应用不消失。
- 删除死代码；上传提示不再显红；语言切换保留窗口状态。

### v1.0.4

- MTP 打开就能用：助手预编译、libusb/libmtp 随包打包，无需 Homebrew。
- 一键升级大气层改暂存法：新包先拷进卡上暂存并校验，再动旧文件，6 步进度窗口全程可见。
- 升级中断插回线可接着做；中断弹窗说明原因，慢卡一直等不判死。
- 升级弹窗居中主窗口。

## 致谢

特别感谢上游项目 [Flagrare/swizard](https://github.com/Flagrare/swizard) 及原作者 **Flagrare**，SWizardNeo 是在其基础上修改，谢谢！维护者 **SSStingg**。

## 协议

[GNU General Public License v3.0](LICENSE)
