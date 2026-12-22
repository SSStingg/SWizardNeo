# SWizardNeo MTP 文件管理真机探针

一次性探针程序，在真机上验证 DBI MTP 文件操作的未知数，决定文件管理
（Transmit 式浏览所有分区传文件）怎么做。对应研究报告第 4 节清单。

## 前置

1. Switch Lite 开机进虚拟系统，打开 DBI，选 **Run MTP responder**，停在该画面。
2. USB 数据线连 Mac（充电线不行）。
3. 关掉 SWizardNeo 和 OpenMTP，别让它们占着设备。
4. Mac 已装依赖：`brew install libusb libmtp pkg-config`（装 SWizardNeo 时已装过）。

## 跑法

```bash
cd ~/swizard && git pull && ./probe/run-probe.sh
```

输一次管理员密码（macOS 内核驱动接管 MTP 设备，分离驱动需要 root，
与 SWizardNeo 的 MTP 安装同一原理）。全程约一分钟内，contents 目录大时
列目录那步会久一点。

## 它会做什么

依次验证并逐条打印 PASS/FAIL，最后给汇总表：

- a. 列全部存储分区（编号、名称、读写、容量/剩余）
- b. 列 SD 卡根目录
- c. 列 `atmosphere/contents` 子目录
- d. 上传测试 txt 到 SD 根目录并回查
- e. **新建文件夹再往里上传（命门）**：DBI 是否拒绝往 MTP 新建的子文件夹
  写文件；立即上传被拒时自动试「刷新后重试」并分别记录
- f. 金手指路径全链路：逐层建
  `atmosphere/contents/0100000000000000/cheats` 并上传测试 txt
- g. 同名覆盖：先试直接覆盖（预期被拒），再先删再发
- h. rename 试探
- i. 清理：只删探针自己建的文件/目录，绝不删已有内容
  （金手指目录已存在时只删测试 txt）
- j. 中文文件名上传/列出/删除

每步失败不中断后续能跑的步骤，错误栈原文会打印出来。

## 退出码

- `0`：全部步骤 PASS
- `2`：有步骤 FAIL
- `3`：无 FAIL，但有 SKIP 或未全跑完（汇总表看哪步跳过）
- `1`：没连上设备，或依赖缺失/编译失败（探针本体没跑起来）

## 结果回传

把终端**全部输出**截图，或全选复制粘贴回来。汇总表在最后，
但中间的错误栈同样重要，别只截汇总。
