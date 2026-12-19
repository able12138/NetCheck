import Foundation
import Darwin

/// NAT 类型（兼容 RFC 3489 经典分类与 RFC 5780 映射/过滤行为描述）
enum NATType: String, Sendable {
    case notTested = "未检测"
    case openInternet = "无 NAT（公网直连）"
    case symmetricFirewall = "公网直连（对称 UDP 防火墙）"
    case fullCone = "NAT1 · 完全锥型（Full Cone）"
    case restrictedCone = "NAT2 · 受限锥型（Restricted Cone）"
    case portRestrictedCone = "NAT3 · 端口受限锥型（Port-Restricted Cone）"
    case symmetric = "NAT4 · 对称型（Symmetric）"
    case coneUnknown = "锥型 NAT（NAT1–3，待细分）"
    case udpBlocked = "UDP 受阻 / 无响应"
    case unknown = "已检测到 NAT（无法细分）"

    var shortHint: String {
        switch self {
        case .notTested:
            return "点击「开始检测 NAT」，基于 STUN（UDP）协议探测公网映射与过滤行为。"
        case .openInternet:
            return "本机直接拥有公网 IPv4，P2P、联机游戏与远程访问直连最佳（注意防火墙规则）。"
        case .symmetricFirewall:
            return "本机 IP 与公网一致，但防火墙仅放行已通信对端的回复，需按需配置入站规则。"
        case .fullCone:
            return "P2P 打洞成功率极高，主机联机、BT/PT、远程桌面与 NAS 直连体验最佳。"
        case .restrictedCone:
            return "P2P 打洞较友好，大多数联机游戏与语音通话可正常直连。"
        case .portRestrictedCone:
            return "家用宽带最常见类型，常规联机与 P2P 基本可用；双向同时为 NAT3/4 时偶有打洞失败。"
        case .symmetric:
            return "最严格的 NAT 类型，P2P 打洞困难，联机游戏易高延迟/匹配失败，远程访问通常需中继或 IPv6。"
        case .coneUnknown:
            return "已确认映射与目标无关（排除对称型 NAT4），当前可达 STUN 服务器未支持过滤测试以细分 NAT1/2/3。"
        case .udpBlocked:
            return "所有 STUN UDP 探测均无回应，可能被网络防火墙屏蔽 UDP，或当前代理/校园网限制出站 UDP。"
        case .unknown:
            return "已检测到地址转换，但仅收到单个服务器回应，请稍后重试或切换网络环境再测。"
        }
    }

    var severityColorName: String {
        switch self {
        case .openInternet, .fullCone: return "green"
        case .symmetricFirewall, .restrictedCone, .coneUnknown: return "blue"
        case .portRestrictedCone: return "yellow"
        case .symmetric, .unknown: return "orange"
        case .udpBlocked: return "red"
        case .notTested: return "secondary"
        }
    }
}

struct NATResult: Sendable {
    var type: NATType = .notTested
    var localIP: String = ""
    var localPort: UInt16 = 0
    var mappedIP: String = ""
    var mappedPort: UInt16 = 0
    var secondaryMappedIP: String = ""
    var secondaryMappedPort: UInt16 = 0
    var mappingBehavior: String = ""
    var filteringBehavior: String = ""
    var primaryServer: String = ""
    var secondaryServer: String = ""
    var isCGNAT: Bool = false
    var multiNATNote: String = ""
    var steps: [String] = []
    var checkedAt: Date? = nil
}

/// 纯 Swift STUN（RFC 3489 / 5389 / 5780）NAT 类型检测器（零第三方依赖）
enum NATDetector {

    private struct STUNServer {
        let host: String
        let port: UInt16
        let label: String
    }

    private struct Endpoint: Sendable, Equatable {
        let ip: String
        let port: UInt16
        var text: String { "\(ip):\(port)" }
    }

    private struct STUNReply: Sendable {
        let mapped: Endpoint?
        let other: Endpoint?
        let source: Endpoint
    }

    private struct ResolvedServer {
        let server: STUNServer
        let ip: String
    }

