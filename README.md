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

- 预装中文 LuCI、iStore、OpenClash＋Mihomo、Tailscale、ZeroTier、WireGuard、阿里云 DDNS、DNS/流控和监控工具。新装默认 Bootstrap，升级时补齐已安装主题的菜单项，保留原有主题选择。OpenClash、组网、DDNS 等服务由使用者配置并开启。
- 镜像保留官方同版 APK 源。iStore 的 APK 版依赖清理做成项目补丁，随整包固件更新。OpenClash 保留 LuCI 与 Mihomo，外部仪表盘和规则数据可按需自行选装。安装第三方插件前，请核对其上游兼容性与许可证。每版的 `firmware.manifest` 列出实际预装软件。
- 支持范围是上游 `x86/64 generic`。QEMU 测试覆盖 NVMe、VirtIO 和 Intel 模拟网卡。预装 Intel `igc`、`igb`、`e1000e` 与 Realtek `r8125`、`r8126` 等开源驱动。实机网口覆盖以各版本的验收记录为准。依赖专有固件的设备（例如特定 Broadcom 网卡和部分 `r8169` 设备）请先用其它网口装机，再评估是否从相同上游版本补装。 [上游网卡驱动](https://github.com/immortalwrt/immortalwrt/blob/v25.12.2/package/kernel/linux/modules/netdevices.mk)

### 组件兼容性

以下调整来自对 `25.12.2-c08828c37d5b` 公开镜像的隔离虚拟机复测。表内组件已从预装清单移出。按需安装时请核对当前内核、端口、规则和数据目录。

| 移出预装的组件 | 复测结果与保留功能 |
|---|---|
| Docker、Dockerman | 即使服务停用，dockerd 也会通过系统配置启用 IPv4/IPv6 网桥过滤。独立网桥的 UDP 转发在开启时失败，关闭后恢复。保留虚拟网卡支持。 |
| mwan3 | 规则 `0x100/0x3f00` 会匹配 OpenClash 的 `0x162` 标记，非 TUN 模式下可使应交给本地 UDP 代理的流量走 WAN。保留 PBR，默认关闭。 |
| Unbound、HTTPS DNS Proxy | 前者默认与 dnsmasq 争用 53，后者启用后重复重定向 53 并拒绝 853。保留 dnsmasq-full、回环 SmartDNS 和使用 dnsmasq 的 Adblock。 |
| AdGuard Home | 停用时仍覆盖 Transmission 设置的全局收发缓冲上限。使用其他 DNS 服务前请先规划监听端口。 |
| nlbwmon | 在该版本内核加载 FullCone 时，测试中漏记短连接。保留防火墙所需模块、vnStat 和 LuCI 统计，后两者提供接口及系统统计。 |
| FileBrowser、OpenVPN 管理页 | 独立 FileBrowser 默认以根目录为文件范围，首次启动使用预设管理员凭据。保留 LuCI 文件管理器。旧镜像只带 OpenVPN 页面，未安装其守护进程。 |

## 组网与日常检查

Tailscale 随同系列的 ImmortalWrt 正式版软件源更新。先在「系统 → 启动项」启用并启动 Tailscale，再到「服务 → Tailscale」登录。自建 Headscale 时在登录页填写自己的控制服务器地址。登录后刷新，页面从当前运行的配置读取路由、DNS、出口节点等状态，保存时只提交改过的设置。登录密钥不写入 LuCI 配置。未预设控制服务器、组网身份、子网路由、订阅、访问权限或家庭网络参数。单独重装上游 LuCI 软件包会覆盖本项目的页面补丁。

「服务 → 组网优化」中的五个选项默认全部关闭。选择正确的上联逻辑接口，按需逐项启用。防火墙变更会触发重载，建议在本地 LAN 操作。

| 选项 | 生效范围 |
|---|---|
| Tailscale 直连探测 | 只接受 WAN 区域内从所选接口返回的 IPv4 发现包。来源须在最近 60 秒被本机主动探测过，并匹配监听端口、协议标记和速率限制。 |
| UDP 转发合并 | 仅调整支持该功能的默认出口设备。接口重新上线时重试，关闭时在同一设备上还原原值。 |
| Tailscale 直连优先 | 只让本机带有 Tailscale 标记且源端口匹配的 UDP 跳过 OpenClash 对应代理链。 |
| 双隧道隔离 | 避免本机 Tailscale、ZeroTier 主端口经对方虚拟网卡发送隧道数据。需要嵌套连接时请保持关闭。 |
| ZeroTier 重拨恢复 | 仅在单一受管进程、单 IPv4 出口等条件下，重拨稳定后两次确认旧 UDP 绑定仍指向已消失的接口，才请求 procd 重启进程。设有冷却时间。 |

新装由 dnsmasq 提供主解析，默认不强制重定向客户端 DNS。Adblock、SmartDNS 和 UPnP 默认关闭。SmartDNS 预留本机回环端口 `6053`，不自动改写 dnsmasq 上游，UPnP 预设安全模式。升级沿用已有配置。运行 `router-check` 可只读排查 DDNS 查询名与本地解析重名、SQM 与流量分载并用、DNS 接管冲突和 UPnP 安全模式。它不会发起网络请求或打印域名、地址和凭据。若 DDNS 因内外网同名而反复更新，请在该任务里单独配置能查到公网记录的 DNS 服务器。

## 升级和回退

**先从本地网络备份配置到另一台设备，单独备份数据分区，准备可启动的回退盘。** 升级助手适用于本项目已初始化的 ImmortalWrt 25.12.x x86/64，以及带兼容分区保护的早期 N100 v1.1 UEFI 安装。它要求第二分区是 4 GiB ext4，启动模式与分区布局匹配。其他固件、改过布局的系统和无法通过检查的设备请用备用盘安装，切勿强制刷写。

**从旧版迁移时请用目标版本附带的脚本。** `25.12.2-c08828c37d5b` 的内置助手和旧版 LuCI 直接刷写都缺少组件迁移检查。新助手会核对目标包清单，发现七项已移出预装的服务仍运行或自启、或发现部分本机 DNS 依赖未迁移时，会在写盘前停止。请先确认替代方案，单独迁移应用数据（尤其是根分区上的 Docker 数据）并验证 DNS、上网和远程管理，再停用原服务。保留配置无法自动重装软件或保留整个根分区。依赖尚未迁移时请继续使用原系统。

1. 新版在路由器终端运行 `upgrade-x86`，默认只下载并检查。旧版请从[同一正式发布](https://github.com/wangweih/immortalwrt-x86-builder/releases/latest)下载 `upgrade-x86.sh` 和 `SHA256SUMS`。在可信电脑上对照校验值确认脚本，再传到路由器的 `/tmp`，运行 `sh /tmp/upgrade-x86.sh`。
2. 在线检查会固定本次查询到的发布标签，匹配 UEFI 或 BIOS，校验 SHA-256、压缩包、系统盘和配置备份。希望严格锁定已检查版本或路由器无法访问 GitHub 时，把同一可信版本的原名 `.img.gz`、`firmware.manifest` 和 `SHA256SUMS` 放在同一目录，在命令末尾加镜像绝对路径。离线缺少清单时，助手按七项服务都未预装处理。预留足够的 `/tmp` 空间存放镜像副本。
3. 确认检查结果、备份和供电后，运行 `upgrade-x86 --apply` 或 `sh /tmp/upgrade-x86.sh --apply` 才会写入并重启。离线时仍需在末尾加同一镜像路径。在线模式每次重新查询最新版本。助手仅在设备上生成临时备份，保留系统配置、默认 Tailscale 状态目录和[支持的可选服务](config/disabled-services.txt)自启选择。自装程序、非默认状态目录和额外脚本请另行备份。重启后核对网络、组网身份、服务和数据挂载。

- 已装本项目的系统也可通过 LuCI 上传对应启动模式的镜像，或先以 `sysupgrade -T <镜像>` 检查，再从普通升级入口写入。使用普通入口时请在升级后复核可选服务的自启开关。
- 升级预检核对启动模式、文件系统以及前两个分区的位置和大小。实际写入前还会完整解压校验镜像。额外数据分区应放在系统分区之后。镜像和升级校验使用 512 字节逻辑扇区，保留配置时备份上限为 16 MiB。切换启动模式或根分区大小时用干净磁盘重新安装，再按需恢复。
- 两个启动盘同时连接时，优先使用两个不同构建。同版克隆带有相同分区标识。手动调整 UEFI 克隆盘时，磁盘 GUID 尾字节须为 `00`，第一、第二和第 128 分区沿用同一 GUID 前缀，尾字节分别为 `01`、`02` 和 `80`，并同步更新克隆盘 GRUB 配置的根分区 PARTUUID。
- 回退优先从备用盘启动。需要覆盖回旧镜像时，先核对旧镜像的启动模式、分区布局及配置兼容性。

## 构建与发布

在 Ubuntu 24.04 x86-64 上安装 [工作流列出的依赖](.github/workflows/build.yml)及 Node.js 20 或更新版本，运行 `bash scripts/build.sh dist`。`dist` 必须为空。构建会验证 ImmortalWrt 签名和各工具校验值，使用官方 ImageBuilder 和 SDK 组装镜像。构建输入与源码索引记录在 `build-lock.json`、`packages.json` 和 `istore-sources.json`、`openclash-sources.json`，项目补丁随 Git 标签。官方源可能随时间调整软件包，复核某个已发布构建时请对照该 Release 的锁定输入与校验值。 [官方 x86 构建入口](https://downloads.immortalwrt.org/releases/25.12.2/targets/x86/64/)

[GitHub Actions](https://github.com/wangweih/immortalwrt-x86-builder/actions) 每天北京时间 **05:17** 尝试构建 25.12 系列最新正式版，也可手动运行。变更通过镜像和虚拟机检查后才发布，成功但输入相同的构建只保留 Actions 产物。公开仓库连续 60 天无活动时，GitHub 可能停用日程，可在 Actions 中重新启用。 [GitHub 定时工作流](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#schedule)
