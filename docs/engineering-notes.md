# 工程踩坑录与自愈设计

本文汇总在 ZTE F50 Pro（OpenWrt `25.12.6` / Linux `6.12.94`）实机长期使用中遇到的 6 类典型深坑，以及本覆盖层采用的防御、自愈与离线回归方案。

## 1. `wifi_first` 纯 IPv4 中继的 IPv6 双栈脑裂

**现象**：在酒店、咖啡馆或手机热点下开启 `Wi-Fi 中继优先 (wifi_first)` 时，上级 Wi-Fi 往往只提供 IPv4，而待机蜂窝口仍然保留着运营商下发的 IPv6 默认路由。双栈客户端访问支持 AAAA 的网站时，流量会绕开 Wi-Fi 中继偷偷走弱信号待机蜂窝口，结果既卡顿又偷跑 SIM 流量。

**解法**：[97-f50pro-data-mode](../firmware/etc/f50pro-local/files/etc/hotplug.d/iface/97-f50pro-data-mode) 配合 [f50pro-key-dispatch.sh](../firmware/etc/f50pro-local/files/usr/libexec/f50pro-key-dispatch.sh) 实现动态双栈防脑裂：

- 当 `wifi_first` 下检测到 `wwan` 已建立默认路由时，将待机蜂窝口的 `accept_ra_defrtr` 置为 `0`、撤除其 IPv6 默认路由，并在 `f50pro_uplink_guard` 安装仅匹配 IPv6 的快速 `reject`；
- **保留蜂窝 IPv4 `metric 50` 路由**，上级 Wi-Fi 一旦断线即可零延迟接管 IPv4；
- 监听 `ifdown`（如 `wwan` 断开）或切回 `cell_first` 时，自动撤除抑制、恢复 `accept_ra_defrtr=1` 并发送 ICMPv6 RS 快速拉回蜂窝 IPv6；
- 在互斥模式（如 `wifi_only`）发生对端 `ifdown` 时，主动从非活动接口记录恢复 `/tmp/resolv.conf.auto`，避免 DNS 记录被清空导致断网。

相关离线回归：`firmware/tests/test-wififirst-ipv6.sh`（覆盖 12 个场景，含断电状态纠偏与 DNS 恢复）。

## 2. 弱网 3G 死锁、PDP 拒绝与离场自动解锁小区

**现象**：随身热点进出电梯、地下车库或高铁隧道后，模组偶发卡在 3G 制式（`legacy_rat`）或持续出现 4G/5G PDP 拨号拒绝，不会自行恢复；另一个常见痛点是用户在某个地点手动锁了小区/频段，离开后忘记解锁导致整路没信号。

**解法**：[f50pro-cell-guard](../firmware/etc/f50pro-local/files/opt/mu300/bin/f50pro-cell-guard) 与服务脚本 [etc/init.d/f50pro-cell-guard](../firmware/etc/f50pro-local/files/etc/init.d/f50pro-cell-guard)：

- **健康时零 AT 轮询**：平时只读本地状态文件，避免高频打扰基带和制造日志噪声；
- **3G 死锁与 PDP 拒绝分级自愈**：检测到 3G `legacy_rat` 陷阱（持续满足阈值且不在冷却期）或 4G/5G 连续 PDP 拒绝时，触发受控 `SFUN 5→4` 射频复位脱困；
- **离场自动解锁兜底**：仅在活跃卡存在小区锁定、排除切卡/手动关射频忙态、且持续无服务经实况复核后，才解除小区锁定并清理共享 `nr:` 残余记录（**只解锁，不自动回锁**）；
- **严格护栏**：遇 `wifi_only` 模式、切卡事务日志未完结、触发流量限额、漫游保护、按键锁或 SIM 锁时一律让路，避免打架。

相关离线回归：`firmware/tests/test-cell-guard.sh`（4 大核心场景）。

## 3. 无电池随身设备的冷启动与断电纠偏

F50 Pro 是**无内置电池、随时可能被直接拔电的随身设备**，设计重心不同于 7×24 家庭主路由：

- **冷启动快路径**：[apply.sh](../firmware/etc/f50pro-local/apply.sh) 在 `--rc-boot` 启动时基于 `/etc/f50pro-rootfs-id`、`enabled.list` 与各插件 `manifest.json` 计算 SHA-256 戳（`.addon-sync.stamp`）。时间戳匹配且无待办 intent 时，直接跳过冗余的 `f50pro-addon sync --boot`，缩短冷启动恢复联网的时间。
- **断电状态纠偏**：如果用户在 `wifi_only` 等状态被持久化前/后突然拔电，开机核对持久化模式文件与实际 UCI 配置，清除陈旧的 `wifi_only` 残留状态，避免下次插电没有上级 Wi-Fi 时“永久断网”。
- **升级保留**：[keep.d/f50pro-local](../firmware/etc/f50pro-local/files/lib/upgrade/keep.d/f50pro-local) 声明需要跨 OpenWrt RootFS 升级保留的本地覆盖层、伴侣档案与按键守卫文件。

## 4. 单射频零空窗默认访客隔离与管理面收紧

**硬件约束**：F50 Pro 在启用 Wi-Fi 中继时受单射频限制，无法再同时开第二个独立的访客 AP SSID。

**解法**：[f50pro-security-sync](../firmware/etc/f50pro-local/files/opt/mu300/bin/f50pro-security-sync) 用 `nftables` 实现**第 0 秒默认访客白名单**：