    // 国内可达节点优先，海外节点兜底（用于交叉验证映射一致性与过滤行为）
    private static let candidates: [STUNServer] = [
        STUNServer(host: "stun.miwifi.com", port: 3478, label: "小米 STUN"),
        STUNServer(host: "stun.chat.bilibili.com", port: 3478, label: "B站 STUN"),
        STUNServer(host: "stun.qq.com", port: 3478, label: "腾讯 STUN"),
        STUNServer(host: "stun.syncthing.net", port: 3478, label: "Syncthing STUN"),
        STUNServer(host: "stun.l.google.com", port: 19302, label: "Google STUN"),
    ]

    private static let magicCookie: UInt32 = 0x2112_A442
    private static let bindingRequestType: UInt16 = 0x0001
    private static let bindingSuccessType: UInt16 = 0x0101
    private static let attrMappedAddress: UInt16 = 0x0001
    private static let attrChangeRequest: UInt16 = 0x0003
    private static let attrChangedAddress: UInt16 = 0x0005
    private static let attrXorMappedAddress: UInt16 = 0x0020
    private static let attrOtherAddress: UInt16 = 0x802C

    static func detect(defaultGateway: String = "",
                       progress: (@Sendable (String) -> Void)? = nil) async -> NATResult {
        var result = await Task.detached(priority: .userInitiated) {
            detectSync(progress: progress)
        }.value
        if result.isCGNAT || (!result.mappedIP.isEmpty && result.localIP != result.mappedIP
                              && result.type != .openInternet && result.type != .symmetricFirewall) {
            await appendMultiNATCheck(result: &result, defaultGateway: defaultGateway, progress: progress)
        }
        return result
    }

    private static func detectSync(progress: (@Sendable (String) -> Void)?) -> NATResult {
        var result = NATResult(checkedAt: Date())
        progress?("解析 STUN 服务器地址…")

        var resolved: [ResolvedServer] = []
        for s in candidates {
            if let ip = resolveIPv4(host: s.host, port: s.port) {
                resolved.append(ResolvedServer(server: s, ip: ip))
            }
        }
        guard !resolved.isEmpty else {
            result.type = .udpBlocked
            result.steps.append("所有 STUN 域名均解析失败，请检查 DNS 与网络连接。")
            return result
        }

        // 创建单个未 connect 的 UDP 套接字，保证所有探测共用同一源端口且可接收异 IP/异端口回复
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            result.type = .udpBlocked
            result.steps.append("无法创建 UDP 套接字。")
            return result
        }
        defer { close(fd) }

        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = 0
        bindAddr.sin_addr.s_addr = 0
        let bound = withUnsafePointer(to: &bindAddr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            result.type = .udpBlocked
            result.steps.append("无法绑定本地 UDP 端口。")
            return result
        }
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        result.localPort = socketLocalPort(fd: fd)

        // Test I：寻找第一个可响应的主 STUN 服务器
        var primary: ResolvedServer?
        var primaryReply: STUNReply?
        var primaryMapped: Endpoint?
        var primaryIndex = -1

        for (idx, srv) in resolved.enumerated() {
            progress?("探测 STUN 节点：\(srv.server.label)…")
            if let rep = sendAndReceive(fd: fd, toIP: srv.ip, toPort: srv.server.port,
                                        changeIP: false, changePort: false,
                                        timeoutMs: 1400, attempts: 2),
               let m = rep.mapped, NetValidate.isValidIPv4(m.ip) {
                primary = srv
                primaryReply = rep
                primaryMapped = m
                primaryIndex = idx
                result.steps.append("Test I（\(srv.server.label) \(srv.ip):\(srv.server.port)）：映射 \(m.text)"
                    + (rep.other != nil ? "，备用地址 \(rep.other!.text)" : "，未返回备用地址"))
                break
            } else {
                result.steps.append("Test I（\(srv.server.label)）：无响应")
            }
        }

        guard let pri = primary, let rep1 = primaryReply, let m1 = primaryMapped else {
            result.type = .udpBlocked
            return result
        }

        result.primaryServer = "\(pri.server.label)（\(pri.server.host):\(pri.server.port)）"
        result.mappedIP = m1.ip
        result.mappedPort = m1.port
        result.isCGNAT = NetValidate.isCGNATIPv4(m1.ip)
        if let localIP = discoverLocalIP(toIP: pri.ip, toPort: pri.server.port) {
            result.localIP = localIP
        }

