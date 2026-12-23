# 免 Mac 安装（实验性，未真机验证）

**简体中文** · [安装教程](install.md)

> [!WARNING]
> 这条路径 **2026-12-23 刚适配完成，尚未在真机上验证过拼出的系统盘能启动**。上游 xnulinux 的同款阶段式拼盘在 Ubuntu 26.04 arm64 上拼出过可启动的 hosted macOS 27.2；本项目的裸机分区布局、26C62 默认 profile 和 x1e Data 定制集都还没有第一次真机运行记录。第一次尝试请只在备用机上、且已按[安装教程第 2 步](install.md#2-备份与恢复路径)备份 ESP/GPT 后进行。验证结果（成功或失败的日志）欢迎反馈。

[安装教程第 4.2 步](install.md)制作系统盘需要一台 Apple 芯片 Mac（tart 走 Apple 安装器恢复 IPSW，再用 xnulinux 的 `mk-macvm-disk.sh` 定制 Data 卷）。没有 Mac 时，可以用 `tools/macless/build-disk-linux.sh` 在 Yoga 本机的 aarch64 Linux 上直接拼出同样布局的系统盘镜像 `mac.img`，替代 4.2 步的第 1、2 小步；之后写盘（dd）、填 UUID、构建内核、部署的步骤与官方路径完全一致。

## 原理与来源

脚本改编自 [mklikushin/xnulinux](https://github.com/mklikushin/xnulinux) 的 `tools/cloud/vm/build-disk-linux.sh` + `disk_linux.py`（GPL-2.0-only，固定提交 `299d08b`，本仓库 `tools/macless/` 下的同名文件保留 GPL 头）。它不下载完整 IPSW，而是按 HTTP Range 从 Apple 更新服务器只拉恢复镜像的 6 个成员（约 13.8 GB / 25.6 GB），按 Apple manifest 校验、解密其中两个加密成员，再在本地拼盘：

- 主 APFS 容器：System 卷（OS cryptex 已合并进去，dyld 无嫁接也能找到库）、Data、Preboot（App cryptex）、VM、Update；
- iSC 容器：`iSCPreboot`、`xART`、`Hardware` 三个空卷（与 Apple 安装器在 tart 镜像里造的相同三卷；launchd 的 mount-phase-1 找不到 xART 卷会停住启动）。

与 xnulinux hosted 布局的差异（为裸机做的适配）：

| 项 | xnulinux hosted | 本项目免 Mac |
| --- | --- | --- |
| 分区顺序 | iSC 在前、主容器在后 | **主 APFS 容器在前、501 MiB iSC 紧随其后**（前 500 MiB iBootSystemContainer、末 1 MiB 留白内核日志环），与[安装教程第 3 步](install.md#3-给-macos-分区)的分区一致，可分别 dd |
| iSC 卷 | iSCPreboot/xART/Hardware/Recovery 四卷 | 三卷（无 Recovery，与 tart 镜像一致）；脚本校验三卷齐全、塞不进 500 MiB 就报错 |
| Data 定制 | hosted 调优集（禁用蓝牙/音频等无硬件守护进程、CPU 渲染调优） | 本项目[第 8 步](install.md#8-进入桌面后的设置)清单（见下）；本机有蓝牙/音频硬件，**不禁用**那些守护进程 |
| GPU bundle | 必填 CPU Metal bundle | 可选预置已构建的 `NativeAdrenoMetalV2.bundle`；不给也能拼盘，首启走 safe CPU 渲染入口，之后再装 |

依赖与许可（全部运行时 fetch 到工作目录，不进本仓库；版本钉在 `tools/macless/build-disk-linux.lock`）：

- [macOS-DroidVM](https://github.com/Droid-VM/macOS-DroidVM)（**无许可证文件**）：Range 拉取与离线 APFS 工具，只 fetch 运行、不拷贝不修改；
- [mklikushin/xnulinux](https://github.com/mklikushin/xnulinux)（GPL-2.0-only）：`gui-user.py` 建本地用户、`apfs-alloc-count.py` 修正块计数；
- [linux-apfs-rw](https://github.com/linux-apfs/linux-apfs-rw) / [apfsprogs](https://github.com/linux-apfs/apfsprogs)（GPL-2.0-only）：Linux APFS 驱动（为当前内核编译 `apfs.ko`）与 `mkapfs`；
- [blacktop/ipsw](https://github.com/blacktop/ipsw)（MIT）：向 Apple 密钥服务器取解密密钥、解密 AEA 成员。

仓库里不含任何 Apple 文件；系统文件只从 Apple 服务器下载到你本机。

## 前置条件

- Yoga 本机的 **aarch64 Linux**（与安装教程第 1 步相同），`sudo` 免密（脚本以 `sudo -n` 调用；root 只用于加载 `apfs.ko`、loop 设备、挂载、`mkapfs` 和往挂载卷里写文件）；
- 当前内核的头文件（编译 `apfs.ko` 用；Debian/Ubuntu 系是 `linux-headers-$(uname -r)`，`--install-deps` 可代装缺失的 apt 包）。上游只在 Ubuntu 26.04 arm64（内核 7.0、4 KB 页）完整跑通过；其他发行版/内核版本未验证，`apfs.ko` 编不过或挂载崩溃是首要排查点；
- 磁盘空间：工作目录峰值约 **28 GB**（下载与工具），`mac.img` 稀疏文件实际约 24 GB；
- 已按[安装教程第 3 步](install.md#3-给-macos-分区)建好 APFS 分区 `pA` 与紧邻的 501 MiB iSC 分区 `pI`（拼盘本身不碰 NVMe，写盘在后面手动 dd）。

## 步骤

0. 先跑只读自检（不写盘、不装东西；架构/内核头文件/工具/空间/密码文件权限，并只读展示目标分区候选，dd 命令只打印不执行）：

   ```bash
   tools/macless/verify-host.sh --password-file ~/macless-password.txt
   ```

   硬检查全过（exit 0）再继续；`apfs.ko` 能否编译只做分级提示（gcc/make/头文件齐全），真编译在拼盘 `deps` 阶段。

1. 准备密码文件（macOS 管理员用户密码，第一行；权限必须 600）：

   ```bash
   umask 077 && printf '%s\n' '你的密码' > ~/macless-password.txt
   ```

2. 拼盘（`--size-gib` 不要超过 `pA` 的大小；默认 100，用户 `x1e`，macOS 27.3 **26C62**）：

   ```bash
   tools/macless/build-disk-linux.sh --out ~/macless-out --password-file ~/macless-password.txt --size-gib 100
   ```

   六个阶段 `preflight → deps → inputs → image → stage → finish` 逐个可断点续跑：中断后重跑同一命令即可，已完成且校验通过的阶段会跳过。每阶段日志在 `~/macless-out-work/logs/`。

   可选项：`--user NAME` 改用户名；`--ssh-key ~/.ssh/id_ed25519.pub` 预置 SSH 公钥并开启远程登录；`--autologin off` 关自动登录；`--gpu-bundle <NativeAdrenoMetalV2.bundle 路径>` 预置已构建的 GPU bundle；`--absentd <x1e-absentd 路径>` 预置已构建并签名的 absentd。

3. 产物在 `~/macless-out/`：`mac.img`（整盘镜像，分区 1 = APFS、分区 2 = iSC）、`mac.conf`（`ROOT_UUID` / `BOOT_UUID` / `MACOS`）、`trustcache.bin`（该 build 的静态信任缓存）。写盘与官方路径相同，**写之前务必再核对一次分区编号**（`lsblk -o NAME,SIZE,PARTTYPENAME,PARTLABEL /dev/nvme0n1`）：

   ```bash
   sudo losetup -Pf --show ~/macless-out/mac.img
   ```

   假设输出 `/dev/loop0`，镜像分区 1 是 APFS、分区 2 是 iSC（注意与 tart 镜像的顺序相反）：

   ```bash
   sudo dd if=/dev/loop0p1 of=/dev/nvme0n1pA bs=4M conv=fsync status=progress
   sudo dd if=/dev/loop0p2 of=/dev/nvme0n1pI bs=4M conv=fsync status=progress
   sudo losetup -d /dev/loop0
   ```

4. 回到[安装教程第 5 步](install.md#5-生成本机配置序列号与磁盘)：`X1E_ROOT_UUID` / `X1E_BOOT_UUID` 填 `mac.conf` 里的 `ROOT_UUID` / `BOOT_UUID`。第 6 步构建时 `export X1E_MACOS_BUILD=custom`，信任缓存**必须与系统盘同一 build**：默认 profile 是 26C62，就用 26C62 的 IPSW 生成（`tools/build-trustcache.py --ipsw UniversalMac_27.3_26C62_Restore.ipsw`），不要与 26C60 的产物混用。

## 版本选择：26C62（默认）与 26C60

- **默认 27.3（26C62）**：与社区真机当前运行的 build 一致，profile 随仓库带在 `tools/macless/macos-27.3-26C62.json`（DroidVM 尚未收录 26C62）。
- **26C60**（本项目实测基线）：profile 已随仓库带在 `tools/macless/macos-27.3-26C60.json`，直接 `--macos 27.3-26C60` 即可（`url`/`filesize` 取自 Apple CDN，`manifest_sha256` 是从该 URL Range 拉取 IPSW 内的 `BuildManifest.plist` 计算的；同法复算 26C62 与其 profile 值一致）。其他 build 仍可按同格式自备 profile，用 `--profile-file <文件> --macos <名称>` 传入。无论选哪个，系统盘、trustcache、内核驱动基线三者必须同 build。

## Data 卷定制清单（对照安装教程第 8 步）

`stage` 阶段已落实：

- 本地管理员用户 + 自动登录 + 跳过设置助理（xnulinux `gui-user.py`，与 `mk-macvm-disk.sh` 同款）；
- launchd 禁用 `com.apple.watchdogd`（漏配开机约 90 秒 panic）；
- `/Library/Preferences/com.apple.windowserver.plist` 与 `.GlobalPreferences.plist` 三个 `CAEnable*` 键设 0（防黑屏仅见鼠标）；
- `com.apple.SoftwareUpdate.plist` 四个自动更新键设 0；
- 可选预置 `NativeAdrenoMetalV2.bundle`（含 `NativeAdrenoMetal.publish` 标记，与 `install-native-metal.sh` 一致）和已签名的 `x1e-absentd`（`/usr/local/libexec/`，root:wheel 755）。

**未实现 / 仍需 Mac 或进桌面后处理：**

- GPU bundle 的**构建**仍需 Mac（`tools/stage4-native-metal/*-on-mac.sh`），或在 fork 的 GitHub Actions 手动触发 `gpu-bundle` workflow（xcode-27 runner，macOS 27.3 SDK；`tools/macless/build-gpu-bundle-ci.sh` 抽取官方脚本的远程段在 runner 本地执行，artifact 只含 bundle）。Linux 交叉编译 Adreno bundle 是后续工作。不预置时首启选 `macOS 27 (safe …)` CPU 渲染入口，进桌面后再按第 8 步装 bundle；
- `x1e-absentd` 的构建与签名需 macOS（`tools/stage4-absentd/build.sh` 用 codesign）；不预置时进桌面后补装，在此之前 `k27-deny-exec` 重定向到的路径不存在，相关守护进程行为未验证；
- 音频 HAL、视频守护进程的构建仍需 Mac（与官方路径相同）；
- 灵动岛（6.2）/压低菜单栏（6.3）的镜像修改需 Mac 上的签名工具，免 Mac 路径不做。

## 未验证清单（真机验证时逐项核对）

1. `apfs.ko` 在 Yoga 的 aarch64 Linux 内核上能编译、加载，拼盘全程挂载不崩；
2. 拼出的 `mac.img` dd 到 `pA`/`pI` 后，UniXNU/DarwinBoot 能识别 APFS 容器与 iSC，`ROOT_UUID`/`BOOT_UUID` 与 `mac.conf` 一致；
3. 首次启动选 safe 入口能进桌面（无 GPU bundle 时），watchdogd 不 panic、WindowServer 不黑屏；
4. 26C62 系统盘 + 同 build trustcache + 内核组合能启动（或 26C60 profile 同样成立）；
5. 预置 GPU bundle / absentd 时，90 Hz native GPU 入口与 Apple 账户登录正常；
6. APFS 在线扩容（`x1e-apfs-grow=1`）对拼出的容器有效。

离线检查（任何机器可跑，不需要 root/网络）：`python3 tools/macless/test_macless_layout.py` 覆盖布局计算、iSC 三卷校验、26C62/26C60 profile 与 trustcache 解析。CI（`.github/workflows/macless-ci.yml`）在 push/PR 时自动跑离线测试、shellcheck 与 `bash -n`。
