# F50 Pro OpenWrt 固件覆盖层

面向 ZTE F50 Pro 的源码预览，包含 OpenWrt 覆盖层、LuCI 界面及离线测试。需要匹配的设备系统、驱动与运行时。这里没有可直接刷写的完整镜像，也不附带任何运营商、移动终端或局域网的实际配置。

## 许可与署名

**本项目提供受限源码。** F50 Pro Source contributors 有权许可的新增部分采用 [MIT + NO CLAUDE 1.0](LICENSES/LicenseRef-MITNC-1.0.txt)。上游 tanjiu90 的原创部分受 [PolyForm Noncommercial 1.0.0](LICENSE) 和 [NOTICE](NOTICE) 约束，另含 dikeckaan 及 33333s 的 MIT 许可内容。整套覆盖层不符合 [OSI 开源定义](https://opensource.org/osd) 第 5、6 条，不能依标准 MIT 条款商用整包。

使用或再分发前请查看 [署名及交付要求](THIRD_PARTY_NOTICES.md) 和 [逐文件来源](PROVENANCE.json)。请保留全部许可文件，勿单独分发缺少声明的固件子目录。

## Step 22 蜂窝传输与中继回退

- WAN 已拨号只说明设备建立了上游链路。简洁页分别显示首选模式、实际出口和蜂窝传输告警。手动网络体检把双站 HTTPS 请求绑定到选定接口，出口发生变化时丢弃结果。DNS 使用系统解析器，该检查不证明独立 SIM、USB 客户端或双栈均可用。
- 现有蜂窝守护每 10 秒检查一次。新增的 Python 3 工具读取 Linux 本地路由、发送队列和接口计数，不发探测包、不新建常驻服务。单次拥塞、累计错误或缺少 5G 不触发重拨。连续两段采样出现严重丢包或持续停发时告警。仅在持续停发、可确认策略和身份时请求 netifd 刷新 WAN，间隔至少 300 秒。未确认 TX 前进时不把刷新成功当成通信恢复。此路径不执行切卡、射频重置或强制断开 WAN。
- 识别范围为当前主用 IPv4 蜂窝设备的 pfifo_fast 根队列。无法读取时状态未知。没有流量就无法排除上游黑洞。其他队列类型、运营商侧故障和拨号后的端到端连通性需单独核实。
- 切回双路时核对中继关联、DHCP 网关、实际 IPv4 出口和防火墙规则。首选链路缺失时，明确标记已验证的备用出口。路由回读成功不等于网站可用。失败后请重新读取当前模式和出口。
- 纯 SIM 验收须关闭设备 Wi-Fi 中继，排除其他上联，并另备联络通道。USB 蜂窝测试保留 USB 网卡并排除终端备用出口。独立热点测试使用独立供电、断开 USB 数据连接并关闭测试终端的蜂窝回退。两类测试分开记录。不要把仅切换优先级或手动绑定接口的诊断计作纯 SIM 验收。

## Step 21 验证范围

- 首次使用新版开机脚本时，旧指纹会触发一次完整的 addon 同步，可能短暂中断网络。只有同步成功、关键文件有效、输入未变化且安装检查通过后才写入新版指纹。普通热更新不生成指纹。
- 手动「网络体检」会并行请求百度 robots.txt 与 Cloudflare 的 /cdn-cgi/trace，校验 HTTPS 状态与预期正文。站点可见出口 IP。结果只返回状态和原因，不保存正文。仅通过一站时显示部分可用，单站故障不能用来断定整机断网。仅检查回家通道时不发起这两项请求。
- 离线测试覆盖模拟启动、文件权限、蜂窝恢复、出口切换与服务回读。实际断电、重启、弱网恢复和真实转发仍需在目标设备验证。

## 离线验证

在源码根目录执行 `sh firmware/tests/run-all.sh`。需要 Python 3、Node.js 和常用 POSIX 工具。测试使用模拟响应，无需连接设备。不要在开发电脑上执行覆盖层的 `apply.sh`。

`python3 -B firmware/tests/test-notices.py` 可以单独检查分发目录。每次增删文件或改动内容后，先复核来源、修改说明与许可，再更新 `PROVENANCE.json` 中对应条目和 SHA-256。清单自身不记录自哈希。测试会拒绝未登记文件、声明缺失或内容漂移。

## 流量与设备权限

- 定时换套餐和手动切卡使用相同的互斥锁。操作冲突、映射不符或写入回读失败时保留待办。共享池按设备日期展示同一份历史，缺失日期不参与日均。
- 单独改名会保留原权限。USB 身份依赖系统提供的设备记录。没有可靠来源时显示连接方式未知。
- 修改权限后会核实生效规则，失败时重试一次。出现「权限待核实」时应在可信设备上再次核实。设备端可执行 `f50pro-security-sync --verify` 只读检查。选配的服务规则使用 `ts_mac_service_web` 中的单一 TCP 目标端口，选配 DNS 规则使用 TCP 和 UDP 53。请先在匹配的设备上验证本地防火墙和服务配置。

## 设备侧配置

- 设备档案首次初始化为空，已有的档案会保留。USB 网络使用 gadget 驱动分配的地址，依赖固定 MAC 的部署需自行配置。
- `f50pro-security-sync` 默认对未授权无线设备启用访客隔离，仅放行 USB 维护口与 `/etc/f50app/devices.json` 中标记为「已信任」（`me`/`trusted`/`family`）的 MAC；同步联动 OpenClash 白名单模式（`lan_ac_mode=1` + `lan_ac_white_macs`）及可选的防火墙规则节 `ts_mac_service_web` / `ts_mac_service_dns`。
- 运行 `apply.sh` 时会自动收敛 `uhttpd.main.redirect_https=1`（HTTP 强制跳转 HTTPS）、`firewall.tailscale_zone.input=REJECT`（仅保留 ICMP Ping）以及 `logd` 1024 KiB 日志缓冲（`log_size` / `log_buffer_size`）。
- 可选的 Tailscale 服务检测读取设备上的 `/etc/f50app/service.json`。缺少有效配置时显示「未配置」，不主动探测。下方为虚构的测试数据。请换成当前 Tailnet 中已核对的对端和域名，端口为 HTTP 服务端口，最多检查 6 个 HTML 路径。
- 可选的摄像头检测要求设备提供 `/etc/f50pro-camera/` 下的 user、host 和 identity，并提前核对 SSH 主机密钥。仅在手动触发时调用中继的 first、second 两个受限命令。配置与密钥只保存在设备上。
- OpenClash 读取当前配置路径。仅显式设置 UCI 的 `openclash.config.f50_subscription` 且相应订阅节名称与当前配置文件匹配时启用订阅刷新。订阅地址留在设备上。

```json
{"host":"web.example.test","peer":"100.64.0.9","port":8000,"pages":["/","/status"]}
```

不要提交部署记录、真实测试采样、地址、密钥、证书或设备备份。版本变更后应重新审查源码与授权，独立进行硬件兼容性和恢复测试。

## 图标构建

已随附三个尺寸的 PNG。只有重建图标时才需要 librsvg 的 `rsvg-convert`。在项目根目录执行以下命令。

```sh
for n in 180 192 512; do
  rsvg-convert -w "$n" -h "$n" artwork/signal.svg -o "firmware/etc/f50pro-local/files/www/luci-static/f50app/icon-$n.png"
done
```
