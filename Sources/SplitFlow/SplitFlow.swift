import AppKit
import CFNetwork
import Darwin
import Foundation
import SwiftUI

// MARK: - User Configuration & Defaults

struct SplitFlowUserSettings: Decodable {
    var title: String?
    var subtitle: String?
    var remoteLabel: String?
    var localPort: UInt16?
    var defaultRemoteHost: String?
    var defaultRemotePort: UInt16?
    var extraBypassDomains: [String]?
    var extraNoProxy: [String]?
    var recoveryCommand: String?
    var recoveryButtonTitle: String?
    var blockTelemetryCheck: Bool?
}

enum SplitFlowConfig {
    static let home = FileManager.default.homeDirectoryForCurrentUser.path
    static let singBoxDir = "\(home)/.config/sing-box"
    static let singBoxConfig = "\(singBoxDir)/config.json"
    static let userSettingsPath = "\(singBoxDir)/splitflow.json"
    static let proxyEnvPath = "\(singBoxDir)/proxy.env"
    static let enabledFlagPath = "\(singBoxDir)/enabled"
    static let singBoxStateDir = "\(home)/.local/state/sing-box-proxy"
    static let singBoxLog = "\(singBoxStateDir)/sing-box.log"
    static let sysDnsLog = "\(singBoxStateDir)/sysdns-relay.log"
    static let singBoxPlistLabel = "local.sing-box-proxy"
    static let singBoxPlistPath = "\(home)/Library/LaunchAgents/\(singBoxPlistLabel).plist"
    static let sysDnsPlistLabel = "local.sing-box-sysdns"
    static let sysDnsPlistPath = "\(home)/Library/LaunchAgents/\(sysDnsPlistLabel).plist"
    static let sysDnsPort: UInt16 = 17853

    static let appPlistLabel = "local.splitflow-app"
    static let launchAgentsDir = "\(home)/Library/LaunchAgents"
    static let appPlistPath = "\(launchAgentsDir)/\(appPlistLabel).plist"
    static var appBundlePath: String {
        let current = Bundle.main.bundlePath
        return current.hasSuffix(".app") ? current : "\(home)/Applications/SplitFlow.app"
    }

    static let execPath = "\(home)/.npm-global/bin:\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    static let defaultBypassDomains: [String] = [
        "localhost", "127.0.0.1", "::1", "*.local", "169.254/16",
        "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10"
    ]

    static let defaultNoProxyList: [String] = [
        "127.0.0.1", "localhost", "::1", ".local",
        "127.0.0.0/8", "169.254.0.0/16", "100.64.0.0/10",
        "172.16.0.0/12", "192.168.0.0/16", "10.0.0.0/8",
        "fe80::/10", "fd00::/8"
    ]

    static func resolveSingBoxBin() -> String {
        let candidates = [
            "\(home)/.local/bin/sing-box",
            "/opt/homebrew/bin/sing-box",
            "/usr/local/bin/sing-box"
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return candidates[0]
    }

    static func loadUserSettings() -> SplitFlowUserSettings {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: userSettingsPath)),
              let decoded = try? JSONDecoder().decode(SplitFlowUserSettings.self, from: data) else {
            return SplitFlowUserSettings()
        }
        return decoded
    }

    static func localProxyPort(settings: SplitFlowUserSettings = loadUserSettings()) -> UInt16 {
        settings.localPort ?? 7890
    }

    static func bypassDomains(settings: SplitFlowUserSettings = loadUserSettings()) -> [String] {
        var result = defaultBypassDomains
        for item in (settings.extraBypassDomains ?? []) where !item.isEmpty && !result.contains(item) {
            result.append(item)
        }
        return result
    }

    static func noProxyEnvValue(settings: SplitFlowUserSettings = loadUserSettings()) -> String {
        var result = defaultNoProxyList
        for item in (settings.extraNoProxy ?? []) where !item.isEmpty && !result.contains(item) {
            result.append(item)
        }
        return result.joined(separator: ",")
    }
}

// MARK: - Low-level Socket & Shell Helpers

struct ShellResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String
}

func runShell(_ executable: String, args: [String], timeout: TimeInterval = 30) -> ShellResult {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: executable)
    proc.arguments = args
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = SplitFlowConfig.execPath
    env["HOME"] = SplitFlowConfig.home
    proc.environment = env

    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe

    do {
        try proc.run()
    } catch {
        return ShellResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
    }

    let deadline = DispatchTime.now() + timeout
    let group = DispatchGroup()
    group.enter()
    proc.terminationHandler = { _ in group.leave() }

    if group.wait(timeout: deadline) == .timedOut {
        proc.terminate()
        return ShellResult(exitCode: 124, stdout: "", stderr: "Timed out after \(Int(timeout))s")
    }

    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    return ShellResult(
        exitCode: proc.terminationStatus,
        stdout: String(data: outData, encoding: .utf8) ?? "",
        stderr: String(data: errData, encoding: .utf8) ?? ""
    )
}

func tcpProbeHost(host: String, port: UInt16, timeoutMs: Int32 = 1500) -> Int? {
    guard !host.isEmpty else { return nil }
    let start = DispatchTime.now()

    var hints = addrinfo()
    hints.ai_family = AF_UNSPEC
    hints.ai_socktype = SOCK_STREAM

    var resList: UnsafeMutablePointer<addrinfo>?
    let portStr = "\(port)"
    guard getaddrinfo(host, portStr, &hints, &resList) == 0, let first = resList else {
        return nil
    }
    defer { freeaddrinfo(resList) }

    var cursor: UnsafeMutablePointer<addrinfo>? = first
    while let ai = cursor {
        let fd = socket(ai.pointee.ai_family, ai.pointee.ai_socktype, ai.pointee.ai_protocol)
        if fd >= 0 {
            let flags = fcntl(fd, F_GETFL, 0)
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            let res = connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen)
            if res == 0 {
                close(fd)
                let elapsed = Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
                return max(1, elapsed)
            }
            if errno == EINPROGRESS {
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let pollRes = poll(&pfd, 1, timeoutMs)
                if pollRes > 0 {
                    var soError: Int32 = 0
                    var len = socklen_t(MemoryLayout<Int32>.size)
                    if getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) == 0 && soError == 0 {
                        close(fd)
                        let elapsed = Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
                        return max(1, elapsed)
                    }
                }
            }
            close(fd)
        }
        cursor = ai.pointee.ai_next
    }
    return nil
}

