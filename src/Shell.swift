import Foundation
import Darwin

/// 统一输入与地址校验（防参数注入、SSRF、溢出与非法网段）
enum NetValidate {
    static func isDigitsOnly(_ s: String) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
    }

    static func ipv4ToUInt32(_ s: String) -> UInt32? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [UInt32] = []
        octets.reserveCapacity(4)
        for p in parts {
            let ps = String(p)
            guard isDigitsOnly(ps), ps.count <= 3 else { return nil }
            if ps.count > 1 && ps.hasPrefix("0") { return nil }
            guard let v = UInt32(ps), v <= 255 else { return nil }
            octets.append(v)
        }
        return (octets[0] << 24) | (octets[1] << 16) | (octets[2] << 8) | octets[3]
    }

    static func uint32ToIPv4(_ v: UInt32) -> String {
        "\((v >> 24) & 0xff).\((v >> 16) & 0xff).\((v >> 8) & 0xff).\(v & 0xff)"
    }

    static func isValidIPv4(_ s: String) -> Bool {
        ipv4ToUInt32(s) != nil
    }

    static func isValidIPv6(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        let parts = s.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2 && !isSafeInterfaceName(String(parts[1])) { return false }
        var addr = in6_addr()
        return String(parts[0]).withCString { inet_pton(AF_INET6, $0, &addr) == 1 }
    }

    static func isValidIP(_ s: String) -> Bool {
        isValidIPv4(s) || isValidIPv6(s)
    }

    static func isPrivateIPv4(_ s: String) -> Bool {
        guard let ip = ipv4ToUInt32(s) else { return false }
        return (ip & 0xFF00_0000) == 0x0A00_0000      // 10.0.0.0/8
            || (ip & 0xFFF0_0000) == 0xAC10_0000      // 172.16.0.0/12
            || (ip & 0xFFFF_0000) == 0xC0A8_0000      // 192.168.0.0/16
    }

    static func isCGNATIPv4(_ s: String) -> Bool {
        guard let ip = ipv4ToUInt32(s) else { return false }
        return (ip & 0xFFC0_0000) == 0x6440_0000      // 100.64.0.0/10
    }

    static func isPrivateOrCGNATIPv4(_ s: String) -> Bool {
        isPrivateIPv4(s) || isCGNATIPv4(s)
    }

    static func isValidIPv4CIDR(_ s: String, minPrefix: Int = 22, maxPrefix: Int = 30) -> Bool {
        let parts = s.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let ipStr = String(parts[0])
        let prefStr = String(parts[1])
        guard let ip = ipv4ToUInt32(ipStr), isDigitsOnly(prefStr), let prefix = Int(prefStr) else { return false }
        guard prefix >= minPrefix && prefix <= maxPrefix else { return false }
        let firstOctet = (ip >> 24) & 0xff
        // 拒绝 0.0.0.0/8、127.0.0.0/8 及 224.0.0.0+（组播/保留地址）
        if firstOctet == 0 || firstOctet == 127 || firstOctet >= 224 { return false }
        return true
    }

    static func isSafeInterfaceName(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 16 else { return false }
        let scalars = Array(s.unicodeScalars)
        guard let first = scalars.first,
              (first.value >= 65 && first.value <= 90) || (first.value >= 97 && first.value <= 122) else { return false }
        return scalars.allSatisfy { sc in
            (sc.value >= 65 && sc.value <= 90)
                || (sc.value >= 97 && sc.value <= 122)
                || (sc.value >= 48 && sc.value <= 57)
        }
    }

    static func isSafeHTTPURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        guard let host = url.host, !host.isEmpty else { return false }
        return true
    }

    static func isSafeHTTPURLString(_ s: String) -> Bool {
        guard !s.isEmpty, !s.hasPrefix("-"), let u = URL(string: s) else { return false }
        return isSafeHTTPURL(u)
    }

    /// 校验用于 URL 重定向目标的主机是否为回环/链路本地/内网/保留地址（防客户端 SSRF）
    static func isRestrictedRedirectHost(_ rawHost: String) -> Bool {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host.isEmpty || host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") {
            return true
        }
        if let ip = ipv4ToUInt32(host) {
            return (ip & 0xFF00_0000) == 0x0000_0000  // 0.0.0.0/8
                || (ip & 0xFF00_0000) == 0x7F00_0000  // 127.0.0.0/8
                || (ip & 0xFFFF_0000) == 0xA9FE_0000  // 169.254.0.0/16 (含云元数据)
                || (ip & 0xFF00_0000) == 0x0A00_0000  // 10.0.0.0/8
                || (ip & 0xFFF0_0000) == 0xAC10_0000  // 172.16.0.0/12
                || (ip & 0xFFFF_0000) == 0xC0A8_0000  // 192.168.0.0/16
                || (ip & 0xFFC0_0000) == 0x6440_0000  // 100.64.0.0/10
                || (ip >> 24) >= 224                  // 组播/保留
        }
        var addr6 = in6_addr()
        if host.withCString({ inet_pton(AF_INET6, $0, &addr6) == 1 }) {
            let bytes = withUnsafeBytes(of: addr6) { Array($0) }
            if bytes.count == 16 {
                let allZero = bytes.allSatisfy { $0 == 0 }
                let isLoopback = bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
                let isLinkLocal = bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80
                let isULA = (bytes[0] & 0xfe) == 0xfc
                let isMulticast = bytes[0] == 0xff
                let isV4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff
                if allZero || isLoopback || isLinkLocal || isULA || isMulticast { return true }
                if isV4Mapped {
                    let mapped = "\(bytes[12]).\(bytes[13]).\(bytes[14]).\(bytes[15])"
                    return isRestrictedRedirectHost(mapped)
                }
            }
        }
        return false
    }

    static func isSafeFilename(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("..") else { return false }
        let forbidden: Set<Character> = ["/", "\\", "?", "#", "%", "&", ":", ";", "\"", "'", "<", ">", "|"]
        for ch in name {
            if forbidden.contains(ch) || ch.isWhitespace || ch.isNewline { return false }
            if let v = ch.asciiValue, v < 0x20 || v == 0x7f { return false }
        }
        return true
    }
}

