<p align="center">
  <img src="Assets/AppIcon-1024.png" width="128" height="128" alt="SplitFlow App Icon" />
</p>

<h1 align="center">SplitFlow</h1>

<p align="center">
  A lightweight, zero-TUN native macOS menu bar companion for <strong>sing-box</strong> split-routing proxies.<br/>
  Built with pure SwiftUI &amp; AppKit — zero third-party dependencies, single-file compilation.
</p>

<p align="center">
  <a href="README.zh-CN.md">简体中文</a> ·
  <a href="#features">Features</a> ·
  <a href="#quick-start">Quick Start</a> ·
  <a href="#customization">Customization</a>
</p>

---

## Why SplitFlow?

Traditional VPN / TUN proxy clients create virtual network interfaces (`utun`) that frequently conflict with corporate VPN clients, break intranet DNS, or drain battery.

**SplitFlow** manages a pure **user-space `sing-box` local HTTP/SOCKS5 gateway (`127.0.0.1:7890`)** without any TUN interface or system extension:

- **Zero TUN / Zero Kernel Extension**: Coexists cleanly with corporate VPNs and native macOS networking.
- **Built-in System DNS Relay (`sysdns-relay`)**: Bundles a tiny (~85 KB) native macOS `SCDynamicStore` DNS forwarder (`127.0.0.1:17853`) supporting IPv4 & IPv6. Solves `sing-box`'s macOS `local` DNS skipping loopback VPN DNS (`127.0.0.1:53`), so direct traffic works identically to native macOS both with and without VPNs.
- **Zero Idle Daemons When Disabled**: Both `sing-box` and `sysdns-relay` use `launchd` `PathState` bound to `~/.config/sing-box/enabled` — turning SplitFlow OFF stops both daemons cleanly, even across reboots.
- **Anti-Disconnect Switching**:
  - **Enable**: Starts `sing-box` → waits until `:7890` accepts TCP connections → applies `launchctl setenv` + `networksetup` proxies across all active interfaces.
  - **Disable**: Turns off system proxies & clears `launchctl` env vars **first** → then stops `sing-box`, preventing dead-port disconnects.
- **Covers Browsers, Desktop Apps & CLIs**: Synchronizes macOS System Proxy (`networksetup`), GUI process env (`launchctl setenv`), and zsh shells (`~/.zshenv`).
- **Low-Overhead Health Checks**: Uses `CFNetworkCopySystemProxySettings` and non-blocking POSIX TCP probes for idle status polling (minimal CPU/battery impact).
- **One-Click Diagnostics & Node Recovery**: Parallel connectivity self-check (Google / Gemini, Antigravity API, direct connectivity, exit region, telemetry block) plus an optional custom hook to wake or restart your remote node.
- **Native macOS Design**: Compact `304pt` Control Center popover, 1×/2× template menu bar icon (auto dark/light mode), auto-dismissing transient notices, and Launch at Login support.

## Requirements

- macOS 13.0+ (Apple Silicon or Intel)
- Xcode Command Line Tools (`xcode-select --install`)
- [`sing-box`](https://github.com/SagerNet/sing-box) installed at `~/.local/bin/sing-box`, `/opt/homebrew/bin/sing-box`, or `/usr/local/bin/sing-box`

## Quick Start

### 1. Prepare `sing-box` configuration

Place your `sing-box` client config at `~/.config/sing-box/config.json` and rule sets under `~/.config/sing-box/rules/`.

You can start from the templates in [`examples/`](examples/):

- [`examples/server-config.example.json`](examples/server-config.example.json) — Remote Linux `sing-box` server (Shadowsocks-2022 + Cloudflare DoH `1.1.1.1` + IPv4-only exit to avoid IPv6 region drift).
- [`examples/client-config.example.json`](examples/client-config.example.json) — Local macOS split-routing config (routes Google / Gemini / Antigravity via `overseas`, rejects `play.googleapis.com`, sends everything else `direct`).

Generate a Shadowsocks-2022 key with:

```bash
sing-box generate rand --base64 32
```

Download Google rule sets (optional, used by the example config):

```bash
mkdir -p ~/.config/sing-box/rules
curl -fL -o ~/.config/sing-box/rules/geosite-google.srs \
  https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-google.srs
curl -fL -o ~/.config/sing-box/rules/geoip-google.srs \
  https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo/geoip/google.srs
```

### 2. Build & Launch SplitFlow

```bash
git clone https://github.com/dechaosong/SplitFlow.git
cd SplitFlow
chmod +x Scripts/build.sh
./Scripts/build.sh
```

`Scripts/build.sh` compiles both `SplitFlow` and the bundled `sysdns-relay` helper for your CPU architecture, signs `~/Applications/SplitFlow.app`, and launches it in the menu bar.

### 3. Enable Split-Routing

Click the peeking cat icon in your macOS menu bar and toggle **SplitFlow ON**, or click **Refresh NICs (刷新网卡)** to validate `config.json`, install the `launchd` service, and align all active wired/wireless network interfaces.

## Customization

SplitFlow works out of the box with sensible defaults and automatically reads the remote server IP/port from `~/.config/sing-box/config.json`.

To customize bypass domains, `no_proxy` rules, labels, or attach a custom remote-node wake/restart command, create `~/.config/sing-box/splitflow.json` (see [`examples/splitflow.example.json`](examples/splitflow.example.json)):

```json
{
  "title": "本地分流",
  "subtitle": "Gemini / AGY 专线",
  "remoteLabel": "Singapore",
  "localPort": 7890,
  "extraBypassDomains": ["*.corp.example.com", "corp.example.com"],
  "extraNoProxy": [".corp.example.com", "corp.example.com"],
  "recoveryCommand": "~/.config/sing-box/recover-node.sh",
  "recoveryButtonTitle": "唤醒节点",
  "blockTelemetryCheck": true
}
```

| Field | Description |
|---|---|
| `title` / `subtitle` / `remoteLabel` | Display labels in the popover header and status strip |
| `localPort` | Local `sing-box` mixed inbound port (default `7890`) |
| `extraBypassDomains` | Additional domains/CIDRs appended to macOS `BypassDomains` |
| `extraNoProxy` | Additional entries appended to `no_proxy` / `NO_PROXY` |
| `recoveryCommand` | Optional shell command executed when clicking the 3rd action tile (e.g. wake a cloud VM or restart remote `sing-box` over SSH) |
| `recoveryButtonTitle` | Custom label for the 3rd action tile |
| `blockTelemetryCheck` | Toggle the `play.googleapis.com` block probe in Self-Check (default `true`) |

## Custom App Icon

Replace the app icon with any square PNG/JPG:

```bash
swiftc -O -framework AppKit Scripts/pack_icon.swift -o /tmp/pack_icon
/tmp/pack_icon /path/to/your_square_image.png Assets
iconutil -c icns Assets/AppIcon.iconset -o Assets/AppIcon.icns
rm -rf Assets/AppIcon.iconset /tmp/pack_icon
./Scripts/build.sh
```

## License

[MIT](LICENSE)
