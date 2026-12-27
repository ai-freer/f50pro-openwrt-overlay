# F50 Pro 覆盖层的许可、来源和修改

本清单对应本仓库的通用源码及离线测试。各权利人只许可自己拥有的部分。下表各行的条款可以同时适用于同一文件的不同部分，不提供任选其一的双重许可。

| 适用部分 | 权利人或署名 | 随附条款 |
|---|---|---|
| 本项目有权许可的新增代码、独立文档、测试、图标及对既有文件的新增表达 | Copyright (c) 2026 F50 Pro Source contributors | [MIT + NO CLAUDE 1.0](LICENSES/LicenseRef-MITNC-1.0.txt)，标识为 `LicenseRef-MITNC-1.0` |
| 上游工具包原创的扩展、补丁与界面定制 | tanjiu90 | [PolyForm Noncommercial 1.0.0](LICENSE) 和 [NOTICE](NOTICE) |
| MU300 框架、LuCI 应用及相关用户态脚本中的原作 | Copyright (c) 2026 dikeckaan，另致谢 MU300 Linux contributors 和 kanoqwq | [MIT 原文及上游范围说明](LICENSES/MIT-dikeckaan.txt) |
| U30 Pro 原生 USB 工具的原作 | Copyright (c) 2026 33333s | [MIT 原文](LICENSES/MIT-33333s.txt) |

## 如何使用和分发