struct ShellResult {
    let code: Int32
    let out: String
    let err: String
    var ok: Bool { code == 0 }
    var combined: String { out.isEmpty ? err : (err.isEmpty ? out : out + "\n" + err) }
}

/// 可取消的子进程令牌（先 SIGTERM，宽限 1 秒后 SIGKILL 兜底）
final class ProcessToken: @unchecked Sendable {
    private let lock = NSLock()
    private var proc: Process?
    private var wasCancelled = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return wasCancelled
    }

    func attach(_ p: Process) {
        lock.lock()
        let c = wasCancelled
        if !c { proc = p }
        lock.unlock()
        if c { Self.terminateGracefully(p) }
    }

    func cancel() {
        lock.lock()
        wasCancelled = true
        let p = proc
        lock.unlock()
        if let p { Self.terminateGracefully(p) }
    }

    static func terminateGracefully(_ p: Process, graceSeconds: Double = 1.0) {
        guard p.isRunning else { return }
        let pid = p.processIdentifier
        p.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + graceSeconds) {
            if p.isRunning && pid > 0 {
                kill(pid, SIGKILL)
            }
        }
    }
}

/// 统一的子进程执行器（系统命令优先使用 SIP 受保护目录，最小化环境变量，并发排空管道并限制内存）
enum Shell {
    static let systemDirs = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    static let optionalDirs = ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin", "/opt/local/bin", "/bin", "/usr/sbin", "/sbin"]
    static let systemSearchPath = systemDirs.joined(separator: ":")
    static let searchPath = optionalDirs.joined(separator: ":")