func readConfiguredRemoteServer(settings: SplitFlowUserSettings) -> (host: String, port: UInt16) {
    let fallbackHost = settings.defaultRemoteHost ?? ""
    let fallbackPort = settings.defaultRemotePort ?? 3129
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: SplitFlowConfig.singBoxConfig)),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let outbounds = json["outbounds"] as? [[String: Any]] else {
        return (fallbackHost, fallbackPort)
    }
    for ob in outbounds {
        let tag = (ob["tag"] as? String) ?? ""
        let type = (ob["type"] as? String) ?? ""
        if tag == "overseas" || type == "shadowsocks" || type == "vless" || type == "vmess" || type == "trojan" || type == "socks" || type == "http" {
            if let host = ob["server"] as? String, !host.isEmpty {
                let portNum = (ob["server_port"] as? Int) ?? Int(fallbackPort)
                return (host, UInt16(clamping: portNum))
            }
        }
    }
    return (fallbackHost, fallbackPort)
}

// MARK: - Models

enum OverallState {
    case activeHealthy
    case activeWarning
    case disabled
}

struct CheckItem: Identifiable {
    let id = UUID()
    let name: String
    let ok: Bool
    let detail: String
}

// MARK: - Proxy Controller

@MainActor
final class SplitFlowController: ObservableObject {
    @Published var isEnabled: Bool = false
    @Published var isBusy: Bool = false
    @Published var singBoxRunning: Bool = false
    @Published var systemProxyOn: Bool = false
    @Published var launchdEnvOn: Bool = false
    @Published var remoteHost: String = ""
    @Published var remotePort: UInt16 = 3129
    @Published var localPort: UInt16 = 7890
    @Published var remoteLatencyMs: Int? = nil
    @Published var launchAtLogin: Bool = false

    @Published var appTitle: String = "本地分流"
    @Published var appSubtitle: String = "Gemini / AGY 专线"
    @Published var remoteLabel: String = "远端节点"
    @Published var recoveryButtonTitle: String = "检测节点"
    @Published var hasRecoveryCommand: Bool = false

    @Published var statusBanner: String? = nil
    @Published var statusBannerIsError: Bool = false
    @Published var checkResults: [CheckItem] = []
    @Published var isChecking: Bool = false
    @Published var isRecoveringNode: Bool = false

    var onStateChanged: ((OverallState) -> Void)?
    private var timer: Timer?
    private var bannerDismissWorkItem: DispatchWorkItem?

