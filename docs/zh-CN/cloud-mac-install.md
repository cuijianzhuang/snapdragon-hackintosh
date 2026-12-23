# 云 Mac 一键造盘（租用独享 Apple 芯片 Mac）

> 这条路径 **2026-12-24 写好脚本，尚未在真租用机器上验证过**。它走的是[安装教程第 4.2 步](install.md)的官方流程（维护者在本地 Mac 上实测过）：tart 经 Apple 安装器恢复 IPSW，再用 xnulinux 的 `mk-macvm-disk.sh` 定制 Data 卷。新增的是围绕它的分阶段编排、第 8 步清单落实和传输打包，这部分还没有第一次真机运行记录。验证结果（成功或失败的日志）欢迎反馈。

没有 Apple 芯片 Mac、又不想走[免 Mac 拼盘](macless-install.md)（实验性）时，可以租一台独享的云 Mac，按官方流程造系统盘，再把镜像传回家。`tools/cloud-mac/build-disk-cloud-mac.sh` 把这件事做成一条命令：分阶段、断点续跑、每阶段自检，风格与 `tools/macless/` 一致。

## 租哪台

以 Scaleway 为例（价格为 2026-12-23 核查的量级，下单时以官网为准）：

- **机型**：Mac mini M4 / **512 GB**（巴黎机房），约 €0.24/小时、**24 小时起租约 €5.76**。选 512 GB 是因为 IPSW（约 26 GB）+ tart 磁盘 + `mac.img` + 传输包要同时放，脚本 preflight 要求 ≥150 GB 空闲。
- **付款**：Visa / MasterCard / 银联**实体卡** + 3D Secure，不支持 PayPal 和虚拟卡；绑卡有 €1 预授权。国内实体卡大概率能过，先绑卡验证再开机器。
- **必须是独享整机**：共享/虚拟化的「云 Mac 桌面」跑不了 tart（需要 Virtualization.framework 和管理员权限）。AWS EC2 Mac 也是裸金属整机（M1 约 $15.60/天、M4 约 $29.52/天起，另加 EBS），更贵且流程重，作为备选；MacinCloud 是否整机独享、是否支持 Virtualization.framework 不明确，不推荐。
- Grok Build 等 AI Agent 的云端 Mac 虚拟机**不行**：宿主版本不够、禁用嵌套虚拟化、也没有 SSH/桌面让你自己跑命令。

## 宿主升级（最容易翻车的一步）

租到的机器默认系统通常比目标版本旧（如 Scaleway 默认 Sequoia 15）。**Virtualization.framework 不能恢复比宿主更新的系统**：造 macOS 27.3 的盘，宿主必须先升到 27.3 或更新。

1. 开机后先看版本：`sw_vers`。
2. 不够就升级：系统设置 → 通用 → 软件更新，或 `softwareupdate -ia` 后重启。
3. 升完**立刻再验一次** `sw_vers`，确认 ≥27.3 再往下走；升不上去就删机重开，别在旧宿主上耗时间（脚本 preflight 也会拦住并报错，不会继续）。

## 用法

SSH 登录租用的 Mac，克隆本仓库（fork 或上游均可，脚本在 `tools/cloud-mac/`），然后：

```bash
git clone https://github.com/cuijianzhuang/snapdragon-hackintosh.git
cd snapdragon-hackintosh
tools/cloud-mac/build-disk-cloud-mac.sh --out ~/cloud-mac-out
```

默认造 **macOS 27.3（26C62）**；要实测基线 26C60 就加 `--macos 27.3-26C60`。两个 profile 与免 Mac 拼盘共用 `tools/macless/macos-27.3-*.json`（官方 IPSW URL/filesize 一处维护，不漂移）。**系统盘、trustcache、内核驱动基线三者必须同 build**（见安装教程第 6 步）。

可选预置（不预置也能首启，之后按第 8 步补装）：

```bash
# GPU bundle：本机 stage4 构建产物，或 fork 的 gpu-bundle Actions artifact 解压目录
# x1e-absentd：先在本机 tools/stage4-absentd/build.sh 编好
tools/cloud-mac/build-disk-cloud-mac.sh --out ~/cloud-mac-out \
  --gpu-bundle ~/NativeAdrenoMetalV2.bundle \
  --absentd build/stage4-absentd/x1e-absentd
```

其他参数：`--vm-name`（tart 虚拟机名，默认 `x1e-mac`）、`--disk-size-gib`（默认 100，**不得超过**安装教程第 3 步给 macOS 分的 APFS 分区 pA）、`--part-size`（传输分片大小，默认 2G）、`--force <阶段>`（重跑某阶段）。完整说明见脚本 `--help`。

### 六个阶段

