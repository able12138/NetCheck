import SwiftUI
import AppKit
import Darwin

/// 实时网速监视（对位「腾讯电脑管家」的加速球/悬浮窗，Mac 原生做法放菜单栏）
///
/// 数据来源：优先使用 sysctl `IFMIB_IFDATA` 的 `if_data64`（**64 位字节计数器**，不会在 4GB 处回绕），
/// 失败时回退至 `getifaddrs` 的 `AF_LINK`（32 位计数器，带回绕与异常跳变保护）。
@MainActor
final class NetSpeedMonitor: ObservableObject {
    @Published var downMbps: Double = 0
    @Published var upMbps: Double = 0
    @Published var ifName: String = ""
    @Published var totalDownMB: Double = 0
    @Published var totalUpMB: Double = 0
    @Published private(set) var hasSample = false

    private var lastIn: UInt64 = 0
    private var lastOut: UInt64 = 0
    private var lastAt: Date?
    private var lastIs64Bit = true
    private var tickCount = 0
    private var task: Task<Void, Never>?

    var isRunning: Bool { task != nil }

    func start(ifName: String = "", interval: Double = 1.0) {
        self.ifName = ifName.isEmpty ? Self.defaultInterface() : ifName
        task?.cancel()
        lastAt = nil
        tickCount = 0
        let initialEmpty = ifName.isEmpty
        task = Task { [weak self] in
            if initialEmpty, let active = await Self.detectActiveInterface() {
                if let self, !Task.isCancelled {
                    self.ifName = active
                }
            }
            while !Task.isCancelled {
                await self?.sample()
                try? await Task.sleep(nanoseconds: UInt64(max(0.25, interval) * 1_000_000_000))
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        lastAt = nil
    }

    private func sample() async {
        tickCount += 1
        // 定期（约每 15 秒）或接口名为空时自动重查默认出口网卡，避免切换 Wi-Fi/网线/VPN 后读数归零
        if ifName.isEmpty || tickCount % 15 == 0 {
            if let active = await Self.detectActiveInterface(), active != ifName {
                ifName = active
                lastAt = nil
            }
        }
        guard !ifName.isEmpty else { return }
        var name = ifName
        var result: (UInt64, UInt64, Bool)? = await Task.detached(priority: .utility) {
            NetSpeedMonitor.bytes64(ifName: name)
        }.value
        if result == nil, let active = await Self.detectActiveInterface(), active != name {
            ifName = active
            name = active
            lastAt = nil
            result = await Task.detached(priority: .utility) {
                NetSpeedMonitor.bytes64(ifName: active)
            }.value
        }
        guard let (ib, ob, is64) = result else { return }
        let now = Date()
        guard let prev = lastAt else {
            lastIn = ib
            lastOut = ob
            lastAt = now
            lastIs64Bit = is64
            hasSample = true
            return
        }
        let dt = now.timeIntervalSince(prev)
        // 睡眠唤醒或采样间隔异常长、计数器位宽变化时，重置基线避免出现虚假峰值
        if dt > 10.0 || dt < 0.05 || is64 != lastIs64Bit {
            lastIn = ib
            lastOut = ob
            lastAt = now
            lastIs64Bit = is64
            hasSample = true
            return
        }
        let safeDt = max(dt, 0.2)

        func delta(_ cur: UInt64, _ old: UInt64) -> Double? {
            if cur >= old { return Double(cur - old) }
            if !is64 && old <= UInt64(UInt32.max) && cur <= UInt64(UInt32.max) {
                let wrapped = Double(UInt64(UInt32.max) - old) + Double(cur) + 1
                // 超过 2 GB/s 视为接口重置而非正常 32 位回绕
                return wrapped <= 2_000_000_000 * safeDt ? wrapped : nil
            }
            return nil
        }

        let prevIn = lastIn
        let prevOut = lastOut
        lastIn = ib
        lastOut = ob
        lastAt = now
        lastIs64Bit = is64
        hasSample = true

        guard let din = delta(ib, prevIn), let dout = delta(ob, prevOut) else { return }
        downMbps = din * 8 / 1_000_000 / safeDt
        upMbps = dout * 8 / 1_000_000 / safeDt
        totalDownMB += din / 1_048_576
        totalUpMB += dout / 1_048_576
    }

    /// 读取指定接口的累计字节数：优先 64 位 sysctl（IFMIB_IFDATA），失败回退 32 位 getifaddrs
    nonisolated static func bytes64(ifName: String) -> (UInt64, UInt64, Bool)? {
        guard NetValidate.isSafeInterfaceName(ifName) else { return nil }
        let idx = ifName.withCString { if_nametoindex($0) }
        if idx > 0 {
            var mib = ifmibdata()
            var len = MemoryLayout<ifmibdata>.size
            var name: [Int32] = [CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFDATA, Int32(idx), IFDATA_GENERAL]
            let rc = name.withUnsafeMutableBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return -1 }
                return sysctl(base, u_int(buf.count), &mib, &len, nil, 0)
            }
            if rc == 0 && len >= MemoryLayout<ifmibdata>.size {
                let mibName: String = withUnsafeBytes(of: &mib.ifmd_name) { raw in
                    let bytes = raw.prefix { $0 != 0 }
                    return String(decoding: bytes, as: UTF8.self)
                }
                if mibName == ifName {
                    return (mib.ifmd_data.ifi_ibytes, mib.ifmd_data.ifi_obytes, true)
                }
            }
        }
        if let (ib32, ob32) = bytes(ifName: ifName) {
            return (UInt64(ib32), UInt64(ob32), false)
        }
        return nil
    }