    /// 仅在系统目录定位受信任命令（防 Homebrew / /usr/local/bin 同名文件劫持）
    static func locateSystem(_ name: String) -> String? {
        let fm = FileManager.default
        if name.hasPrefix("/") {
            let std = URL(fileURLWithPath: name).standardizedFileURL.path
            guard systemDirs.contains(where: { std.hasPrefix($0 + "/") }) else { return nil }
            return fm.isExecutableFile(atPath: std) ? std : nil
        }
        guard !name.contains("/"), !name.isEmpty else { return nil }
        for dir in systemDirs {
            let p = "\(dir)/\(name)"
            if fm.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    /// 定位可执行文件：系统目录优先，其次可选第三方目录（供 speedtest 等可选依赖使用）
    static func locate(_ name: String) -> String? {
        let fm = FileManager.default
        if name.hasPrefix("/") { return fm.isExecutableFile(atPath: name) ? name : nil }
        guard !name.contains("/"), !name.isEmpty else { return nil }
        for dir in optionalDirs {
            let p = "\(dir)/\(name)"
            if fm.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    private static func sanitizedEnv(forSystem: Bool) -> [String: String] {
        var env: [String: String] = [
            "PATH": forSystem ? systemSearchPath : searchPath,
            "LC_ALL": "C",
            "LANG": "C",
        ]
        if let tmp = ProcessInfo.processInfo.environment["TMPDIR"], !tmp.isEmpty {
            env["TMPDIR"] = tmp
        }
        return env
    }

    private static func isSystemPath(_ path: String) -> Bool {
        let std = URL(fileURLWithPath: path).standardizedFileURL.path
        return systemDirs.contains(where: { std.hasPrefix($0 + "/") })
    }

    static func run(_ launchPath: String, _ args: [String],
                    timeout: TimeInterval = 60, stdin: String? = nil,
                    token: ProcessToken? = nil,
                    maxBytes: Int = 4 * 1024 * 1024) async -> ShellResult {
        await withCheckedContinuation { (cont: CheckedContinuation<ShellResult, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let path = locate(launchPath) ?? launchPath
                guard FileManager.default.isExecutableFile(atPath: path) else {
                    cont.resume(returning: ShellResult(code: 127, out: "", err: "找不到可执行文件: \(launchPath)"))
                    return
                }
                let p = Process()
                p.executableURL = URL(fileURLWithPath: path)
                p.arguments = args
                p.environment = sanitizedEnv(forSystem: isSystemPath(path))
                let op = Pipe(), ep = Pipe()
                p.standardOutput = op
                p.standardError = ep
                let ip = Pipe()
                if stdin != nil { p.standardInput = ip }

                let drainGroup = DispatchGroup()
                let outDrain = PipeDrain(handle: op.fileHandleForReading, maxBytes: maxBytes, group: drainGroup)
                let errDrain = PipeDrain(handle: ep.fileHandleForReading, maxBytes: min(maxBytes, 512 * 1024), group: drainGroup)
                outDrain.start()
                errDrain.start()

                do {
                    try p.run()
                } catch {
                    outDrain.cancel()
                    errDrain.cancel()
                    cont.resume(returning: ShellResult(code: -1, out: "", err: "启动失败: \(error.localizedDescription)"))
                    return
                }
                token?.attach(p)
                if let s = stdin, let d = s.data(using: .utf8) {
                    try? ip.fileHandleForWriting.write(contentsOf: d)
                    try? ip.fileHandleForWriting.close()
                }
                let watchdog = DispatchWorkItem {
                    ProcessToken.terminateGracefully(p)
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)
                p.waitUntilExit()
                watchdog.cancel()
                // 等待管道异步排空 EOF（最多 1 秒），避免孙进程持有 fd 时永久挂起
                _ = drainGroup.wait(timeout: .now() + 1.0)
                outDrain.stop()
                errDrain.stop()
                cont.resume(returning: ShellResult(code: p.terminationStatus,
                                                   out: outDrain.string,
                                                   err: errDrain.string))
            }
        }
    }

    /// 运行一段时间后强制终止并返回已采集的输出（用于 dns-sd 这类不会自行退出的命令）
    /// 注意：FileHandle.availableData 会阻塞等待数据，必须用 readabilityHandler 异步收集，
    /// 否则 seconds 超时永远不生效（曾导致局域网扫描永久挂起）。
    static func runAndStop(_ launchPath: String, _ args: [String], seconds: Double,
                           maxBytes: Int = 1024 * 1024) async -> String {
        await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let path = locate(launchPath) ?? launchPath
                guard FileManager.default.isExecutableFile(atPath: path) else {
                    cont.resume(returning: ""); return
                }
                let p = Process()
                p.executableURL = URL(fileURLWithPath: path)
                p.arguments = args
                p.environment = sanitizedEnv(forSystem: isSystemPath(path))
                let op = Pipe()
                p.standardOutput = op
                p.standardError = Pipe()

                let drainGroup = DispatchGroup()
                let outDrain = PipeDrain(handle: op.fileHandleForReading, maxBytes: maxBytes, group: drainGroup)
                outDrain.start()
                do {
                    try p.run()
                } catch {
                    outDrain.cancel()
                    cont.resume(returning: ""); return
                }

                // 等待指定时长（或进程自行退出）
                let deadline = Date().addingTimeInterval(seconds)
                while Date() < deadline && p.isRunning {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                if p.isRunning {
                    ProcessToken.terminateGracefully(p, graceSeconds: 0.5)
                }
                p.waitUntilExit()
                _ = drainGroup.wait(timeout: .now() + 0.5)
                outDrain.stop()
                cont.resume(returning: outDrain.string)
            }
        }
    }
}

/// 线程安全的定长管道排空器：
/// 将 EOF 状态、NSLock 和定长字节缓冲封装在类内，既符合 Swift 6 并发安全，
/// 又避免父进程顺序读取 stdout/stderr 导致的死锁以及异常输出导致的内存暴涨。
private final class PipeDrain: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private let maxBytes: Int
    private let group: DispatchGroup
    private var data = Data()
    private var finished = false

    init(handle: FileHandle, maxBytes: Int, group: DispatchGroup) {
        self.handle = handle
        self.maxBytes = max(1024, maxBytes)
        self.group = group
    }

    func start() {
        group.enter()
        handle.readabilityHandler = { [weak self] h in
            guard let self else { h.readabilityHandler = nil; return }
            let chunk = h.availableData
            if chunk.isEmpty {
                h.readabilityHandler = nil
                self.markFinished()
                return
            }
            self.append(chunk)
        }
    }

    func stop() {
        handle.readabilityHandler = nil
        markFinished()
    }

    func cancel() {
        stop()
    }

    private func append(_ chunk: Data) {
        lock.lock()
        let remaining = maxBytes - data.count
        if remaining > 0 {
            data.append(chunk.prefix(remaining))
        }
        lock.unlock()
    }

    private func markFinished() {
        lock.lock()
        let shouldLeave = !finished
        finished = true
        lock.unlock()
        if shouldLeave { group.leave() }
    }

    var string: String {
        lock.lock(); defer { lock.unlock() }
        return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
    }
}