    func showBanner(_ text: String, isError: Bool = false, autoDismiss: Bool = true) {
        bannerDismissWorkItem?.cancel()
        bannerDismissWorkItem = nil
        statusBanner = text
        statusBannerIsError = isError
        guard !isError && autoDismiss else { return }
        let item = DispatchWorkItem { [weak self] in
            withAnimation(.easeInOut(duration: 0.22)) {
                self?.statusBanner = nil
            }
        }
        bannerDismissWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: item)
    }

    func dismissBanner() {
        bannerDismissWorkItem?.cancel()
        bannerDismissWorkItem = nil
        withAnimation(.easeInOut(duration: 0.15)) {
            statusBanner = nil
        }
    }

    var overallState: OverallState {
        if !isEnabled && !systemProxyOn { return .disabled }
        if isEnabled && singBoxRunning && systemProxyOn && (remoteHost.isEmpty || remoteLatencyMs != nil) {
            return .activeHealthy
        }
        return .activeWarning
    }

    var badgeText: String {
        if isBusy { return "切换中" }
        switch overallState {
        case .activeHealthy: return "正常"
        case .activeWarning: return "待处理"
        case .disabled: return "已关闭"
        }
    }

    var badgeColor: Color {
        if isBusy { return .blue }
        switch overallState {
        case .activeHealthy: return .green
        case .activeWarning: return .orange
        case .disabled: return .secondary
        }
    }

    var headlineSubtitle: String {
        if isBusy { return "正在应用网络配置…" }
        if !isEnabled && !systemProxyOn { return "原生直连 · 可切其他代理" }
        if !singBoxRunning { return "网关未运行 · 点刷新网卡" }
        if !systemProxyOn { return "代理未对齐 · 点刷新网卡" }
        if !remoteHost.isEmpty && remoteLatencyMs == nil { return "\(remoteLabel)暂不可达" }
        return appSubtitle
    }

    init() {
        refreshStatus()
        timer = Timer.scheduledTimer(withTimeInterval: 25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshStatus()
            }
        }
    }

    func refreshStatus() {
        let settings = SplitFlowConfig.loadUserSettings()
        let port = SplitFlowConfig.localProxyPort(settings: settings)
        let remote = readConfiguredRemoteServer(settings: settings)
        let flagExists = FileManager.default.fileExists(atPath: SplitFlowConfig.enabledFlagPath)
        let appAutostart = FileManager.default.fileExists(atPath: SplitFlowConfig.appPlistPath)

        var sysProxyActive = false
        if let dict = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] {
            let httpEn = (dict["HTTPEnable"] as? Int ?? 0) == 1
            let httpsEn = (dict["HTTPSEnable"] as? Int ?? 0) == 1
            let host = (dict["HTTPProxy"] as? String) ?? ""
            let p = (dict["HTTPPort"] as? Int) ?? 0
            sysProxyActive = httpEn && httpsEn && host == "127.0.0.1" && p == Int(port)
        }

        let title = settings.title ?? "本地分流"
        let subtitle = settings.subtitle ?? "Gemini / AGY 专线"
        let label = settings.remoteLabel ?? "远端节点"
        let cmd = (settings.recoveryCommand ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let recTitle = settings.recoveryButtonTitle ?? (cmd.isEmpty ? "检测节点" : "唤醒节点")

        Task.detached(priority: .userInitiated) {
            let localMs = tcpProbeHost(host: "127.0.0.1", port: port, timeoutMs: 800)
            let remoteMs = remote.host.isEmpty ? nil : tcpProbeHost(host: remote.host, port: remote.port, timeoutMs: 1500)
            let envRes = runShell("/bin/launchctl", args: ["getenv", "HTTP_PROXY"], timeout: 3)
            let envActive = envRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "http://127.0.0.1:\(port)"

            await MainActor.run {
                self.localPort = port
                self.remoteHost = remote.host
                self.remotePort = remote.port
                self.appTitle = title
                self.appSubtitle = subtitle
                self.remoteLabel = label
                self.hasRecoveryCommand = !cmd.isEmpty
                self.recoveryButtonTitle = recTitle
                self.isEnabled = flagExists
                self.singBoxRunning = (localMs != nil)
                self.systemProxyOn = sysProxyActive
                self.launchdEnvOn = envActive
                self.remoteLatencyMs = remoteMs
                self.launchAtLogin = appAutostart
                self.onStateChanged?(self.overallState)
            }
        }
    }

    func toggleProxy(to enable: Bool) {
        guard !isBusy else { return }
        isBusy = true
        showBanner(
            enable ? "正在拉起本机网关并开启分流…" : "正在安全关闭系统代理并停用分流…",
            isError: false,
            autoDismiss: false
        )

        Task.detached(priority: .userInitiated) {
            let err: String? = enable ? Self.performEnable(fullSetup: false) : Self.performDisable(stopDaemon: true)
            await MainActor.run {
                self.isBusy = false
                if let err = err {
                    self.showBanner(err, isError: true, autoDismiss: false)
                } else {
                    self.showBanner(
                        enable ? "分流已开启，新终端与桌面端即时生效" : "分流已安全关闭，当前已恢复原生直连",
                        isError: false,
                        autoDismiss: true
                    )
                }
                self.refreshStatus()
            }
        }
    }

    func oneClickSetupAndRefresh() {
        guard !isBusy else { return }
        isBusy = true
        showBanner("正在校验配置并刷新全部有线 / 无线网卡…", isError: false, autoDismiss: false)

        Task.detached(priority: .userInitiated) {
            let err = Self.performEnable(fullSetup: true)
            await MainActor.run {
                self.isBusy = false
                if let err = err {
                    self.showBanner(err, isError: true, autoDismiss: false)
                } else {
                    self.showBanner("全部网卡与环境变量已刷齐", isError: false, autoDismiss: true)
                }
                self.refreshStatus()
            }
        }
    }

    func disableAndQuit() {
        isBusy = true
        showBanner("正在彻底关闭分流并退出…", isError: false, autoDismiss: false)
        Task.detached(priority: .userInitiated) {
            _ = Self.performDisable(stopDaemon: true)
            await MainActor.run {
                NSApplication.shared.terminate(nil)
            }
        }
    }

    func setLaunchAtLogin(_ enable: Bool) {
        let uid = getuid()
        if enable {
            try? FileManager.default.createDirectory(atPath: SplitFlowConfig.launchAgentsDir, withIntermediateDirectories: true)
            let plist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
              <key>Label</key><string>\(SplitFlowConfig.appPlistLabel)</string>
              <key>ProgramArguments</key><array>
                <string>\(SplitFlowConfig.appBundlePath)/Contents/MacOS/SplitFlow</string>
              </array>
              <key>RunAtLoad</key><true/>
              <key>KeepAlive</key><false/>
              <key>ProcessType</key><string>Interactive</string>
            </dict></plist>
            """
            try? plist.write(toFile: SplitFlowConfig.appPlistPath, atomically: true, encoding: .utf8)
            launchAtLogin = true
            showBanner("已开启开机自启", isError: false, autoDismiss: true)
        } else {
            _ = runShell("/bin/launchctl", args: ["bootout", "gui/\(uid)/\(SplitFlowConfig.appPlistLabel)"], timeout: 5)
            try? FileManager.default.removeItem(atPath: SplitFlowConfig.appPlistPath)
            launchAtLogin = false
            showBanner("已取消开机自启", isError: false, autoDismiss: true)
        }
    }

    func recoverOrCheckRemoteNode() {
        guard !isRecoveringNode else { return }
        isRecoveringNode = true
        let settings = SplitFlowConfig.loadUserSettings()
        let recoveryCmd = (settings.recoveryCommand ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        showBanner(
            recoveryCmd.isEmpty ? "正在探测远端节点并校验本机网关…" : "正在执行远端节点恢复脚本…",
            isError: false,
            autoDismiss: false
        )

        Task.detached(priority: .userInitiated) {
            if !recoveryCmd.isEmpty {
                let res = runShell("/bin/zsh", args: ["-lc", recoveryCmd], timeout: 90)
                if res.exitCode != 0 {
                    let detail = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    let msg = detail.isEmpty ? "恢复脚本退出码 \(res.exitCode)" : String(detail.prefix(80))
                    await MainActor.run {
                        self.isRecoveringNode = false
                        self.showBanner("节点恢复失败：\(msg)", isError: true, autoDismiss: false)
                        self.refreshStatus()
                    }
                    return
                }
            }

            let freshSettings = SplitFlowConfig.loadUserSettings()
            let remote = readConfiguredRemoteServer(settings: freshSettings)
            let latency = remote.host.isEmpty ? nil : tcpProbeHost(host: remote.host, port: remote.port, timeoutMs: 2500)

            await MainActor.run {
                self.isRecoveringNode = false
                if remote.host.isEmpty {
                    self.showBanner("未在 config.json 中检测到远端节点地址", isError: true, autoDismiss: false)
                } else if let ms = latency {
                    self.showBanner("远端节点已就绪（\(remote.host) · \(ms)ms）", isError: false, autoDismiss: true)
                } else {
                    self.showBanner("远端节点 \(remote.host):\(remote.port) 暂不可达", isError: true, autoDismiss: false)
                }
                self.refreshStatus()
            }
        }
    }

    func runSelfCheck() {
        guard !isChecking else { return }
        isChecking = true

        Task.detached(priority: .userInitiated) {
            let settings = SplitFlowConfig.loadUserSettings()
            let port = SplitFlowConfig.localProxyPort(settings: settings)
            let proxy = "http://127.0.0.1:\(port)"
            let useProxy = FileManager.default.fileExists(atPath: SplitFlowConfig.enabledFlagPath)
                && tcpProbeHost(host: "127.0.0.1", port: port, timeoutMs: 500) != nil

            func curlProbe(url: String, expectCodes: Set<String>) -> (Bool, String) {
                var args = ["-sS", "--max-time", "6", "-o", "/dev/null", "-w", "%{http_code} %{time_total}"]
                if useProxy { args += ["-x", proxy] }
                args.append(url)
                let r = runShell("/usr/bin/curl", args: args, timeout: 8)
                let parts = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
                let code = parts.first.map(String.init) ?? "ERR"
                let ms: String = (parts.count > 1).then { Double(parts[1]).map { "\(Int($0 * 1000))ms" } } ?? "超时"
                let ok = r.exitCode == 0 && expectCodes.contains(code)
                return (ok, ok ? "\(code) · \(ms)" : "\(code) (\(ms))")
            }

            var items: [CheckItem] = []

            let g = curlProbe(url: "https://www.google.com/generate_204", expectCodes: ["204", "200"])
            items.append(CheckItem(name: "Google / Gemini", ok: g.0, detail: g.1))

            let a = curlProbe(url: "https://daily-cloudcode-pa.googleapis.com", expectCodes: ["200", "401", "403", "404"])
            items.append(CheckItem(name: "Antigravity API", ok: a.0, detail: a.1))

            let cn = curlProbe(url: "https://www.baidu.com", expectCodes: ["200", "301", "302"])
            items.append(CheckItem(name: "国内直连 (Baidu)", ok: cn.0, detail: cn.1))

            if useProxy {
                let singBoxBin = SplitFlowConfig.resolveSingBoxBin()
                let trace = runShell(singBoxBin, args: [
                    "tools", "fetch", "-c", SplitFlowConfig.singBoxConfig,
                    "-o", "overseas", "https://www.cloudflare.com/cdn-cgi/trace"
                ], timeout: 8)
                let loc = trace.stdout.split(separator: "\n").first(where: { $0.hasPrefix("loc=") }).map(String.init) ?? ""
                let colo = trace.stdout.split(separator: "\n").first(where: { $0.hasPrefix("colo=") }).map(String.init) ?? ""
                let okExit = trace.exitCode == 0 && !loc.isEmpty
                items.append(CheckItem(name: "海外出口地域", ok: okExit, detail: okExit ? "\(loc) \(colo)" : "不可达"))

                if settings.blockTelemetryCheck ?? true {
                    let p = runShell("/usr/bin/curl", args: ["-sS", "--max-time", "4", "-x", proxy, "-o", "/dev/null", "https://play.googleapis.com/"], timeout: 6)
                    let blocked = p.exitCode != 0
                    items.append(CheckItem(name: "遥测拦截 (play)", ok: blocked, detail: blocked ? "已拦断" : "未拦截"))
                }
            }

            let finalItems = items
            await MainActor.run {
                self.checkResults = finalItems
                self.isChecking = false
            }
        }
    }

    // MARK: - Core System Operations

    private nonisolated static func listActiveNetworkServices() -> [String] {
        let res = runShell("/usr/sbin/networksetup", args: ["-listallnetworkservices"], timeout: 8)
        guard res.exitCode == 0 else { return [] }
        return res.stdout
            .split(separator: "\n")
            .dropFirst()
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("*") }
    }

    private nonisolated static func ensureBaseConfigFiles(settings: SplitFlowUserSettings, singBoxBin: String) {
        let fm = FileManager.default
        let port = SplitFlowConfig.localProxyPort(settings: settings)
        let noProxy = SplitFlowConfig.noProxyEnvValue(settings: settings)
        try? fm.createDirectory(atPath: SplitFlowConfig.singBoxDir, withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: SplitFlowConfig.singBoxStateDir, withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: SplitFlowConfig.launchAgentsDir, withIntermediateDirectories: true)

        let envContent = """
        export http_proxy="http://127.0.0.1:\(port)"
        export https_proxy="$http_proxy"
        export HTTP_PROXY="$http_proxy"
        export HTTPS_PROXY="$http_proxy"
        export no_proxy="\(noProxy)"
        export NO_PROXY="$no_proxy"
        """
        try? envContent.write(toFile: SplitFlowConfig.proxyEnvPath, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: SplitFlowConfig.proxyEnvPath)

        let singBoxPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>Label</key><string>\(SplitFlowConfig.singBoxPlistLabel)</string>
          <key>ProgramArguments</key><array>
            <string>/bin/sh</string><string>-c</string>
            <string>if [ -f "$1/enabled" ] &amp;&amp; [ -r "$1/proxy.env" ]; then . "$1/proxy.env"; /bin/launchctl setenv http_proxy "$http_proxy"; /bin/launchctl setenv https_proxy "$https_proxy"; /bin/launchctl setenv HTTP_PROXY "$HTTP_PROXY"; /bin/launchctl setenv HTTPS_PROXY "$HTTPS_PROXY"; /bin/launchctl setenv no_proxy "$no_proxy"; /bin/launchctl setenv NO_PROXY "$NO_PROXY"; fi; exec "$2" run -c "$1/config.json"</string>
            <string>--</string><string>\(SplitFlowConfig.singBoxDir)</string><string>\(singBoxBin)</string>
          </array>
          <key>RunAtLoad</key><false/>
          <key>KeepAlive</key><dict><key>PathState</key><dict><key>\(SplitFlowConfig.enabledFlagPath)</key><true/></dict></dict>
          <key>ThrottleInterval</key><integer>5</integer><key>ProcessType</key><string>Background</string>
          <key>WorkingDirectory</key><string>\(SplitFlowConfig.singBoxStateDir)</string>
          <key>StandardOutPath</key><string>\(SplitFlowConfig.singBoxLog)</string>
          <key>StandardErrorPath</key><string>\(SplitFlowConfig.singBoxLog)</string>
        </dict></plist>
        """
        try? singBoxPlist.write(toFile: SplitFlowConfig.singBoxPlistPath, atomically: true, encoding: .utf8)

        let bundledSysDns = "\(SplitFlowConfig.appBundlePath)/Contents/MacOS/sysdns-relay"
        let localSysDns = "\(SplitFlowConfig.home)/.local/bin/sysdns-relay"
        let resolvedSysDns = fm.isExecutableFile(atPath: bundledSysDns) ? bundledSysDns : localSysDns
        if fm.isExecutableFile(atPath: resolvedSysDns) {
            let sysDnsPlist = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0"><dict>
              <key>Label</key><string>\(SplitFlowConfig.sysDnsPlistLabel)</string>
              <key>ProgramArguments</key><array>
                <string>\(resolvedSysDns)</string>
                <string>\(SplitFlowConfig.sysDnsPort)</string>
              </array>
              <key>RunAtLoad</key><false/>
              <key>KeepAlive</key><dict><key>PathState</key><dict><key>\(SplitFlowConfig.enabledFlagPath)</key><true/></dict></dict>
              <key>ThrottleInterval</key><integer>3</integer><key>ProcessType</key><string>Background</string>
              <key>StandardOutPath</key><string>\(SplitFlowConfig.sysDnsLog)</string>
              <key>StandardErrorPath</key><string>\(SplitFlowConfig.sysDnsLog)</string>
            </dict></plist>
            """
            try? sysDnsPlist.write(toFile: SplitFlowConfig.sysDnsPlistPath, atomically: true, encoding: .utf8)
        }

        let zshenv = "\(SplitFlowConfig.home)/.zshenv"
        let current = (try? String(contentsOfFile: zshenv, encoding: .utf8)) ?? ""
        if !current.contains("sing-box/proxy.env") {
            let block = "\n# sing-box local proxy\nif [[ -f \"$HOME/.config/sing-box/enabled\" && -r \"$HOME/.config/sing-box/proxy.env\" ]]; then\n  source \"$HOME/.config/sing-box/proxy.env\"\nfi\n"
            try? (current + block).write(toFile: zshenv, atomically: true, encoding: .utf8)
        }
    }

    private nonisolated static func performEnable(fullSetup: Bool) -> String? {
        let settings = SplitFlowConfig.loadUserSettings()
        let port = SplitFlowConfig.localProxyPort(settings: settings)
        let singBoxBin = SplitFlowConfig.resolveSingBoxBin()

        guard FileManager.default.isExecutableFile(atPath: singBoxBin) else {
            return "未找到 sing-box（请安装到 ~/.local/bin 或 Homebrew）"
        }
        guard FileManager.default.fileExists(atPath: SplitFlowConfig.singBoxConfig) else {
            return "未找到 ~/.config/sing-box/config.json"
        }

        if fullSetup {
            let chk = runShell(singBoxBin, args: ["check", "-c", SplitFlowConfig.singBoxConfig], timeout: 8)
            if chk.exitCode != 0 {
                return "sing-box 配置校验失败：\(chk.stderr.prefix(100))"
            }
        }

        ensureBaseConfigFiles(settings: settings, singBoxBin: singBoxBin)
        FileManager.default.createFile(atPath: SplitFlowConfig.enabledFlagPath, contents: nil)

        let uid = getuid()
        if FileManager.default.fileExists(atPath: SplitFlowConfig.sysDnsPlistPath) {
            if fullSetup {
                _ = runShell("/bin/launchctl", args: ["bootout", "gui/\(uid)/\(SplitFlowConfig.sysDnsPlistLabel)"], timeout: 6)
                _ = runShell("/bin/launchctl", args: ["bootstrap", "gui/\(uid)", SplitFlowConfig.sysDnsPlistPath], timeout: 6)
            } else {
                let sysDnsCheck = runShell("/bin/launchctl", args: ["print", "gui/\(uid)/\(SplitFlowConfig.sysDnsPlistLabel)"], timeout: 4)
                if sysDnsCheck.exitCode != 0 {
                    _ = runShell("/bin/launchctl", args: ["bootstrap", "gui/\(uid)", SplitFlowConfig.sysDnsPlistPath], timeout: 6)
                }
            }
            _ = runShell("/bin/launchctl", args: ["kickstart", "gui/\(uid)/\(SplitFlowConfig.sysDnsPlistLabel)"], timeout: 4)
        }

        if fullSetup || tcpProbeHost(host: "127.0.0.1", port: port, timeoutMs: 400) == nil {
            _ = runShell("/bin/launchctl", args: ["bootout", "gui/\(uid)/\(SplitFlowConfig.singBoxPlistLabel)"], timeout: 6)
            let boot = runShell("/bin/launchctl", args: ["bootstrap", "gui/\(uid)", SplitFlowConfig.singBoxPlistPath], timeout: 8)
            if boot.exitCode != 0 {
                _ = runShell("/bin/launchctl", args: ["kickstart", "-k", "gui/\(uid)/\(SplitFlowConfig.singBoxPlistLabel)"], timeout: 8)
            }
        }

        var ready = false
        for _ in 0..<20 {
            if tcpProbeHost(host: "127.0.0.1", port: port, timeoutMs: 300) != nil {
                ready = true
                break
            }
            usleep(200_000)
        }
        if !ready {
            return "本机 sing-box 启动失败（:\(port) 未监听），请查看日志"
        }

        let proxyURL = "http://127.0.0.1:\(port)"
        let noProxy = SplitFlowConfig.noProxyEnvValue(settings: settings)
        for (k, v) in [
            ("http_proxy", proxyURL), ("https_proxy", proxyURL),
            ("HTTP_PROXY", proxyURL), ("HTTPS_PROXY", proxyURL),
            ("no_proxy", noProxy), ("NO_PROXY", noProxy)
        ] {
            _ = runShell("/bin/launchctl", args: ["setenv", k, v], timeout: 3)
        }

        let portStr = "\(port)"
        let bypass = SplitFlowConfig.bypassDomains(settings: settings)
        for svc in listActiveNetworkServices() {
            _ = runShell("/usr/sbin/networksetup", args: ["-setwebproxy", svc, "127.0.0.1", portStr], timeout: 5)
            _ = runShell("/usr/sbin/networksetup", args: ["-setsecurewebproxy", svc, "127.0.0.1", portStr], timeout: 5)
            _ = runShell("/usr/sbin/networksetup", args: ["-setsocksfirewallproxy", svc, "127.0.0.1", portStr], timeout: 5)
            _ = runShell("/usr/sbin/networksetup", args: ["-setproxybypassdomains", svc] + bypass, timeout: 5)
            _ = runShell("/usr/sbin/networksetup", args: ["-setwebproxystate", svc, "on"], timeout: 5)
            _ = runShell("/usr/sbin/networksetup", args: ["-setsecurewebproxystate", svc, "on"], timeout: 5)
            _ = runShell("/usr/sbin/networksetup", args: ["-setsocksfirewallproxystate", svc, "on"], timeout: 5)
        }
        return nil
    }

    private nonisolated static func performDisable(stopDaemon: Bool) -> String? {
        for svc in listActiveNetworkServices() {
            _ = runShell("/usr/sbin/networksetup", args: ["-setwebproxystate", svc, "off"], timeout: 5)
            _ = runShell("/usr/sbin/networksetup", args: ["-setsecurewebproxystate", svc, "off"], timeout: 5)
            _ = runShell("/usr/sbin/networksetup", args: ["-setsocksfirewallproxystate", svc, "off"], timeout: 5)
        }

        try? FileManager.default.removeItem(atPath: SplitFlowConfig.enabledFlagPath)
        for k in ["http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY", "no_proxy", "NO_PROXY"] {
            _ = runShell("/bin/launchctl", args: ["unsetenv", k], timeout: 3)
        }

        if stopDaemon {
            let uid = getuid()
            _ = runShell("/bin/launchctl", args: ["bootout", "gui/\(uid)/\(SplitFlowConfig.singBoxPlistLabel)"], timeout: 6)
            _ = runShell("/bin/launchctl", args: ["bootout", "gui/\(uid)/\(SplitFlowConfig.sysDnsPlistLabel)"], timeout: 6)
        }
        return nil
    }
}

private extension Bool {
    func then<T>(_ body: () -> T?) -> T? {
        self ? body() : nil
    }
}

// MARK: - 18pt Template Menu Bar Icon (Peeking Smiling Cat, Native 1x & 2x)

func makeMenuBarIcon(state: OverallState) -> NSImage {
    let size = NSSize(width: 18, height: 18)
    let image = NSImage(size: size)
    for scale in [1, 2] {
        let pixels = 18 * scale
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixels,
            pixelsHigh: pixels,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let graphics = NSGraphicsContext(bitmapImageRep: bitmap) else {
            continue
        }

        let ctx = graphics.cgContext
        ctx.clear(CGRect(x: 0, y: 0, width: pixels, height: pixels))
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.translateBy(x: 0, y: CGFloat(pixels))
        ctx.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        drawPeekingCatMenuBarGlyph(state: state, in: ctx)
        NSGraphicsContext.restoreGraphicsState()

        bitmap.size = size
        image.addRepresentation(bitmap)
    }
    image.isTemplate = true
    return image
}

private func drawPeekingCatMenuBarGlyph(state: OverallState, in ctx: CGContext) {
    func shape(_ draw: (NSBezierPath) -> Void, width: CGFloat = 0, cut: Bool = false) {
        let path = NSBezierPath()
        draw(path)
        ctx.saveGState()
        ctx.setBlendMode(cut ? .clear : .normal)
        NSColor.black.set()
        if width > 0 {
            path.lineWidth = width
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.stroke()
        } else {
            path.fill()
        }
        ctx.restoreGState()
    }

    // Peeking smiling cat head over ledge
    shape({ p in
        p.move(to: NSPoint(x: 2, y: 13.8))
        p.curve(to: NSPoint(x: 2.8, y: 8.1), controlPoint1: NSPoint(x: 1, y: 11.8), controlPoint2: NSPoint(x: 2, y: 9.5))
        p.line(to: NSPoint(x: 2.4, y: 3.1))
        p.curve(to: NSPoint(x: 3.2, y: 2.5), controlPoint1: NSPoint(x: 2.3, y: 2.4), controlPoint2: NSPoint(x: 2.7, y: 2.2))
        p.line(to: NSPoint(x: 7.5, y: 5.2))
        p.curve(to: NSPoint(x: 11.1, y: 5), controlPoint1: NSPoint(x: 8.6, y: 4.9), controlPoint2: NSPoint(x: 10, y: 4.8))
        p.line(to: NSPoint(x: 15, y: 1.9))
        p.curve(to: NSPoint(x: 15.8, y: 2.2), controlPoint1: NSPoint(x: 15.5, y: 1.4), controlPoint2: NSPoint(x: 15.8, y: 1.6))
        p.line(to: NSPoint(x: 15.6, y: 7.5))
        p.curve(to: NSPoint(x: 16, y: 13.8), controlPoint1: NSPoint(x: 17.3, y: 10.2), controlPoint2: NSPoint(x: 17.1, y: 12.4))
        p.close()
    })

    // Smiling eyes cutout
    shape({ p in
        p.move(to: NSPoint(x: 4.3, y: 10.7))
        p.curve(to: NSPoint(x: 7.5, y: 10.1), controlPoint1: NSPoint(x: 5.1, y: 8.9), controlPoint2: NSPoint(x: 6.8, y: 8.8))
        p.move(to: NSPoint(x: 10.7, y: 9.9))
        p.curve(to: NSPoint(x: 13.8, y: 9.1), controlPoint1: NSPoint(x: 11.3, y: 8.3), controlPoint2: NSPoint(x: 12.8, y: 7.9))
    }, width: 1.25, cut: true)

    // Tiny nose cutout
    shape({ p in
        p.move(to: NSPoint(x: 8.2, y: 11.8))
        p.line(to: NSPoint(x: 10.4, y: 11.4))
        p.line(to: NSPoint(x: 9.5, y: 12.8))
        p.close()
    }, cut: true)

    // Ledge bar beneath the peeking cat
    shape({ p in
        p.move(to: NSPoint(x: 1.5, y: 15.7))
        p.line(to: NSPoint(x: 16.5, y: 15.7))
    }, width: 1.2)

    switch state {
    case .activeHealthy:
        break
    case .activeWarning:
        shape({ p in
            p.move(to: NSPoint(x: 13.8, y: 9.1))
            p.line(to: NSPoint(x: 17.1, y: 15.9))
            p.line(to: NSPoint(x: 10.5, y: 15.9))
            p.close()
        }, width: 2.5, cut: true)
        shape({ p in
            p.move(to: NSPoint(x: 13.8, y: 9.1))
            p.line(to: NSPoint(x: 17.1, y: 15.9))
            p.line(to: NSPoint(x: 10.5, y: 15.9))
            p.close()
        })
        shape({ p in
            p.move(to: NSPoint(x: 13.8, y: 12))
            p.line(to: NSPoint(x: 13.8, y: 13.4))
        }, width: 0.9, cut: true)
        shape({ p in
            p.appendOval(in: NSRect(x: 13.3, y: 14.4, width: 1, height: 1))
        }, cut: true)
    case .disabled:
        shape({ p in
            p.move(to: NSPoint(x: 2, y: 2))
            p.line(to: NSPoint(x: 16, y: 16))
        }, width: 3.6, cut: true)
        shape({ p in
            p.move(to: NSPoint(x: 2, y: 2))
            p.line(to: NSPoint(x: 16, y: 16))
        }, width: 1.35)
    }
}

// MARK: - Compact 3x3 Popover View

struct PopoverView: View {
    @ObservedObject var ctrl: SplitFlowController
    @State private var showQuitConfirm = false
    @State private var hoverHint: String? = nil
    @State private var hoverWorkItem: DispatchWorkItem? = nil

    private let avatarImage: NSImage? = {
        if let url = Bundle.main.url(forResource: "CatAvatar", withExtension: "png") {
            return NSImage(contentsOf: url)
        }
        return nil
    }()

    private var defaultInfoText: String {
        let hostText = ctrl.remoteHost.isEmpty ? "未配置" : ctrl.remoteHost
        switch ctrl.overallState {
        case .activeHealthy:
            return "Google / Gemini / AGY 走远端节点\n节点 \(hostText) · 其余直连"
        case .activeWarning:
            if !ctrl.singBoxRunning {
                return "本机网关未运行，当前无法分流\n点「刷新网卡」自动拉起并修复"
            }
            if !ctrl.systemProxyOn {
                return "系统代理未对齐，部分应用未生效\n点「刷新网卡」即可一键对齐"
            }
            return "\(ctrl.remoteLabel)暂不可达（\(hostText)）\n请检查网络，或点「\(ctrl.recoveryButtonTitle)」"
        case .disabled:
            return "当前原生直连，已释放代理端口\n可正常切换其他代理或全局 VPN"
        }
    }

    private func setHoverHint(_ text: String?) {
        hoverWorkItem?.cancel()
        let item = DispatchWorkItem {
            withAnimation(.easeInOut(duration: 0.12)) { hoverHint = text }
        }
        hoverWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10, execute: item)
    }

    var body: some View {
        VStack(spacing: 12) {
            // 1. Hero Header
            HStack(spacing: 11) {
                ZStack(alignment: .bottomTrailing) {
                    if let avatar = avatarImage {
                        Image(nsImage: avatar)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 44, height: 44)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .saturation(ctrl.overallState == .disabled ? 0.15 : 1.0)
                            .opacity(ctrl.overallState == .disabled ? 0.72 : 1.0)
                            .shadow(color: Color.black.opacity(0.22), radius: 4, y: 2)
                    } else {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.accentColor.opacity(0.18))
                            .frame(width: 44, height: 44)
                    }

                    Circle()
                        .fill(ctrl.badgeColor)
                        .frame(width: 11, height: 11)
                        .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
                        .offset(x: 2, y: 2)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(ctrl.appTitle)
                            .font(.system(size: 15, weight: .semibold))
                        StatusPill(text: ctrl.badgeText, color: ctrl.badgeColor)
                        if ctrl.isBusy {
                            ProgressView().controlSize(.mini)
                        }
                    }
                    Text(ctrl.headlineSubtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Toggle("", isOn: Binding(
                    get: { ctrl.isEnabled },
                    set: { ctrl.toggleProxy(to: $0) }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
                .disabled(ctrl.isBusy)
                .onHover { setHoverHint($0 ? "总开关：关闭后恢复原生直连\n方便切换其他代理或全局 VPN" : nil) }
            }

            // 2. Symmetric 3-Column Status Strip
            HStack(spacing: 0) {
                MetricCell(
                    label: "本机网关",
                    value: ctrl.singBoxRunning ? ":\(ctrl.localPort)" : "已停",
                    dotColor: ctrl.singBoxRunning ? .green : (ctrl.isEnabled ? .red : .secondary)
                ) { setHoverHint($0 ? "本机网关：sing-box :\(ctrl.localPort)\n零 TUN 模式，按域名精准分流" : nil) }

                Divider().frame(height: 24).opacity(0.45)

                MetricCell(
                    label: "系统代理",
                    value: ctrl.systemProxyOn ? (ctrl.launchdEnvOn ? "已对齐" : "待刷新") : "直连",
                    dotColor: ctrl.systemProxyOn ? (ctrl.launchdEnvOn ? .green : .orange) : .secondary
                ) { setHoverHint($0 ? "系统代理：macOS 与终端环境同步\n覆盖浏览器、桌面端与各类 CLI" : nil) }

                Divider().frame(height: 24).opacity(0.45)

                MetricCell(
                    label: ctrl.remoteLabel,
                    value: ctrl.remoteLatencyMs != nil ? "\(ctrl.remoteLatencyMs!)ms" : (ctrl.remoteHost.isEmpty ? "未配置" : "不可达"),
                    dotColor: ctrl.remoteLatencyMs != nil ? .green : (ctrl.isEnabled ? .orange : .secondary)
                ) { setHoverHint($0 ? "远端节点：\(ctrl.remoteHost.isEmpty ? "未配置" : "\(ctrl.remoteHost):\(ctrl.remotePort)")\n自动读取 config.json 中的上游地址" : nil) }
            }
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.042), in: RoundedRectangle(cornerRadius: 11, style: .continuous))

            // 3. Feedback Banner (transient notices auto-dismiss in 3.5s)
            if let msg = ctrl.statusBanner {
                HStack(spacing: 6) {
                    if ctrl.statusBannerIsError {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                    } else if ctrl.isBusy || ctrl.isRecoveringNode {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.green)
                    }
                    Text(msg)
                        .font(.system(size: 11))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button {
                        ctrl.dismissBanner()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6.5)
                .background(
                    (ctrl.statusBannerIsError ? Color.orange : Color.green).opacity(0.11),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                )
                .transition(.opacity)
            }

            // 4. Symmetric 3-Column Action Tiles
            HStack(spacing: 8) {
                ControlTile(
                    title: "刷新网卡",
                    icon: "arrow.triangle.2.circlepath",
                    tint: .blue,
                    busy: ctrl.isBusy,
                    onHoverChange: { setHoverHint($0 ? "刷新网卡：校验配置并刷齐全部网卡\n插扩展坞或切回分流时点此修复" : nil) },
                    action: { ctrl.oneClickSetupAndRefresh() }
                )

                ControlTile(
                    title: "连通自检",
                    icon: "checkmark.shield",
                    tint: .green,
                    busy: ctrl.isChecking,
                    onHoverChange: { setHoverHint($0 ? "连通自检：探测 Gemini / AGY\n同步校验直连、出口地域与拦截" : nil) },
                    action: { ctrl.runSelfCheck() }
                )

                ControlTile(
                    title: ctrl.isRecoveringNode ? "处理中…" : ctrl.recoveryButtonTitle,
                    icon: "power",
                    tint: .teal,
                    busy: ctrl.isRecoveringNode,
                    onHoverChange: {
                        setHoverHint($0
                            ? (ctrl.hasRecoveryCommand
                                ? "唤醒节点：运行自定义恢复脚本\n自动恢复远端节点并刷新延迟"
                                : "检测节点：探测远端节点连通延迟\n可在 splitflow.json 配置恢复脚本")
                            : nil)
                    },
                    action: { ctrl.recoverOrCheckRemoteNode() }
                )
            }

            // 5. Permanent Fixed-Height Info Strip (Zero layout jitter)
            HStack(alignment: .center, spacing: 7) {
                Image(systemName: hoverHint != nil ? "sparkles" : (ctrl.overallState == .activeWarning ? "exclamationmark.circle.fill" : "info.circle"))
                    .font(.system(size: 11))
                    .foregroundStyle(
                        hoverHint != nil
                            ? Color.accentColor
                            : (ctrl.overallState == .activeWarning ? Color.orange : Color.secondary)
                    )
                Text(hoverHint ?? defaultInfoText)
                    .font(.system(size: 10.5))
                    .lineSpacing(2.5)
                    .foregroundStyle(hoverHint != nil ? .primary : .secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 40, maxHeight: 40, alignment: .leading)
            .background(Color.primary.opacity(0.038), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            // 6. Expandable Self-Check Results
            if !ctrl.checkResults.isEmpty {
                let passed = ctrl.checkResults.filter { $0.ok }.count
                let total = ctrl.checkResults.count
                VStack(spacing: 5.5) {
                    HStack {
                        Text("自检结果")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        StatusPill(
                            text: passed == total ? "全部正常 \(passed)/\(total)" : "\(passed)/\(total) 通过",
                            color: passed == total ? .green : .orange
                        )
                        Spacer()
                        Button {
                            withAnimation(.easeInOut(duration: 0.15)) { ctrl.checkResults = [] }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }

                    Divider().opacity(0.4)

                    ForEach(ctrl.checkResults) { item in
                        HStack(spacing: 6) {
                            Image(systemName: item.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .font(.system(size: 10.5))
                                .foregroundStyle(item.ok ? .green : .red)
                            Text(item.name)
                                .font(.system(size: 11))
                            Spacer()
                            Text(item.detail)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(item.ok ? Color.green : Color.red)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background((item.ok ? Color.green : Color.red).opacity(0.12), in: Capsule())
                        }
                    }
                }
                .padding(10)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            Divider().opacity(0.5)

            // 7. Compact Footer
            if showQuitConfirm {
                HStack(spacing: 6) {
                    Button("仅退图标") {
                        NSApplication.shared.terminate(nil)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("关分流并退出") {
                        ctrl.disableAndQuit()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)

                    Spacer(minLength: 2)

                    Button("取消") {
                        showQuitConfirm = false
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 10) {
                    Toggle("开机自启", isOn: Binding(
                        get: { ctrl.launchAtLogin },
                        set: { ctrl.setLaunchAtLogin($0) }
                    ))
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
                    .onHover { setHoverHint($0 ? "开机自启：登录后自动常驻菜单栏\n后台轻量运行，不占 Dock 空间" : nil) }

                    Spacer()

                    FooterIconButton(icon: "folder") {
                        NSWorkspace.shared.open(URL(fileURLWithPath: SplitFlowConfig.singBoxDir))
                    } onHoverChange: { setHoverHint($0 ? "打开配置目录：~/.config/sing-box\n查看本机分流规则与运行日志" : nil) }

                    FooterIconButton(icon: "arrow.clockwise") {
                        ctrl.refreshStatus()
                    } onHoverChange: { setHoverHint($0 ? "刷新状态：重查本机网关与代理\n并重新探测远端节点连通延迟" : nil) }

                    Button {
                        showQuitConfirm = true
                    } label: {
                        Text("退出")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .onHover { setHoverHint($0 ? "退出选项：支持仅退出菜单栏图标\n或彻底关闭分流恢复原生直连" : nil) }
                }
            }
        }
        .padding(14)
        .frame(width: 304)
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Subviews

struct StatusPill: View {
    let text: String
    let color: Color

    var body: some View {
        HStack(spacing: 3.5) {
            Circle().fill(color).frame(width: 5, height: 5)
            Text(text)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 6.5)
        .padding(.vertical, 2)
        .background(color.opacity(0.14), in: Capsule())
    }
}

struct MetricCell: View {
    let label: String
    let value: String
    let dotColor: Color
    let onHoverChange: (Bool) -> Void

    var body: some View {
        VStack(spacing: 3) {
            HStack(spacing: 4) {
                Circle().fill(dotColor).frame(width: 5.5, height: 5.5)
                Text(label)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(value)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onHover { onHoverChange($0) }
    }
}

struct ControlTile: View {
    let title: String
    let icon: String
    let tint: Color
    var busy: Bool = false
    let onHoverChange: (Bool) -> Void
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    Circle()
                        .fill(tint.opacity(isHovered ? 0.26 : 0.16))
                        .frame(width: 28, height: 28)
                    if busy {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: icon)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(tint)
                    }
                }
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(
                Color.primary.opacity(isHovered ? 0.085 : 0.042),
                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(isHovered ? tint.opacity(0.36) : Color.primary.opacity(0.06), lineWidth: 0.9)
            )
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) { isHovered = hovering }
            onHoverChange(hovering)
        }
    }
}

struct FooterIconButton: View {
    let icon: String
    let action: () -> Void
    let onHoverChange: (Bool) -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11.5))
                .foregroundStyle(isHovered ? .primary : .secondary)
                .frame(width: 22, height: 22)
                .background(
                    isHovered ? Color.primary.opacity(0.08) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
            onHoverChange(hovering)
        }
    }
}

// MARK: - AppDelegate & Entry Point

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var controller: SplitFlowController!

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let bid = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
            if !others.isEmpty {
                NSApp.terminate(nil)
                return
            }
        }

        NSApp.setActivationPolicy(.accessory)

        controller = SplitFlowController()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem.button {
            button.image = makeMenuBarIcon(state: controller.overallState)
            button.imagePosition = .imageOnly
            button.action = #selector(togglePopover(_:))
            button.target = self
            button.toolTip = "SplitFlow"
        }

        controller.onStateChanged = { [weak self] newState in
            self?.statusItem.button?.image = makeMenuBarIcon(state: newState)
        }

        let hosting = NSHostingController(rootView: PopoverView(ctrl: controller))
        hosting.sizingOptions = .preferredContentSize

        popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = hosting
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            controller.refreshStatus()
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