        let other: Endpoint? = {
            guard let o = rep1.other, NetValidate.isValidIPv4(o.ip), o.port > 0 else { return nil }
            guard o.ip != pri.ip && o.port != pri.server.port else { return nil }
            return o
        }()

        // 情况 A：本机 IP == 公网映射 IP（未经过 NAT）
        if !result.localIP.isEmpty && m1.ip == result.localIP {
            result.mappingBehavior = "无地址转换"
            if other != nil {
                progress?("执行防火墙入站探测（Test II）…")
                if let r2 = sendAndReceive(fd: fd, toIP: pri.ip, toPort: pri.server.port,
                                           changeIP: true, changePort: true,
                                           timeoutMs: 1200, attempts: 2),
                   r2.source.ip != pri.ip {
                    result.type = .openInternet
                    result.filteringBehavior = "允许任意外部地址入站"
                    result.steps.append("Test II（换 IP+端口）：收到来自 \(r2.source.text) 的回复 → Open Internet")
                } else {
                    result.type = .symmetricFirewall
                    result.filteringBehavior = "仅放行已通信对端回复"
                    result.steps.append("Test II（换 IP+端口）：无响应 → 对称 UDP 防火墙")
                }
            } else {
                result.type = .openInternet
                result.filteringBehavior = "未测试（服务端无备用地址）"
            }
            return result
        }

        // 情况 B：存在 NAT
        // 严格遵循 RFC 3489/5780 顺序：Test II 必须在向备用 IP 主动发包之前执行，以免提前打洞影响 NAT1 判断
        var didRunChangeBoth = false
        if other != nil {
            didRunChangeBoth = true
            progress?("执行 Test II（完全锥型检测）…")
            if let r2 = sendAndReceive(fd: fd, toIP: pri.ip, toPort: pri.server.port,
                                       changeIP: true, changePort: true,
                                       timeoutMs: 1200, attempts: 2),
               r2.source.ip != pri.ip {
                result.type = .fullCone
                result.mappingBehavior = "端点无关（EIM）"
                result.filteringBehavior = "端点无关（EIF，允许任意外部入站）"
                result.steps.append("Test II（换 IP+端口）：收到来自 \(r2.source.text) 的回复 → NAT1 完全锥型")
                return result
            } else {
                result.steps.append("Test II（换 IP+端口）：无响应")
            }
        }

        // Test I-b（映射行为测试）：同一本地 UDP 端口访问第二个独立目标 IP
        progress?("执行映射一致性检测（对称型 NAT 判定）…")
        var secondMapped: Endpoint?
        if let o = other {
            if let rAlt = sendAndReceive(fd: fd, toIP: o.ip, toPort: o.port,
                                         changeIP: false, changePort: false,
                                         timeoutMs: 1300, attempts: 2),
               let m2 = rAlt.mapped, NetValidate.isValidIPv4(m2.ip) {
                secondMapped = m2
                result.secondaryServer = "备用地址（\(o.text)）"
                result.steps.append("映射测试（\(o.text)）：映射 \(m2.text)")
            } else {
                result.steps.append("映射测试（\(o.text)）：无响应")
            }
        }
        if secondMapped == nil {
            for (idx, srv) in resolved.enumerated() where idx != primaryIndex && srv.ip != pri.ip {
                if let rAlt = sendAndReceive(fd: fd, toIP: srv.ip, toPort: srv.server.port,
                                             changeIP: false, changePort: false,
                                             timeoutMs: 1300, attempts: 2),
                   let m2 = rAlt.mapped, NetValidate.isValidIPv4(m2.ip) {
                    secondMapped = m2
                    result.secondaryServer = "\(srv.server.label)（\(srv.server.host):\(srv.server.port)）"
                    result.steps.append("映射测试（\(srv.server.label) \(srv.ip):\(srv.server.port)）：映射 \(m2.text)")
                    break
                } else {
                    result.steps.append("映射测试（\(srv.server.label)）：无响应")
                }
            }
        }

        guard let m2 = secondMapped else {
            result.type = .unknown
            result.mappingBehavior = "未知（仅单节点响应）"
            result.filteringBehavior = "未知"
            return result
        }

