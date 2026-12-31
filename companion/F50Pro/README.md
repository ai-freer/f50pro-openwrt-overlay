# F50 Pro macOS 原生状态栏伴侣

零第三方依赖的纯原生 Swift / SwiftUI 菜单栏应用（macOS 14+，`swiftc` 直接编译签名），配套本仓库 `rpcd/f50app` 最小权限接口使用。默认安装到 `~/Applications/F50 Pro.app`。

## 主要功能

- **实时菜单栏与快捷面板**：显示信号强度、卡简称与当日流量（可选切换下载速率），每 30 秒刷新，支持多屏自适应定位；未检测到已配对设备的对应网段接口时不发请求。
- **最小权限认证**：读取与日常操作使用设备 `f50app` 账号（仅开放 `summary`、`switch_status`、`switch_card`、`route_mode`、`service`、`netcheck`、`cameracheck` 共 7 个方法），凭据保存在 macOS 钥匙串（service: `F50Pro-f50app` / account: `f50app`），内嵌 `WKWebView` 管理页独立登录 LuCI。
- **HTTPS 双指纹固定**：从 `~/.config/f50pro/companion.json`（或环境变量 `$F50PRO_CONFIG_DIR`）读取设备 IP、Root CA 证书及 Root / Leaf 两个 SHA-256 DER 指纹，通过 Basic X.509 校验链、有效期、IP SAN 与 `serverAuth` 用途，无需改动系统信任库。
- **USB 插拔自启 + 断联 30 秒零后台退出**：通过 `launchd` `com.apple.iokit.matching` 事件流按需唤醒，未插设备时不常驻进程；当 USB 设备（B 槽 OpenWrt `0x1d6b:0x0104` / A 槽 Android `0x19d2:0x1354`）与对应局域网接口同时断联满 30 秒自动退出（休眠唤醒重置倒计时）。
- **Clash Verge TUN 自动自愈**：在以太网主路由指向 F50 且探测到 DNS 绕过或公网失败时，尝试经本机 `verge-mihomo.sock` 重载 TUN 并仅重测故障组（带冷却与单周期上限）。
- **网络体检与按需摄像头检测**：拆分为两个独立按钮；平时轮询零探测流量。

## 构建、配对与安装

```sh
# 1. 构建本机 ad hoc 签名应用（默认输出到缓存目录，可显式指定安装路径）
./build.sh "$HOME/Applications/F50 Pro.app"

# 2. 首次插线配对设备证书与双指纹（自动探测 USB 网关，也可传 --host <ipv4>）
./pair-device.sh

# 3. 写入钥匙串中的 f50app 账号密码（按设备实际密码替换）
#    security add-generic-password -U -s F50Pro-f50app -a f50app -w

# 4. 安装 USB 插拔按需唤醒 LaunchAgent（org.f50pro.Companion）
./install-launch-agent.sh
```

`~/.config/f50pro/companion.json` 示例（虚构 RFC 5737 测试地址与占位指纹，请使用 `./pair-device.sh` 生成真实值）：

```json
{
  "host": "192.0.2.1",
  "ca_file": "management.crt",
  "root_pin": "<64-hex-root-ca-sha256>",
  "leaf_pin": "<64-hex-leaf-cert-sha256>"
}
```

> 若 `host` 留空，应用会自动通过 IOKit 查找已连接的 F50 Pro OpenWrt USB 网卡并读取其 IPv4 网关。

## 离线测试

```sh
./test.sh
```

测试会在临时目录生成合成 Root CA 与 IP-SAN（`192.0.2.1`）证书完成 TLS 校验回归，不访问设备或外网。显式传入 `--live` 可额外验证当前已配对设备的只读 `summary` 接口。

## 卸载与回退

```sh
./install-launch-agent.sh --uninstall
rm -rf "$HOME/Applications/F50 Pro.app"
```