- **零空窗默认隔离**：任何新连入无线热点的陌生 MAC（含随机 MAC 轮换），从连接第一秒起默认就是「访客」，由 `bridge` 与 `inet` 守卫拦截对管理口、局域网其他终端与 Tailnet 的访问，仅放行基础 DHCP/DNS/ICMP 与公网直连。
- **物理 `usb0` 口永久豁免防锁死**：在网桥层对 `usb0` 入站帧打标并无条件放行管理访问，且禁止把 USB 维护口终端降为访客，避免误点把管理员自己关在门外。
- **一键信任三处联动 + 回读校验**：在管理页将某设备标记为「已信任」（`me`/`trusted`/`family`）后，同步更新防火墙 `@trusted_macs`、OpenClash 白名单（`lan_ac_mode=1` + `lan_ac_white_macs` 运行时热更新）与可选 Tailscale 规则（`ts_mac_service_web` / `ts_mac_service_dns`）。每次写入都必须回读确认，失败时重试一次，仍未确认则落盘 pending 并在界面显示「权限待核实」。
- **只读核查**：在设备上运行 `f50pro-security-sync --verify` 可做纯只读一致性检查，不修改任何规则。
- **管理面与日志缓冲收敛**：
  - `uhttpd.main.redirect_https=1`：明文 HTTP 强制跳转 HTTPS；
  - `firewall.tailscale_zone.input=REJECT`：仅保留 ICMP Ping，阻止 Tailnet 其他节点触达路由器管理口；
  - `logd` 缓冲统一扩至 `1024` KiB（`log_size` / `log_buffer_size`），缓解上游 WCN 驱动高频警告冲掉排查日志。**切勿停用或解绑 WCN 驱动**，实机测试会导致系统死锁。

相关离线回归：`firmware/tests/test-security-hardening.sh`（7 大场景）。

## 5. OpenClash 默认关 + 三层同源节点直通防套娃

日常使用中，手机或电脑经常已经开了自己的代理客户端。为了让 F50 Pro 上**按需开启的 OpenClash** 不与终端代理套娃、也不把代理服务器流量再绕回代理自身，[f50pro-oc-bypass-sync](../firmware/etc/f50pro-local/files/opt/mu300/bin/f50pro-oc-bypass-sync) 配合三层策略运行：

- **默认关闭**：日常 `enable='0'`，退出后后台同步脚本在 30 秒内自行退出，保持零常驻开销。
- **三层同源直通**：`dns.fake-ip-filter` / `nameserver-policy` 直解节点域名 → 规则顶部前置节点直连 → 异步解析 DDNS 节点并原子写入内核集合 `@wan_ac_black_ips`（启动后约 22 秒复扫、每 6 小时刷新 DDNS、每 12 小时按哈希检查已显式配置的订阅）。
- **两个容易忽略的实机坑**：
  1. 同步脚本入口显式执行 `exec 1000>&-`，避免从 OpenClash 初始化脚本继承锁文件描述符导致 `procd_openclash.lock` 死锁；
  2. 兼容纯 IPv6 节点域名，不让单个无 IPv4 的节点阻塞整批 `@wan_ac_black_ips` 刷新。

相关离线回归：`firmware/tests/test-dns.sh`（15 个 DNS/IPv6 解析边界场景）。

## 6. 其他硬件经验与 10 项离线回归体系

### 硬件与物联卡常见坑

- **切勿跨外置槽位随意换插物联卡**：外置槽 1 与槽 2 对应不同射频通道与不同 IMEI，跨槽换插可能触发运营商侧机卡分离锁卡。
- **专用 APN 绑定**：部分物联卡在 OpenWrt 下默认空 APN 无法拨号，需按具体 ICCID 单独持久化配置 APN，避免影响另一张卡的自动 APN。
- **短信查余额限制**：部分物联卡或 5G 注册态卡片通过模组发送查询短信会直接返回错误码（未发出、不扣费）；前端需识别失败并及时停止轮询提示，余额以运营商官方渠道为准。

### 10 项纯离线自动化回归（`sh firmware/tests/run-all.sh`）

无需连接实机，在本地用模拟数据覆盖核心行为与合规边界：

| 序号 | 检查项 | 对应脚本 |
|---|---|---|
| 1 | Shell 语法检查 | `run-all.sh` |
| 2 | JavaScript 语法检查 | `run-all.sh` |
| 3 | 后端 `ucode-sim` 回归（账本/共享池/温区/ACL/访客/换套餐） | `firmware/tests/test-backend.js`、`firmware/tests/test-plan-rollover.js` |
| 4 | 简洁页 UI 回归（五态/切卡回滚/趋势/体检/设备权限） | `firmware/tests/test-simple-ui.js` |
| 5 | 服务探测与帧解析单元测试 | `run-all.sh`（内联调用 `f50pro-homecheck`、`f50pro-camera`） |
| 6 | OpenClash DNS/IPv6 直通边界（15 场景） | `firmware/tests/test-dns.sh` |
| 7 | `wifi_first` IPv6 双栈防脑裂（12 场景） | `firmware/tests/test-wififirst-ipv6.sh` |
| 7b | `cell-guard` 3G/PDP 自愈与护栏（4 场景） | `firmware/tests/test-cell-guard.sh` |
| 8 | 安全收敛、日志缓冲与访客白名单（7 场景） | `firmware/tests/test-security-hardening.sh` |
| 9 | 脱敏默认值与无私密标识检查 | `firmware/tests/test-site-defaults.py` |
| 10 | 分发许可、文件清单、图标与 SHA-256 完整性 | `firmware/tests/test-notices.py` |