        result.secondaryMappedIP = m2.ip
        result.secondaryMappedPort = m2.port

        if m2.ip != m1.ip || m2.port != m1.port {
            result.type = .symmetric
            result.mappingBehavior = "地址/端口相关（APDM，不同目标分配不同映射）"
            result.filteringBehavior = "受限（对称型）"
            result.steps.append("对比：\(m1.text) ≠ \(m2.text) → NAT4 对称型")
            return result
        }

        result.mappingBehavior = "端点无关（EIM，\(m1.text) 一致）"

        // Test III（过滤行为测试）：仅在主服务器支持 OTHER-ADDRESS / CHANGE-REQUEST 时才细分 NAT2 / NAT3
        if didRunChangeBoth {
            progress?("执行 Test III（受限锥型 / 端口受限锥型检测）…")
            if let r3 = sendAndReceive(fd: fd, toIP: pri.ip, toPort: pri.server.port,
                                       changeIP: false, changePort: true,
                                       timeoutMs: 1200, attempts: 2),
               r3.source.ip == pri.ip && r3.source.port != pri.server.port {
                result.type = .restrictedCone
                result.filteringBehavior = "地址相关（ADF，仅允许已通信 IP 入站）"
                result.steps.append("Test III（仅换端口）：收到来自 \(r3.source.text) 的回复 → NAT2 受限锥型")
            } else {
                result.type = .portRestrictedCone
                result.filteringBehavior = "地址与端口相关（APDF，仅允许已通信 IP+端口入站）"
                result.steps.append("Test III（仅换端口）：无响应 → NAT3 端口受限锥型")
            }
        } else {
            result.type = .coneUnknown
            result.filteringBehavior = "未细分（可达 STUN 节点未提供备用地址）"
            result.steps.append("已排除对称型 NAT4；当前可达节点未返回 OTHER-ADDRESS/CHANGED-ADDRESS，未执行过滤测试。")
        }