    /// 读取指定接口的累计字节数（32 位计数器，作为回退）
    nonisolated static func bytes(ifName: String) -> (UInt32, UInt32)? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return nil }
        defer { freeifaddrs(ifaddr) }
        var p = ifaddr
        while let cur = p {
            let ifa = cur.pointee
            let name = String(cString: ifa.ifa_name)
            if name == ifName, let addr = ifa.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_LINK), let data = ifa.ifa_data {
                let d = data.assumingMemoryBound(to: if_data.self).pointee
                return (d.ifi_ibytes, d.ifi_obytes)
            }
            p = ifa.ifa_next
        }
        return nil
    }

    /// 通过默认路由探测当前活跃出口网卡
    nonisolated static func detectActiveInterface() async -> String? {
        let r = await Shell.run("/sbin/route", ["-n", "get", "default"], timeout: 5)
        for line in r.out.split(separator: "\n") where line.contains("interface:") {
            let iface = line.replacingOccurrences(of: "interface:", with: "").trimmingCharacters(in: .whitespaces)
            if NetValidate.isSafeInterfaceName(iface) {
                return iface
            }
        }
        return nil
    }

    /// 默认路由所在接口（同步兜底，不阻塞启动）
    nonisolated static func defaultInterface() -> String {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return "en0" }
        defer { freeifaddrs(ifaddr) }
        var p = ifaddr
        var best = "en0"
        while let cur = p {
            let ifa = cur.pointee
            let name = String(cString: ifa.ifa_name)
            let flags = Int32(ifa.ifa_flags)
            // 已启用、非回环、有 IPv4 的最前面一个
            if (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0, name.hasPrefix("en") {
                if let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                    best = name
                    break
                }
            }
            p = ifa.ifa_next
        }
        return best
    }
}

// MARK: - 菜单栏

struct MenuBarLabel: View {
    @ObservedObject var speed: NetSpeedMonitor

    private func short(_ v: Double) -> String {
        guard v.isFinite, v >= 0 else { return "0.00" }
        if v >= 100 { return String(format: "%.0f", v) }
        if v >= 10 { return String(format: "%.1f", v) }
        return String(format: "%.2f", v)
    }

    var body: some View {
        // 始终保持数字格式显示，避免低速或空闲时在数字与「网速」汉字之间来回跳变
        HStack(spacing: 4) {
            Image(systemName: speed.downMbps > 8 ? "arrow.down.circle.fill" : "wifi")
            Text(speed.hasSample ? "↓\(short(speed.downMbps)) ↑\(short(speed.upMbps))" : "↓0.00 ↑0.00")
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
        }
    }
}

struct MenuPanel: View {
    @ObservedObject var app: AppModel
    @ObservedObject var speed: NetSpeedMonitor
    @Binding var showMenuBarSpeed: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("实时网速").font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(speed.ifName.isEmpty ? "—" : speed.ifName)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("下载").font(.system(size: 10)).foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text(speed.hasSample ? String(format: speed.downMbps >= 100 ? "%.0f" : "%.2f", speed.downMbps) : "—")
                            .font(.system(size: 19, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                        Text("Mbps").font(.system(size: 9)).foregroundStyle(.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("上传").font(.system(size: 10)).foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text(speed.hasSample ? String(format: speed.upMbps >= 100 ? "%.0f" : "%.2f", speed.upMbps) : "—")
                            .font(.system(size: 19, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                        Text("Mbps").font(.system(size: 9)).foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }

            Text(String(format: "本次会话累计：↓ %.0f MB / ↑ %.0f MB", speed.totalDownMB, speed.totalUpMB))
                .font(.system(size: 10)).foregroundStyle(.tertiary)

            if let last = app.history.first {
                Divider()
                Text("上次测速：\(fmtMbps(last.downMbps)) / \(fmtMbps(last.upMbps)) Mbps")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                Text(last.date.formatted(date: .omitted, time: .standard))
                    .font(.system(size: 9)).foregroundStyle(.tertiary)
            }

            Divider()
            HStack(spacing: 8) {
                Button("打开主窗口") { showMain() }
                Button("立即测速") {
                    app.selection = .speed
                    showMain()
                    Task { await app.startTest() }
                }
                .disabled(app.testing)
            }

            Divider()
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    showMenuBarSpeed = false
                    speed.stop()
                } label: {
                    Label("关闭顶部通知栏显示网速", systemImage: "eye.slash")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                Text("关闭后可在「设置 (⌘,)」或主窗口左下角重新开启")
                    .font(.system(size: 9)).foregroundStyle(.tertiary)
            }
        }
        .padding(12)
        .frame(width: 260)
    }

    private func showMain() {
        NSApp.activate(ignoringOtherApps: true)
        for w in NSApp.windows where w.canBecomeMain {
            w.makeKeyAndOrderFront(nil)
            break
        }
    }
}
