# ImmortalWrt x86 增强版

基于 ImmortalWrt 正式版的 x86/64 通用软路由固件，保留官方 APK、内核和软件包接口。项目构建输入为公开源码和经验证的上游发布件。插件清单取自 N100 软路由的验收经验，镜像中的设置适用于新用户安装。 [ImmortalWrt 上游](https://github.com/immortalwrt/immortalwrt)

## 安装

下载同一版本的镜像和 `SHA256SUMS`。两种镜像使用同样的增强版软件包，系统分区均为 4 GiB。选用至少 8 GB 的空白备用盘或虚拟磁盘。 [下载固件](https://github.com/wangweih/immortalwrt-x86-builder/releases)

| 启动模式 | 镜像文件后缀 | 分区表 |
|---|---|---|
| UEFI | `ext4-combined-efi.img.gz` | GPT |
| Legacy BIOS | `ext4-combined.img.gz` | MBR |

1. 使用 `sha256sum -c --ignore-missing SHA256SUMS` 核对已下载的镜像。macOS 可运行 `shasum -a 256 镜像文件`，对照对应条目。
2. 解压为 `.img`，用支持整盘镜像的写入工具选择新盘。写入会覆盖目标盘的分区表和数据。UEFI 请使用 x86-64 UEFI 模式，并在需要时关闭 Secure Boot。
3. 从备用盘启动，先在隔离网络连接 LAN，打开 `http://192.168.1.1/` 设置 root 密码和 WAN。WAN 默认 DHCP，可以在 LuCI 里改成 PPPoE。网口顺序依设备而异，单网口机器先从本地控制台核对接口。

## 插件与硬件

- 预装中文 LuCI、iStore、OpenClash＋Mihomo、ZeroTier、WireGuard、阿里云 DDNS、Docker、DNS/流控和监控工具，另有 Bootstrap、Argon、Material、OpenWrt 2020 主题。默认 Bootstrap。OpenClash、组网、DDNS、Docker 等服务由使用者配置并开启。
- 镜像保留官方同版 APK 源。iStore 的 APK 版依赖清理做成项目补丁，随整包固件更新。OpenClash 保留 LuCI 与 Mihomo，外部仪表盘和规则数据可按需自行选装。安装第三方插件前，请核对其上游兼容性与许可证。每版的 `firmware.manifest` 列出实际预装软件。
- 支持范围是上游 `x86/64 generic`。QEMU 测试覆盖 NVMe、VirtIO 和 Intel 模拟网卡。预装 Intel `igc`、`igb`、`e1000e` 与 Realtek `r8125`、`r8126` 等开源驱动。实机网口覆盖以各版本的验收记录为准。依赖专有固件的设备（例如特定 Broadcom 网卡和部分 `r8169` 设备）请先用其它网口装机，再评估是否从相同上游版本补装。 [上游网卡驱动](https://github.com/immortalwrt/immortalwrt/blob/v25.12.2/package/kernel/linux/modules/netdevices.mk)

## 升级和回退

- 首次安装用干净的备用介质。已装本项目的系统可通过 LuCI 上传对应启动模式的镜像，也可先以 `sysupgrade -T <镜像>` 检查，再从普通升级入口写入。升级前备份路由配置和独立数据。
- 升级预检核对启动模式、文件系统以及前两个分区的位置和大小。实际写入前还会完整解压校验镜像。额外数据分区应放在系统分区之后。镜像和升级校验使用 512 字节逻辑扇区，保留配置时备份上限为 16 MiB。切换启动模式或根分区大小时用干净磁盘重新安装，再按需恢复。
- 两个启动盘同时连接时，优先使用两个不同构建。同版克隆带有相同分区标识。手动调整 UEFI 克隆盘时，磁盘 GUID 尾字节须为 `00`，第一、第二和第 128 分区沿用同一 GUID 前缀，尾字节分别为 `01`、`02` 和 `80`，并同步更新克隆盘 GRUB 配置的根分区 PARTUUID。
- 回退优先从备用盘启动。需要覆盖回旧镜像时，先核对旧镜像的启动模式、分区布局及配置兼容性。

## 构建与发布

在 Ubuntu 24.04 x86-64 上安装 [工作流列出的依赖](.github/workflows/build.yml)，运行 `bash scripts/build.sh dist`。`dist` 必须为空。构建会验证 ImmortalWrt 签名和各工具校验值，使用官方 ImageBuilder 和 SDK 组装镜像。构建输入与源码索引记录在 `build-lock.json`、`packages.json` 和 `istore-sources.json`、`openclash-sources.json`，项目补丁随 Git 标签。官方源可能随时间调整软件包，复核某个已发布构建时请对照该 Release 的锁定输入与校验值。 [官方 x86 构建入口](https://downloads.immortalwrt.org/releases/25.12.2/targets/x86/64/)

[GitHub Actions](https://github.com/wangweih/immortalwrt-x86-builder/actions) 每天北京时间 **05:17** 尝试构建 25.12 系列最新正式版，也可手动运行。变更通过镜像和虚拟机检查后才发布，成功但输入相同的构建只保留 Actions 产物。公开仓库连续 60 天无活动时，GitHub 可能停用日程，可在 Actions 中重新启用。 [GitHub 定时工作流](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#schedule)