- **只使用独立新增部分**时，请阅读完整 MITNC 条款。保留版权、许可声明和第 2 节排除条款，遵守对后续分发与再许可的限制。排除范围以英文定义为准。采用的是 [The Shop 冻结的 No Claude 1.0 模板](https://github.com/the-shop/mitnc/blob/8dea197056e82416279401cd7223d6ff8ad0f198/versions/MITNC-1.0/LICENSE)，仅替换版权行。未采用 1.1。
- **使用整套覆盖层**时还需满足对应上游条款。涉及 tanjiu90 原创部分的商业用途须先按 [NOTICE](NOTICE) 取得授权。MITNC 不追溯限制第三方单独提供的 MIT 原作，也不扩大上游许可范围。不要把整套代码标注成标准 MIT 或 OSI 开源项目。
- **再分发源码、拆出的脚本或设备包**时，请将根目录 `LICENSE`、`NOTICE`、整个 `LICENSES/`、本文件和 [文件来源清单](PROVENANCE.json) 与相关文件一并交付。仅复制 `firmware/` 会遗漏这些声明。设备上单独提供文件时也应让接收者取得许可材料。保留自己的变更记录。
- **加入新依赖**时，若分发完整固件、内核、安装包、字体或其他二进制，请先逐项核查该版本授权、通知和对应源码交付要求。当前核查仅覆盖本源码树。

## 已核验的上游

### tanjiu90 / f50pro-dualboot-kit

Required Notice: Copyright (c) 2026 tanjiu90 (https://github.com/tanjiu90/f50pro-dualboot-kit). Licensed under PolyForm Noncommercial License 1.0.0. Unauthorized commercial use is strictly prohibited.

[版本 v1.4.1](https://github.com/tanjiu90/f50pro-dualboot-kit/tree/27d4be6a54fb47e404104a3d7cf9e9fb742618e5) · [发布清单](https://github.com/tanjiu90/f50pro-dualboot-kit/blob/27d4be6a54fb47e404104a3d7cf9e9fb742618e5/assets/release-manifest.json) · [上游第三方说明](https://github.com/tanjiu90/f50pro-dualboot-kit/blob/27d4be6a54fb47e404104a3d7cf9e9fb742618e5/THIRD_PARTY_NOTICES.md)

根目录 `LICENSE` 和 `NOTICE` 按该版本原样保留，描述的是上游作品。实际对比源为该版本发布包的 OpenWrt 25.12.6 基础镜像。13 个文件的镜像安装副本、扩展包副本和清单摘要一致；另有一个直接来自镜像的 USB 脚本。下表均为修改版。完整相对路径、原件 SHA-256 和逐文件修改摘要见 [PROVENANCE.json](PROVENANCE.json)。

| 基线 | 涉及文件 | 本项目主要修改 |
|---|---|---|
| keys-led 1.2.21-hardened | `97-f50pro-data-mode`、`f50pro-key-dispatch.sh`、`f50pro-leds` | 出口切换、IPv6 待机、换卡与按键保护、灯态、权限同步 |
| cellular-core 1.0.20-hardened | `mu300-data-sim`、`mu300-physical-sim`、`mu300-sms`、`roaming` | 切换与恢复、卡档同步、短信状态恢复、漫游设置 |
| cellular-ui 1.1.19-hardened | `mu300dash`、`dash.uc`、`sim-core.js`、`locks.js` | 账本归属、温区过滤、卡名、锁定说明 |
| cpu-perf 1.0.1-hardened | `cpu-thermal.uc` | 排除异常传感器读数 |
| traffic-stats 1.0.3-hardened | `traffic-core.uc` | 默认限额提醒策略 |
| 镜像用户态 | `u30pro-usb` | 通用 USB 描述及地址处理 |

`simple.js` 中三个主题切换 SVG 来自该镜像的 theme-f50v3 2.2.45 主题模板，`apply-companion.sh` 含匹配和修改上游界面的文本片段。两者也随附上述声明。源镜像扩展清单没有逐行权属标记，包来源不代表包作者拥有所有代码。遵照上游声明区分其原创部分和已有第三方部分，保留以下两份 MIT 许可。

### MU300 与 U30 Pro

- [kanoqwq/u30pro_openwrt](https://github.com/kanoqwq/u30pro_openwrt/tree/fac292048c547e1338e58d35e5885ee94eb52ee4) 的 [README](https://github.com/kanoqwq/u30pro_openwrt/blob/fac292048c547e1338e58d35e5885ee94eb52ee4/README.md) 追溯至 [kanoqwq/mu300-linux](https://github.com/kanoqwq/mu300-linux)。根 MIT 许可署名为 dikeckaan。[luci-app-mu300 包定义](https://github.com/kanoqwq/u30pro_openwrt/blob/fac292048c547e1338e58d35e5885ee94eb52ee4/openwrt/luci-app-mu300/Makefile) 也声明 MIT。已核对 SIM、短信、RPC、流量、热管理与锁定页面的对应文本。上游对内核补丁另有 GPL-2.0 说明，本包不含该目录。
- `u30pro-usb` 与 [原生适配文件](https://github.com/kanoqwq/u30pro_openwrt/blob/fac292048c547e1338e58d35e5885ee94eb52ee4/devices/u30pro/native/ui/native-control/overlay/usr/sbin/u30pro-usb) 大量重合。[reference.json](https://github.com/kanoqwq/u30pro_openwrt/blob/fac292048c547e1338e58d35e5885ee94eb52ee4/devices/u30pro/reference.json) 指向 33333s/U30pro-openwrt 的 `df3b44fce648105aa785204571f8ad6317a95959`，原生目录的 MIT 许可与该清单的 SHA-256 一致。保留 33333s 原署名和框架适配层署名。
- 上述框架提交用于复核来源和许可。基础镜像没有声明其精确构建提交，不能据此认定两者版本相同。文本比对也不能证明每一行的独立权属。遇有不清楚的权利链，分发前请向相应维护者确认。

## 其他文件与运行边界

卡档和套餐管理、权限同步、健康检查、伴侣接口、菜单、测试及 UI 的本地新增部分按 MITNC-1.0 提供。测试使用合成数据，部分测试在运行时加载覆盖层源码，对被测代码仍按原条款处理。PWA 图标由 [本项目 SVG](artwork/signal.svg) 渲染，无外部字体、图像或图标包。生成命令见 README。`docs/images/simple-ui-light.png` 与 `docs/images/simple-ui-dark-mobile.png` 为使用合成模拟数据渲染的 `simple.js` 界面预览，因包含该文件内三个来自 theme-f50v3 的主题切换 SVG，同样随附上游声明。

OpenWrt、LuCI、ubus、rpcd、ucode、nftables、Tailscale、OpenClash、Mihomo、FFmpeg、SSH、Python 和其他系统工具是接口或运行环境。当前包不分发这些项目本身的二进制、完整源码包、付费服务、固件镜像、驱动、字体或密钥。仅因调用接口不把本项目的许可附加到这些项目上。ZTE、F50 Pro 等名称用于识别兼容设备，不表示官方认可。
