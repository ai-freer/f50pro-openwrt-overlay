# 「方案 A+」双灯正交状态矩阵与防呆按键

本文说明本覆盖层对 ZTE F50 Pro（MU3356 / Board 6）机身双指示灯与物理按键的重设计。它最适合被其他 F50 Pro 玩家**单独抄走**，只需少量适配即可改善日常盲操体验。

相关源码：

- [firmware/etc/f50pro-local/files/usr/sbin/f50pro-leds](../firmware/etc/f50pro-local/files/usr/sbin/f50pro-leds)
- [firmware/etc/f50pro-local/files/usr/libexec/f50pro-key-dispatch.sh](../firmware/etc/f50pro-local/files/usr/libexec/f50pro-key-dispatch.sh)

## 1. 为什么做「方案 A+」

实机校色时发现一个典型硬件问题：F50 Pro 的 1-bit RGB 绿灯波长偏翠绿，隔着磨砂导光柱把绿和蓝混出**青色（G+B）**后，与 **5G 绿**、**4G 蓝**同处冷色区，余光扫一眼几乎分不清当前到底是在走 Wi-Fi 中继还是在消耗 SIM 流量。

结合机身正面的物理丝印——**左灯是 Wi-Fi 图标，右灯是蜂窝信号格图标**——我们将双灯改成**正交分工 + 单双灯直觉**：

- **单灯亮（仅左灯）= 正在走 Wi-Fi 中继（SIM 零流量待命）**；
- **双灯亮（左右都亮）= 正在走蜂窝 SIM 流量**。

无需记忆或分辨相近色相，余光瞥一眼“亮一颗还是亮两颗”，就能立刻确认有没有在消耗手机卡流量；一旦上级 Wi-Fi 断线自动回退到蜂窝，右灯会随内核主路由表切换即刻点亮。

## 2. 双灯定义与亮度策略

在 UCI `system.mu300_leds` 中区分两路亮度：`wifi_brightness='96'`（左灯默认柔和不刺眼），`signal_brightness='255'`（右灯高对比度）。

| 指示灯 | 亮度策略 | 灯色 / 灯效 | 含义 | 判定来源 |
|---|---|---|---|---|
| **右灯（网络出口与蜂窝制式）** | — | 熄灭（`off`） | 当前默认出口为 **Wi-Fi 中继** | `*_wifi_*` 规则 `net_color='off'`；`f50pro-leds` 监听内核 IPv4 主表（`table 254`）最低 metric 默认路由接口 |
| **右灯** | `255` | 绿色常亮 | 当前走 **5G 蜂窝**上网 | `signal_5g='green'`（`net_color='default'`） |
| **右灯** | `255` | 蓝色常亮 | 当前走 **4G 蜂窝**上网 | `signal_4g='blue'`（`net_color='default'`） |
| **右灯** | `255` | 红色常亮 | 蜂窝无服务 / 离线 | `signal_offline='red'`（`net_color='default'`） |
| **左灯（系统与附加服务）** | 柔和 `96` | 柔白常亮 | 普通热点直连正常运行（Tailscale 在线、OpenClash 关闭） | 独立纯白灯日常默认态 |
| **左灯** | 高对比 | 紫色常亮 | **OpenClash 透明代理运行中**（Tailscale 在线） | `is_procd_service_running('openclash')` |
| **左灯** | 高对比 | 琥珀黄慢闪（`slow`：1000 ms 亮 / 1000 ms 灭） | **Tailscale 通道离线**（直连态） | `is_procd_service_running('tailscale')` 为否 |
| **左灯** | 高对比 | 琥珀黄双闪心跳（`double`：2.5 s 周期） | **Tailscale 通道离线**（且 OpenClash 运行中） | 同时提醒通道离线与代理仍在开启 |

### 6 大日常组合场景速查

