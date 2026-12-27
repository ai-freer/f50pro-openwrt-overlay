# 简洁模式管理面板与 `f50app` 最小权限伴侣接口

本文介绍本覆盖层在 LuCI 之上新增的「简洁模式」首页（`admin/home`）、配套状态语义，以及面向桌面菜单栏/手机客户端的 `f50app` 最小权限 rpcd 接口设计。

## 界面预览（脱敏模拟数据）

以下两张截图直接由 [simple.js](../firmware/etc/f50pro-local/files/www/luci-static/resources/view/mu300/simple.js) 配合合成模拟数据渲染，不含任何真实设备或运营商信息：

| 桌面端（浅色主题） | 移动端 PWA（暗夜主题） |
|---|---|
| ![桌面端浅色预览](images/simple-ui-light.png) | ![移动端暗夜预览](images/simple-ui-dark-mobile.png) |

## 1. 双模式架构与 PWA

- **简洁模式（`admin/home`）**：面向日常移动办公的一屏决策台，回答 4 个问题——现在走哪条网、网络稳不稳、谁连着热点、附加功能开了没。支持添加至手机主屏幕（PWA，含 `180`/`192`/`512` 三个图标与 `manifest.json`），默认跟随系统浅色/暗夜主题（也可手动切换）。
- **高级模式（`admin/dashboard`）**：完整保留上游运行看板与所有侧栏高级菜单（锁频、短信、APN、系统设置）。顶栏右侧提供「简洁 / 高级」一键切换，不会覆盖或删减上游能力。
- **轮询节制**：状态 `f50app.summary` 每 5 秒刷新一次，实时速率 `mu300rates.rates` 每 2 秒刷新一次，近 30 天趋势每 10 分钟刷新一次；页面隐藏或销毁时自动停止轮询。

相关文件：

- [simple.js](../firmware/etc/f50pro-local/files/www/luci-static/resources/view/mu300/simple.js)
- [mode-toggle.js](../firmware/etc/f50pro-local/files/www/luci-static/f50app/mode-toggle.js)
- [manifest.json](../firmware/etc/f50pro-local/files/www/luci-static/f50app/manifest.json)
- [apply-companion.sh](../firmware/etc/f50pro-local/apply-companion.sh)（向既有菜单、主题头与标签注入最小补丁，支持幂等重放）

## 2. 核心交互设计亮点

### 2.1 四卡位双通道互斥视图与「精确五态」

Board 6 有 4 个物理卡位、2 条独立射频通道，**同一通道的两张卡硬件互斥，只能同时挂载一张**。简洁页直接按「通道 1（二选一）」与「通道 2（二选一）」排版，并把活动卡严格区分成 5 种真实状态，避免把“刚选上但没连网”误报为“使用中”：

| 状态文案 | 含义 |
|---|---|
| `已选 · 未注册` | 已选中该卡位，但模组尚未注册到运营商网络 |
| `已选 · 未拨通` | 已注册，但蜂窝 WAN 尚未上线 |
| `蜂窝待机` | 蜂窝已注册且 WAN 在线，但当前实际默认出口为 Wi-Fi 中继 |
| `使用中` | 蜂窝已注册、WAN 在线且实际承担默认出口 |
| `已选中` | 无默认出口时的兜底状态 |

其他护栏：

- **切卡回读与一键回滚**：切卡前检查双通道和 VoWiFi 保护槽位，提交后轮询任务并回读 `summary`；若蜂窝未拨通，界面明确提示并展示「返回上一张卡」按钮。
- **慢搜网防误伤**：重新检测卡片（`probe_sims`）把 `searching` 归为临时态，显示「上次搜网中」，避免搜网慢被误标为失效。
- **共享池历史与 `day_key`**：同一内置共享池下的卡位共用一份历史账本，优先读取活动数据槽；缺失日期留空且不参与日均，读取失败或卡位变化时显示「未知」并支持点击卡名重试。
- **互斥换套餐**：定时换套餐脚本 `f50pro-plan-rollover` 与手动切卡共用 SIM 操作锁，写入后核对运行账本和持久化池，失败则保留待办。

### 2.2 机身 / 芯片双温控与异常值过滤

上游传感器列表里部分 WCN/USB 温区会偶发上报假高温（如 `124.872°C`）。覆盖层在 [cpu-thermal.uc](../firmware/etc/f50pro-local/files/usr/libexec/unisoc-modem/cpu-thermal.uc) 与 [dash.uc](../firmware/etc/f50pro-local/files/usr/share/ucode/mu300/dash.uc) 中过滤异常读数，并将温度拆成两路独立展示与告警（`board` 机身温度 vs `chip` 芯片温度），通过 `alert_src` 明确标出告警来源，不再混成一个模糊的最高温。

