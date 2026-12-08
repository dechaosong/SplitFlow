<p align="center">
  <img src="Assets/AppIcon-1024.png" width="128" height="128" alt="SplitFlow 应用图标" />
</p>

<h1 align="center">SplitFlow</h1>

<p align="center">
  轻量、零 TUN 的 macOS 原生菜单栏分流控制端，配合 <strong>sing-box</strong> 实现精准域名分流。<br/>
  纯 SwiftUI + AppKit 单文件编译，零第三方依赖。
</p>

<p align="center">
  <a href="README.md">English</a> ·
  <a href="#核心特性">核心特性</a> ·
  <a href="#快速开始">快速开始</a> ·
  <a href="#自定义配置">自定义配置</a>
</p>

---

## 设计初衷

传统 TUN / 系统扩展类代理工具容易与企业 VPN 冲突、破坏内网 DNS 或额外耗电。

**SplitFlow** 基于纯用户态 **`sing-box` 本地混合代理网关（默认 `127.0.0.1:7890`）**，不创建任何 `utun` 虚拟网卡，不安装系统扩展：

## 核心特性

- **零 TUN / 零内核扩展**：与企业 VPN、macOS 原生网络和平共处，无需 root 权限。
- **内置系统 DNS 转发器（`sysdns-relay`）**：随 App 一起编译一个约 85 KB 的原生 `SCDynamicStore` 转发器（监听 `127.0.0.1:17853`，支持 IPv4 与 IPv6）。彻底解决 macOS 下 `sing-box` 的 `local` DNS 跳过本机 VPN DNS（`127.0.0.1:53`）的问题，确保直连流量在开/关 VPN 下都与系统原生行为一致。
- **关闭即零残留后台**：`sing-box` 与 `sysdns-relay` 均通过 `launchd` 的 `PathState` 绑定 `~/.config/sing-box/enabled` 开关文件，关闭分流后（含重启电脑）零后台进程空转，可无冲突切换其他代理或全局 VPN。
- **防断网安全切换**：
  - **开启**：先拉起 `sing-box` → 等待 `:7890` 端口就绪 → 再统一写入 `launchctl setenv` 与全部活跃网卡的系统代理。
  - **关闭**：先关闭所有网卡的系统代理并清理环境变量 → 再停止 `sing-box`，杜绝关停瞬间断网。
- **全场景覆盖**：自动同步 macOS 系统代理（浏览器 / 桌面端）、`launchctl` 全局环境变量（GUI 派生的子进程）和 `~/.zshenv`（新终端 CLI）。
- **超低占用状态巡检**：使用 `CFNetworkCopySystemProxySettings` 与非阻塞 POSIX TCP 探测轮询状态，后台几乎零消耗。
- **一键刷网卡、自检与节点恢复**：支持一键刷齐所有有线/无线网卡（适配扩展坞热插拔）、5 项并行连通自检，以及可插拔的远端节点恢复脚本钩子。
- **原生控制中心交互**：`304pt` 紧凑弹窗、1×/2× 模板菜单栏图标（自适应深浅色）、操作提示 3.5 秒自动淡出、支持开机自启。

## 环境要求

- macOS 13.0+（Apple Silicon 或 Intel）
- Xcode Command Line Tools（`xcode-select --install`）
- 已安装 [`sing-box`](https://github.com/SagerNet/sing-box)（自动查找 `~/.local/bin/sing-box`、`/opt/homebrew/bin/sing-box` 或 `/usr/local/bin/sing-box`）

## 快速开始

### 1. 准备 `sing-box` 配置

将客户端配置放入 `~/.config/sing-box/config.json`，规则集放入 `~/.config/sing-box/rules/`。可直接参考 [`examples/`](examples/) 中的模板：

- [`examples/server-config.example.json`](examples/server-config.example.json)：远端 Linux 节点配置（Shadowsocks-2022 + Cloudflare DoH `1.1.1.1` + 强制 IPv4 出口，避免 IPv6 出口漂移）。
- [`examples/client-config.example.json`](examples/client-config.example.json)：本机 macOS 分流配置（Google / Gemini / Antigravity 走 `overseas`，拦截 `play.googleapis.com`，其余全部 `direct`）。

生成 Shadowsocks-2022 密钥：

```bash
sing-box generate rand --base64 32
```

下载 Google 规则集：

```bash
mkdir -p ~/.config/sing-box/rules
curl -fL -o ~/.config/sing-box/rules/geosite-google.srs \
  https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-google.srs
curl -fL -o ~/.config/sing-box/rules/geoip-google.srs \
  https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo/geoip/google.srs
```

### 2. 编译并启动 SplitFlow

```bash
git clone https://github.com/dechaosong/SplitFlow.git
cd SplitFlow
chmod +x Scripts/build.sh
./Scripts/build.sh
```

脚本会自动按本机架构编译 `SplitFlow` 与内置的 `sysdns-relay` 辅助程序、打包到 `~/Applications/SplitFlow.app`、执行 ad-hoc 签名并启动到顶部菜单栏。

### 3. 一键启用

点击菜单栏中的探头笑猫图标，开启总开关或点击「**刷新网卡**」，即可完成配置校验、拉起后台 `launchd` 服务并对齐全部网卡与终端环境。

## 自定义配置

无需修改源码，创建可选配置文件 `~/.config/sing-box/splitflow.json`（模板见 [`examples/splitflow.example.json`](examples/splitflow.example.json)）即可扩展内网直连域名、自定义标签或绑定远端节点恢复脚本：

```json
{
  "title": "本地分流",
  "subtitle": "Gemini / AGY 专线",
  "remoteLabel": "新加坡",
  "localPort": 7890,
  "extraBypassDomains": ["*.corp.example.com", "corp.example.com"],
  "extraNoProxy": [".corp.example.com", "corp.example.com"],
  "recoveryCommand": "~/.config/sing-box/recover-node.sh",
  "recoveryButtonTitle": "唤醒节点",
  "blockTelemetryCheck": true
}
```

## 开源协议

[MIT](LICENSE)