| 场景 | 左灯（Wi-Fi / 服务） | 右灯（信号 / 上行） | 一眼看懂 |
|---|---|---|---|
| **日常主力**：SIM + 直连 + Tailscale 在线 | 柔白 · 常亮（`96`） | 5G=绿 / 4G=蓝 / 断网=红 | 双灯亮 = 走 SIM 流量，断网右灯变红 |
| **透明代理**：SIM + OpenClash 开 + Tailscale 在线 | 紫色 · 常亮 | 5G=绿 / 4G=蓝 / 断网=红 | 左紫 = 全局代理运行中，右灯照常看制式 |
| **酒店/办公中继**：中继 + 直连 + Tailscale 在线 | 柔白 · 常亮（`96`） | **熄灭（`off`）** | 单灯亮 = 走外部 Wi-Fi 中继（零 SIM 流量） |
| **中继 + 代理**：中继 + OpenClash 开 + Tailscale 在线 | 紫色 · 常亮 | **熄灭（`off`）** | 单颗左紫 = 中继且代理开启 |
| **通道掉线**：Tailscale 离线（直连） | 琥珀黄 · 慢闪 | 跟随上行（中继时灭） | 无需进后台即可发现回家通道中断 |
| **通道掉线**：Tailscale 离线（代理开启中） | 琥珀黄 · 双闪心跳 | 跟随上行（中继时灭） | 同时区分“回家通道离线”和“代理开着” |

> 若未部署 Tailscale，可根据自己的场景将左灯规则调整为只反映 OpenClash 状态，或在 `f50pro-leds` 的规则表里关闭对应告警项。

## 3. 物理按键手势与两段式防呆

目标只有一个：**随手盲操好用、放包里绝不误切系统**。

| 手势 | 动作 | 过渡动效 | 设计考量 |
|---|---|---|---|
| **单击** | 无动作（`none`，同时取消首次长按待命） | — | 彻底消除日常拿取误触 |
| **双击** | 在已验证有效卡间切换（`sim_switch_valid`） | **右灯绿蓝交替**（`alt_green_blue`） | 切换前严格校验可用状态并排除受保护的 VoWiFi 槽位，避免红闪吓人 |
| **三击** | 切换主出口 `wifi_first ↔ cell_first` / `wifi_only ↔ cell_only`（`data_mode_toggle`） | **右灯暖黄双闪**（`double_yellow`） | 快速在酒店/办公 Wi-Fi 与流量卡间切换，保留自动热备逻辑 |
| **四击** | 开关 OpenClash 透明代理（`openclash_toggle`） | **左灯紫色脉动**（`pulse_purple`） | 用时一键开启，用完随手关闭 |
| **长按 5 秒 + 15 秒内再长按 5 秒** | 切回 Slot A 原厂系统 | 首次双灯红闪 3 下 → 二次双灯蓝闪 3 下后重启切槽 | 两段式确认，避免放包挤压误切回原厂 Android |

### 单侧过渡动效原则

短按切换期间，**只让对应层级的指示灯播放过渡动画**，另一侧保持原有常亮状态不干扰：

- 切卡（双击）与切出口（三击）属于上行层 → 只闪**右灯**；
- 开关代理（四击）属于服务层 → 只闪**左灯**；
- 切系统（两段式长按）影响整机 → **双灯**提示。

## 4. `f50pro-leds` 关键实现细节

- **事件驱动**：基于 `uloop`、`ubus` 与 `rtnl` 监听状态变更，配合状态文件 `/run/f50pro-keys/led-state.json` 原子写入与变更去重，避免无效高频刷写 LED。
- **防冲突锁**：短暂的按键过渡动画通过 `/run/f50pro-led-flash.lock` 互斥，避免后台刷新覆盖正在播放的确认灯效。
- **支持的效果关键字**：`solid`、`slow`、`fast`、`double`；`effect_tick` 基准为 250 ms。
- **兼容性保护**：脚本首行校验 `/etc/mu300/model == 'f50pro'`，其他机型直接安全退出。

## 5. 上游来源与致谢

`f50pro-leds` 与 `f50pro-key-dispatch.sh` 均基于 `tanjiu90/f50pro-dualboot-kit` 的 `keys-led` 1.2.21-hardened 修改而来，具体差异和基线哈希见 [PROVENANCE.json](../PROVENANCE.json) 与 [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md)。