### 2.3 四种出口模式统一命名与防手滑断网保护

全端统一使用同一组可搜索模式名，避免简洁页、高级页、按键提示与外部伴侣各说各话：

| 代码标识 | 统一显示名 | 行为摘要 |
|---|---|---|
| `cell_only` | `仅流量卡 (cell_only)` | 仅走蜂窝流量，内核软件阻断外部 Wi-Fi |
| `wifi_only` | `仅 Wi-Fi 中继 (wifi_only)` | 仅走上级 Wi-Fi 中继，内核软件阻断蜂窝（零 SIM 流量，右灯灭） |
| `cell_first` | `流量卡优先 (cell_first)` | 双网自动热备：优先流量卡，断网自动退回 Wi-Fi 中继 |
| `wifi_first` | `Wi-Fi 中继优先 (wifi_first)` | 双网自动热备：优先 Wi-Fi 中继，断开自动回退流量卡 |

所有模式切换均有二次确认；当上级 Wi-Fi 未连接时尝试切到 `wifi_only` 会触发**红色危险确认**提示将立即断网。切换后自动回读最多 3 次确认连通性，不通则保留「切回上一模式」按钮。

### 2.4 低流量体检与媒体探测解耦

- **网络体检（`f50app.netcheck`）**：低流量探测实际出口、Ping 延迟/抖动/丢包、公网 HTTPS、OpenClash 代理及可选的 Tailscale 家庭服务（每页分段 GET）。**关键护栏**：公网 HTTPS 失败时一票否决「适合视频会议」建议，防止误导开会决策。
- **摄像头体检（`f50app.cameracheck`）**：可选的高流量探测入口，完全与日常 `summary` 和 `netcheck` 解耦，仅在手动点击时调用设备端受限中继脚本。

### 2.5 已连接设备与默认访客标签

在线设备按「已信任 / 访客」排序并支持滚动渐隐。点击任意设备可修改名称或调整信任权限；单独改名沿用既有权限，权限写入后若回读核实尚未完成，卡片右侧会显示「权限待核实」提醒用户在可信设备上复核。

## 3. `f50app` 最小权限 rpcd 伴侣接口

为了方便自建或第三方桌面菜单栏应用、移动端快捷工具安全接入 F50 Pro，本覆盖层把后端 RPC 对象 [f50app](../firmware/etc/f50pro-local/files/usr/libexec/rpcd/f50app) 的权限拆成了两层 ACL：

| ACL 文件 | 适用对象 | 读权限（`read`） | 写权限（`write`） |
|---|---|---|---|
| [f50app.json](../firmware/etc/f50pro-local/files/usr/share/rpcd/acl.d/f50app.json) | 外部 / 桌面菜单栏 / 移动端伴侣专用 `rpcd` 账号 | `summary`、`switch_status` | `switch_card`、`route_mode`、`service`、`netcheck`、`cameracheck` |
| [luci-app-f50pro-companion.json](../firmware/etc/f50pro-local/files/usr/share/rpcd/acl.d/luci-app-f50pro-companion.json) | 已登录的 LuCI Web 管理会话 | 在上述基础上增加 `history`、`balance_get` | 在上述基础上增加 `device_set`、`balance_query` |

**设计原则与接入方式**：

1. **最小权限隔离**：外部伴侣账号（`f50app`）只开放 **7 个白名单方法**，刻意剥离历史账本读取、设备档案/信任权限改写以及短信余额查询，即便伴侣凭据泄露也无法把访客改成已信任或读取短信/账本。
2. **不存管理员密码**：伴侣端只需通过 HTTPS `/ubus`（建议配合自签/固定 CA 证书校验，因为设备已强制 HTTP 307 跳转 HTTPS）登录这个低权限 `rpcd` 账号，完全不需要知道 `root` 或 Web 管理员密码。
3. **契约稳定**：`summary` 一次性返回 `uptime`、`day_key`、`temp`、`uplink`、`active`、`cards`、`clients`、`services`、`policy_pending` 等结构化字段，外部客户端（如 macOS 原生菜单栏、SwiftBar、手机快捷指令或浏览器扩展）通常只需轮询一个接口就能完成仪表盘与桌面提醒。

> 说明：本公开仓库当前仅分发固件覆盖层与 `f50app` 接口定义，不包含特定桌面端伴侣二进制或私有证书。任何遵循上述 HTTPS `/ubus` 契约的客户端均可直接接入。