        return result
    }

    /// 轻量级多层 NAT / CGNAT 线索检查（复用 Shell.run 并发排空与超时兜底，仅探测前 3 跳）
    private static func appendMultiNATCheck(result: inout NATResult,
                                            defaultGateway: String,
                                            progress: (@Sendable (String) -> Void)?) async {
        if result.isCGNAT {
            result.multiNATNote = "STUN 映射地址位于运营商 CGNAT 段（100.64.0.0/10），当前无独立公网 IPv4。"
            return
        }
        guard NetValidate.isPrivateIPv4(defaultGateway),
              let traceroute = Shell.locateSystem("traceroute") else { return }
        progress?("检查前 3 跳路由（多层 NAT / CGNAT 线索）…")
        let r = await Shell.run(traceroute, ["-n", "-m", "3", "-q", "1", "-w", "1", "--", "223.5.5.5"],
                                timeout: 5.0, maxBytes: 16 * 1024)
        let text = r.out
        var hops: [(Int, String)] = []
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2, let hopNo = Int(parts[0]) else { continue }
            let ip = String(parts[1])
            if NetValidate.isValidIPv4(ip) {
                hops.append((hopNo, ip))
            }
        }
        guard let hop1 = hops.first(where: { $0.0 == 1 })?.1,
              let hop2 = hops.first(where: { $0.0 == 2 })?.1 else { return }
        if NetValidate.isCGNATIPv4(hop2) {
            result.multiNATNote = "第 2 跳为 \(hop2)（运营商 CGNAT 段），疑似处于运营商大内网（无公网 IPv4）。"
        } else if NetValidate.isPrivateIPv4(hop1) && NetValidate.isPrivateIPv4(hop2) && hop1 != hop2 {
            result.multiNATNote = "前两跳均为内网地址（\(hop1) → \(hop2)），疑似存在双层/多层 NAT（光猫路由 + 路由器）。"
        }
    }

    // MARK: - 网络与 STUN 编解码

    private static func resolveIPv4(host: String, port: UInt16) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP
        var res: UnsafeMutablePointer<addrinfo>?
        let portStr = String(port)
        let status = host.withCString { h in
            portStr.withCString { p in
                getaddrinfo(h, p, &hints, &res)
            }
        }
        guard status == 0, let first = res else { return nil }
        defer { freeaddrinfo(first) }
        var cur: UnsafeMutablePointer<addrinfo>? = first
        while let info = cur {
            if info.pointee.ai_family == AF_INET, let sa = info.pointee.ai_addr {
                let ip = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sinPtr -> String? in
                    var addr = sinPtr.pointee.sin_addr
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    guard inet_ntop(AF_INET, &addr, &buf, socklen_t(buf.count)) != nil else { return nil }
                    return String(cString: buf)
                }
                if let ip, NetValidate.isValidIPv4(ip) { return ip }
            }
            cur = info.pointee.ai_next
        }
        return nil
    }

    private static func discoverLocalIP(toIP: String, toPort: UInt16) -> String? {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = toPort.bigEndian
        guard toIP.withCString({ inet_pton(AF_INET, $0, &remote.sin_addr) == 1 }) else { return nil }
        let rc = withUnsafePointer(to: &remote) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { return nil }
        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let grc = withUnsafeMutablePointer(to: &local) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len)
            }
        }
        guard grc == 0 else { return nil }
        var addr = local.sin_addr
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addr, &buf, socklen_t(buf.count)) != nil else { return nil }
        return String(cString: buf)
    }

    private static func socketLocalPort(fd: Int32) -> UInt16 {
        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let grc = withUnsafeMutablePointer(to: &local) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len)
            }
        }
        guard grc == 0 else { return 0 }
        return UInt16(bigEndian: local.sin_port)
    }

    private static func sendAndReceive(fd: Int32, toIP: String, toPort: UInt16,
                                       changeIP: Bool, changePort: Bool,
                                       timeoutMs: Int, attempts: Int) -> STUNReply? {
        var txID = [UInt8](repeating: 0, count: 12)
        arc4random_buf(&txID, 12)
        let packet = buildBindingRequest(txID: txID, changeIP: changeIP, changePort: changePort)

        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = toPort.bigEndian
        guard toIP.withCString({ inet_pton(AF_INET, $0, &remote.sin_addr) == 1 }) else { return nil }

        for _ in 0 ..< max(1, attempts) {
            let sent = packet.withUnsafeBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return withUnsafePointer(to: &remote) { p in
                    p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        sendto(fd, base, rawBuf.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            guard sent == packet.count else { continue }
            if let reply = receiveBindingResponse(fd: fd, expectedTxID: txID, timeoutMs: timeoutMs) {
                return reply
            }
        }
        return nil
    }

    private static func buildBindingRequest(txID: [UInt8], changeIP: Bool, changePort: Bool) -> [UInt8] {
        let hasChange = changeIP || changePort
        let attrLen: UInt16 = hasChange ? 8 : 0
        var buf: [UInt8] = []
        buf.reserveCapacity(20 + Int(attrLen))
        // Header: Type (2) + Length (2) + Magic Cookie (4) + Transaction ID (12)
        appendU16BE(&buf, bindingRequestType)
        appendU16BE(&buf, attrLen)
        appendU32BE(&buf, magicCookie)
        buf.append(contentsOf: txID)
        if hasChange {
            var flags: UInt32 = 0
            if changeIP { flags |= 0x04 }
            if changePort { flags |= 0x02 }
            appendU16BE(&buf, attrChangeRequest)
            appendU16BE(&buf, 4)
            appendU32BE(&buf, flags)
        }
        return buf
    }

    private static func receiveBindingResponse(fd: Int32, expectedTxID: [UInt8], timeoutMs: Int) -> STUNReply? {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        var recvBuf = [UInt8](repeating: 0, count: 1500)

        while true {
            let remainingMs = Int32(deadline.timeIntervalSinceNow * 1000.0)
            if remainingMs <= 0 { return nil }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pr = poll(&pfd, 1, remainingMs)
            if pr < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if pr == 0 { return nil }

            var from = sockaddr_in()
            var fromLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = recvBuf.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return withUnsafeMutablePointer(to: &from) { p in
                    p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        recvfrom(fd, base, rawBuf.count, 0, sa, &fromLen)
                    }
                }
            }
            if n <= 0 {
                if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) { continue }
                return nil
            }
            guard n >= 20 else { continue }
            var addr = from.sin_addr
            var ipBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &addr, &ipBuf, socklen_t(ipBuf.count)) != nil else { continue }
            let srcIP = String(cString: ipBuf)
            let srcPort = UInt16(bigEndian: from.sin_port)
            if let reply = parseBindingResponse(Array(recvBuf[0..<n]),
                                                expectedTxID: expectedTxID,
                                                source: Endpoint(ip: srcIP, port: srcPort)) {
                return reply
            }
        }
    }

    private static func parseBindingResponse(_ data: [UInt8],
                                             expectedTxID: [UInt8],
                                             source: Endpoint) -> STUNReply? {
        guard data.count >= 20 else { return nil }
        let msgType = readU16BE(data, at: 0)
        let msgLen = Int(readU16BE(data, at: 2))
        let cookie = readU32BE(data, at: 4)
        guard msgType == bindingSuccessType, cookie == magicCookie else { return nil }
        guard Array(data[8..<20]) == expectedTxID else { return nil }
        guard 20 + msgLen <= data.count else { return nil }

        var xorMapped: Endpoint?
        var mapped: Endpoint?
        var otherAddr: Endpoint?
        var changedAddr: Endpoint?

        var offset = 20
        let end = 20 + msgLen
        while offset + 4 <= end {
            let attrType = readU16BE(data, at: offset)
            let attrLen = Int(readU16BE(data, at: offset + 2))
            let valStart = offset + 4
            guard valStart + attrLen <= end else { break }
            let payload = Array(data[valStart..<(valStart + attrLen)])
            switch attrType {
            case attrXorMappedAddress:
                xorMapped = parseAddressAttr(payload, xorCookie: true)
            case attrMappedAddress:
                mapped = parseAddressAttr(payload, xorCookie: false)
            case attrOtherAddress:
                otherAddr = parseAddressAttr(payload, xorCookie: false)
            case attrChangedAddress:
                changedAddr = parseAddressAttr(payload, xorCookie: false)
            default:
                break
            }
            let padded = (attrLen + 3) & ~3
            offset = valStart + padded
        }
        return STUNReply(mapped: xorMapped ?? mapped, other: otherAddr ?? changedAddr, source: source)
    }

    private static func parseAddressAttr(_ payload: [UInt8], xorCookie: Bool) -> Endpoint? {
        guard payload.count >= 8 else { return nil }
        let family = payload[1]
        guard family == 0x01 else { return nil }   // IPv4
        let rawPort = readU16BE(payload, at: 2)
        let port = xorCookie ? (rawPort ^ UInt16(magicCookie >> 16)) : rawPort
        let cookieBytes: [UInt8] = [0x21, 0x12, 0xA4, 0x42]
        let b0 = xorCookie ? (payload[4] ^ cookieBytes[0]) : payload[4]
        let b1 = xorCookie ? (payload[5] ^ cookieBytes[1]) : payload[5]
        let b2 = xorCookie ? (payload[6] ^ cookieBytes[2]) : payload[6]
        let b3 = xorCookie ? (payload[7] ^ cookieBytes[3]) : payload[7]
        return Endpoint(ip: "\(b0).\(b1).\(b2).\(b3)", port: port)
    }

    private static func appendU16BE(_ out: inout [UInt8], _ v: UInt16) {
        out.append(UInt8((v >> 8) & 0xff))
        out.append(UInt8(v & 0xff))
    }

    private static func appendU32BE(_ out: inout [UInt8], _ v: UInt32) {
        out.append(UInt8((v >> 24) & 0xff))
        out.append(UInt8((v >> 16) & 0xff))
        out.append(UInt8((v >> 8) & 0xff))
        out.append(UInt8(v & 0xff))
    }

    private static func readU16BE(_ d: [UInt8], at i: Int) -> UInt16 {
        (UInt16(d[i]) << 8) | UInt16(d[i + 1])
    }

    private static func readU32BE(_ d: [UInt8], at i: Int) -> UInt32 {
        (UInt32(d[i]) << 24) | (UInt32(d[i + 1]) << 16) | (UInt32(d[i + 2]) << 8) | UInt32(d[i + 3])
    }
}