| 阶段 | 做什么 |
| --- | --- |
| `preflight` | 只检查不改动：宿主 macOS ≥ 目标版本（不够直接报错停下）、arm64、≥150 GB 空闲、sudo 免密可用（`mk-macvm-disk.sh` 全程 `sudo -n`；先 `sudo -v` 或配 NOPASSWD） |
| `deps` | Homebrew 装 tart + zstd（没 brew 会打印官方安装命令并停下）；xnulinux 按固定提交克隆（GPL-2.0-only，fetch 运行、不进本仓库） |
| `ipsw` | 按 profile 从 Apple 官方 CDN 下载 IPSW，`curl -C -` 断点续传，校验 filesize 与 profile 一致 |
| `tart-create` | `tart create --from-ipsw`，Apple 安装器建 iSC/APFS/Recovery 布局（最慢的一步） |
| `customize` | `mk-macvm-disk.sh`（`OUT_DIR` 模式，不往 xnulinux 虚拟机传）定制 Data 卷并产出 `mac.conf`（`ROOT_UUID`/`BOOT_UUID`）；随后挂载 Data 卷落实第 8 步清单：禁用 `watchdogd`、**撤销** mk-macvm-disk.sh 为 hosted 场景禁用的蓝牙/音频等守护进程（本机有这套硬件）、WindowServer 三个 `CAEnable*`=0、SoftwareUpdate 四个自动更新键=0、可选预置 GPU bundle / `x1e-absentd` |
| `package` + `report` | `mac.img` zstd 压缩（稀疏零区自动压掉）+ 分片 + `SHA256SUMS` + `mac.conf` 打进 `~/cloud-mac-out/transfer/`，打印传输与校验命令 |

每阶段完成有自检，断了重跑同一条命令即可续上（已完成阶段自动跳过）。

## 传回家并写盘

在自己机器上拉（断点续传，地址换成租用机）：

```bash
rsync -avP <user>@<租用机地址>:~/cloud-mac-out/transfer/ ~/mac-transfer/
cd ~/mac-transfer && shasum -a 256 -c SHA256SUMS
cat mac.img.zst.part-* | zstd -d -o mac.img
```

之后与官方路径完全一致：按[安装教程 4.2 第 3 小步](install.md)在 Yoga 的 Linux 上 dd（镜像分区 2 → pA、分区 1 → pI，**写前再核对分区编号**），把 `mac.conf` 的 `ROOT_UUID`/`BOOT_UUID` 填进 `config/machine.env`（第 5 步），用同 build 的 IPSW 生成 trustcache 并构建内核（第 6 步）。

## 删机止损

传输包校验通过、镜像到家后：

```bash
# 可选：先在租用机上删 tart 虚拟机和 IPSW（脚本默认不自动删，--cleanup 才删）
tools/cloud-mac/build-disk-cloud-mac.sh --out ~/cloud-mac-out --cleanup
```

然后**去服务商控制台删除整台机器**——24 小时起租之后按小时继续计费，忘删就是持续扣钱。

## 安全说明

- 脚本不创建任何序列号/MLB/ECID：机器身份在 Yoga 侧用 `tools/gen-identity.py` 生成（第 5 步），不经过租用机。
- 不上传任何文件到第三方；IPSW 只从 Apple 官方 CDN 下载到租用机本地，产物靠你自己 rsync 拉回。
- 密码不进命令行。`mk-macvm-disk.sh` 建的本地用户是 xnulinux `gui-user.py` 的默认口径，保留这块盘的话进桌面后自行改密码。
- Apple 系统文件只存在于租用机和你自己的镜像里，不进仓库、不分发。

## 未验证清单（第一次真租时逐项核对）

1. Scaleway 机器能升级到 macOS 27.3 且 `sw_vers` 验证通过，tart 能恢复 26C62（或 26C60）IPSW；
2. `mk-macvm-disk.sh` 在租用机上以 `OUT_DIR` 模式跑通，`mac.conf` 的 UUID 与镜像一致；
3. 第 8 步清单落实后 dd 到 pA/pI，首次启动 safe 入口进桌面（watchdogd 不 panic、WindowServer 不黑屏、蓝牙/音频守护进程未被误禁）；
4. 预置 GPU bundle / `x1e-absentd` 时 90 Hz native GPU 入口与 Apple 账户登录正常；
5. 传输包分片/校验/重组后 `mac.img` 与租用机上逐字节一致。

离线检查（任何机器可跑）：`python3 tools/cloud-mac/test_cloud_mac.py` 覆盖版本比较、共享 profile 解析、阶段跳过逻辑与第 8 步清单的 plist 落实。CI（`.github/workflows/cloud-mac-ci.yml`）在 push/PR 时自动跑离线测试、shellcheck 与 `bash -n`，并验证 preflight 在非 Mac 上正确拒绝。
