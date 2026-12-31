# F50 Pro OpenWrt 固件覆盖层

面向 **ZTE F50 Pro（MU3356 / B28 / Board 6）** 的 OpenWrt 社区改进覆盖层与离线测试集。

上游项目解决了双系统解锁、驱动与基础控制（从 0 到 1）；本仓库聚焦**日常随身办公的最后一公里**——把刷好 OpenWrt 的 F50 Pro 变成一台**插电即用、盲操看懂、拔电抗造、陌生设备默认隔离**的便携 5G 热点与管理方案。

> **前提与许可边界**
>
> - 本仓库仅包含**通用源码覆盖层、LuCI 界面、专题文档与离线测试**，不含可直接刷写的完整镜像，也不附带任何运营商、移动终端或局域网的真实配置。运行需匹配 [tanjiu90/f50pro-dualboot-kit](https://github.com/tanjiu90/f50pro-dualboot-kit) 的 OpenWrt `25.12.6`（`v1.4.1`）基线与对应驱动。
> - **本项目提供受限源码，并非 OSI 标准开源整包。** 本项目有权许可的新增代码、文档、测试、图标与独立表达采用 [MIT + NO CLAUDE 1.0](LICENSES/LicenseRef-MITNC-1.0.txt)（`LicenseRef-MITNC-1.0`）；上游 `tanjiu90` 原创部分受 [PolyForm Noncommercial 1.0.0](LICENSE) 与 [NOTICE](NOTICE) 约束；另含 `dikeckaan` 与 `33333s` 的 MIT 原作。整套覆盖层不符合 [OSI 开源定义](https://opensource.org/osd) 第 5、6 条，不能按标准 MIT 商用整包。再分发前请阅读 [署名及交付要求](THIRD_PARTY_NOTICES.md) 与 [逐文件来源](PROVENANCE.json)，保留全部许可文件。

## 核心特色

1. **双模式 LuCI 管理面板 + 手机 PWA**：保留完整高级后台（`admin/dashboard`），新增一屏决策台「简洁模式」（`admin/home`），支持浅色/暗夜跟随系统、四卡五态与回滚按钮、共享池账本防串账、机身/芯片双温控去噪与低流量公网体检。详见 [docs/simple-ui.md](docs/simple-ui.md)。
2. **「方案 A+」双灯正交状态矩阵 + 防呆按键**：实机磨砂导光柱校色后改用**单双灯直觉**（仅左灯亮 = Wi-Fi 中继零 SIM 流量；双灯亮 = 正在走 SIM 流量），禁用单击防误触，并提供两段式长按 5 秒切回 Android 15 防呆。详见 [docs/led-and-keys.md](docs/led-and-keys.md)。
3. **无电池随身设备的抗造与自愈**：包含 `wifi_first` 纯 IPv4 中继防 IPv6 双栈脑裂、切出口恢复 `resolv.conf.auto`、弱网 3G/PDP 死锁与离场小区解锁（`f50pro-cell-guard`）、冷启动快路径及断电状态纠偏。详见 [docs/engineering-notes.md](docs/engineering-notes.md)。
4. **单射频零空窗默认访客隔离 + OpenClash 防套娃**：在单射频中继无法开双 SSID 的约束下，用 `nftables` 实现陌生设备接入第 0 秒隔离（物理 `usb0` 口永久豁免防锁死）；OpenClash 默认关闭、开启后联动白名单并启用三层同源节点直通防套娃。详见 [docs/engineering-notes.md](docs/engineering-notes.md)。
5. **幂等覆盖层 + 伴侣接口 + 10 项纯离线回归**：全部改动收敛在 `/etc/f50pro-local/` 并带 `sysupgrade keep.d`，配套 **7 方法最小权限 `f50app` rpcd 接口**（可供桌面菜单栏或手机伴侣接入，无需管理员口令），并可通过 `sh firmware/tests/run-all.sh` 在不接实机时完成全量验证。

## 界面预览（脱敏模拟数据）

以下截图由仓库内 `simple.js` 配合完全合成的模拟数据在无头浏览器中渲染（不含真实卡号、设备名、域名或地址）：

### 桌面端 · 浅色模式

![F50 Pro 简洁模式桌面端浅色预览](docs/images/simple-ui-light.png)

### 移动端 PWA · 暗夜模式

![F50 Pro 简洁模式移动端暗夜预览](docs/images/simple-ui-dark-mobile.png)

## 「方案 A+」双灯 6 场景速查

结合机身物理丝印：**左灯 = Wi-Fi / 系统与服务（柔和亮度 `96`）**，**右灯 = 蜂窝信号 / 上行（高对比 `255`，中继时熄灭）**。

| 状态场景 | 左灯（Wi-Fi / 服务） | 右灯（信号 / 上行） | 一眼看懂 |
|---|---|---|---|
| 日常主力（SIM + 直连 + Tailscale 在线） | 柔白 · 常亮 | 5G=绿 / 4G=蓝 / 断网=红 | 双灯亮 = 正在走 SIM 流量 |
| 透明代理（SIM + OpenClash 开 + Tailscale 在线） | 紫色 · 常亮 | 5G=绿 / 4G=蓝 / 断网=红 | 左紫 = 全局代理运行中 |
| 酒店/办公中继（中继 + 直连 + Tailscale 在线） | 柔白 · 常亮 | 熄灭（`off`） | 单灯亮 = Wi-Fi 中继（零 SIM 流量） |
| 中继 + 代理（中继 + OpenClash 开 + Tailscale 在线） | 紫色 · 常亮 | 熄灭（`off`） | 单颗左紫 = 中继且代理开启 |
| 通道掉线（Tailscale 离线，直连） | 琥珀黄 · 慢闪 | 跟随上行（中继时灭） | 提醒回家通道未运行 |
| 通道掉线（Tailscale 离线，OpenClash 开） | 琥珀黄 · 双闪心跳 | 跟随上行（中继时灭） | 通道离线且代理仍开启 |

## 按需取用地图（模块化索引）

不打算照搬整套覆盖层时，可以按模块单独查阅和借鉴对应源码（单独分发时请同步保留根目录许可与来源清单）：

| 模块 | 主要源码文件 | 专题文档 |
|---|---|---|
| 双灯正交矩阵与防呆按键 | `firmware/etc/f50pro-local/files/usr/sbin/f50pro-leds`、`firmware/etc/f50pro-local/files/usr/libexec/f50pro-key-dispatch.sh` | [docs/led-and-keys.md](docs/led-and-keys.md) |
| 简洁模式面板与 PWA | `firmware/etc/f50pro-local/files/www/luci-static/resources/view/mu300/simple.js`、`firmware/etc/f50pro-local/files/www/luci-static/f50app/mode-toggle.js`、`firmware/etc/f50pro-local/files/www/luci-static/f50app/manifest.json` | [docs/simple-ui.md](docs/simple-ui.md) |
| `f50app` 伴侣接口与最小权限 ACL | `firmware/etc/f50pro-local/files/usr/libexec/rpcd/f50app`、`firmware/etc/f50pro-local/files/usr/share/rpcd/acl.d/f50app.json`、`firmware/etc/f50pro-local/files/usr/share/rpcd/acl.d/luci-app-f50pro-companion.json` | [docs/simple-ui.md](docs/simple-ui.md) |
| 四卡五态、账本与套餐轮换 | `firmware/etc/f50pro-local/files/opt/mu300/bin/f50pro-card-profile`、`firmware/etc/f50pro-local/files/opt/mu300/bin/f50pro-plan-rollover`、`firmware/etc/f50pro-local/files/usr/share/ucode/mu300/dash.uc` | [docs/simple-ui.md](docs/simple-ui.md) |
| `wifi_first` IPv6 防脑裂与 DNS 恢复 | `firmware/etc/f50pro-local/files/etc/hotplug.d/iface/97-f50pro-data-mode`、`firmware/etc/f50pro-local/files/usr/libexec/f50pro-key-dispatch.sh` | [docs/engineering-notes.md](docs/engineering-notes.md) |
| 3G/PDP 自愈与离场解锁小区 | `firmware/etc/f50pro-local/files/opt/mu300/bin/f50pro-cell-guard`、`firmware/etc/f50pro-local/files/etc/init.d/f50pro-cell-guard` | [docs/engineering-notes.md](docs/engineering-notes.md) |
| 默认访客白名单与管理面收紧 | `firmware/etc/f50pro-local/files/opt/mu300/bin/f50pro-security-sync` | [docs/engineering-notes.md](docs/engineering-notes.md) |
| OpenClash 三层防套娃同步 | `firmware/etc/f50pro-local/files/opt/mu300/bin/f50pro-oc-bypass-sync` | [docs/engineering-notes.md](docs/engineering-notes.md) |
| 低流量网络体检与可选服务探测 | `firmware/etc/f50pro-local/files/opt/mu300/bin/f50pro-netcheck`、`firmware/etc/f50pro-local/files/opt/mu300/bin/f50pro-homecheck`、`firmware/etc/f50pro-local/files/opt/mu300/bin/f50pro-camera` | [docs/engineering-notes.md](docs/engineering-notes.md) |
| 幂等应用与冷启动快路径 | `firmware/etc/f50pro-local/apply.sh`、`firmware/etc/f50pro-local/apply-companion.sh`、`firmware/etc/f50pro-local/files/lib/upgrade/keep.d/f50pro-local` | [docs/engineering-notes.md](docs/engineering-notes.md) |

## 专题文档

- [docs/led-and-keys.md](docs/led-and-keys.md) — 「方案 A+」双灯正交状态矩阵、实机校色取舍与两段式按键防呆
- [docs/simple-ui.md](docs/simple-ui.md) — 简洁模式设计、四卡五态、双温控、`f50app` 最小权限 rpcd 伴侣接口
- [docs/engineering-notes.md](docs/engineering-notes.md) — 实机踩坑录（IPv6 脑裂、3G/PDP 自愈、冷启动、访客隔离、OpenClash 防套娃与离线测试）

## macOS 原生状态栏伴侣（可选）

仓库另附零第三方依赖的 Swift / SwiftUI 菜单栏应用，详情与配对步骤见 [companion/F50Pro/README.md](companion/F50Pro/README.md)：

- **USB 插拔按需自启 + 断联 30 秒零后台退出**（基于 `launchd` `com.apple.iokit.matching` 事件流，平时未插入不驻留进程）
- **四卡信号、流量、速率与双温控面板**，对接最小权限 `rpcd/f50app` 接口（7 个白名单方法）
- **HTTPS 双指纹配对**（通过 `pair-device.sh` 将证书与指纹保存在本机 `~/.config/f50pro/`，仓库不含私有证书或网段）
- **Clash Verge TUN 自动自愈**（仅在以太网主路由指向已配对 F50 且探测失败时重载 TUN）

## 设备侧配置与可选外挂

以下配置均只保存在设备本地，未配置的可选能力会静默跳过，不会报错或主动发包探测：

- **初始设备档案**：首次应用时生成空的 `/etc/f50app/devices.json`，已有档案会保留。USB 网络使用 gadget 驱动分配的地址，需要固定 MAC 的部署请自行配置。
- **访客隔离与权限同步**：`f50pro-security-sync` 默认对未授权无线设备启用访客隔离，仅放行 USB 维护口与 `/etc/f50app/devices.json` 中标记为「已信任」（`me`/`trusted`/`family`）的 MAC，并联动 OpenClash 白名单（`lan_ac_mode=1` + `lan_ac_white_macs`）及可选的防火墙规则节 `ts_mac_service_web` / `ts_mac_service_dns`。单独改名保留原权限；修改权限后自动回读核验并在失败时重试一次。设备端可执行 `f50pro-security-sync --verify` 做只读核查。
- **管理面与日志缓冲收敛**：运行 `apply.sh` 时会自动收敛 `uhttpd.main.redirect_https=1`（HTTP 强制跳转 HTTPS）、`firewall.tailscale_zone.input=REJECT`（仅保留 ICMP Ping）与 `logd` `1024` KiB 日志缓冲（`log_size` / `log_buffer_size`）。
- **可选 Tailscale 服务检测**：读取设备上的 `/etc/f50app/service.json`。缺失或无效时显示「未配置」，不主动探测。下方为虚构示例，请替换为自己 Tailnet 中已核对的对端与域名（最多 6 个 HTML 路径）：

```json
{"host":"web.example.test","peer":"100.64.0.9","port":8000,"pages":["/","/status"]}
```

- **可选摄像头帧检测**：需要设备上提供 `/etc/f50pro-camera/` 下的 `user`、`host` 与 `identity`，并预先核对 SSH 主机密钥。仅在手动点击时调用受限中继的 `first`、`second` 两个命令。
- **可选 OpenClash 订阅刷新**：仅在显式设置 UCI `openclash.config.f50_subscription` 且对应订阅节名称与当前配置文件匹配时启用刷新；订阅地址留在设备上。
- **定时换套餐与手动切卡互斥**：共用同一 SIM 操作锁，遇冲突、映射不符或写入回读失败时保留待办；共享池按设备日期展示同一份历史，缺失日期不参与日均。

切勿提交部署记录、真实采样、地址、密钥、证书或原厂备份。版本变更后请重新审查源码、授权与硬件兼容性。

## 离线验证与图标构建

在源码根目录运行全量离线回归（无需连接设备，切勿在开发电脑上执行 `apply.sh`）：

```sh
sh firmware/tests/run-all.sh
```

需要 Python 3、Node.js 和常用 POSIX 工具。每次增删文件或改动内容后，请先复核来源、修改说明与许可，再更新 `PROVENANCE.json` 中对应条目和 SHA-256（清单自身不记录自哈希），并可单独运行：

```sh
python3 -B firmware/tests/test-notices.py
```

图标 PNG 已随附；只有从 `artwork/signal.svg` 重建时才需要 librsvg 的 `rsvg-convert`：

```sh
for n in 180 192 512; do
  rsvg-convert -w "$n" -h "$n" artwork/signal.svg -o "firmware/etc/f50pro-local/files/www/luci-static/f50app/icon-$n.png"
done
```

## 社区回馈与上游致谢

这套方案站在一众开源与社区前辈的肩膀上，特此致谢：

- [tanjiu90/f50pro-dualboot-kit](https://github.com/tanjiu90/f50pro-dualboot-kit)（`v1.4.1`，F50 Pro 双系统工具包与 OpenWrt `25.12.6` 基线）
- [kanoqwq/u30pro_openwrt](https://github.com/kanoqwq/u30pro_openwrt) 与 [kanoqwq/mu300-linux](https://github.com/kanoqwq/mu300-linux)（MU300 / U30 Pro 框架与 `luci-app-mu300`，MIT）
- `33333s/U30pro-openwrt`（原生 USB 控制脚本，MIT）
- [againrivers/zte-f50pro-b28-root](https://github.com/againrivers/zte-f50pro-b28-root)（B28 Root 资料与社区经验）

**如何一起改进**：

- 欢迎在 Issues / Discussions 反馈不同批次板型（如非 Board 6）、不同运营商或不同热点场景下的实测现象。
- 欢迎按上方「按需取用地图」只借鉴你需要的模块，并保留对应许可声明。
- 本仓库整体采用 `MIT + NO CLAUDE 1.0` 约束新增部分；如果上游维护者希望将某项独立、通用的问题修复（例如异常温区过滤或 IPv6 待机防脑裂）直接合入上游主线，欢迎在 Issue 中沟通，届时可单独按上游仓库原许可提交对应补丁。
