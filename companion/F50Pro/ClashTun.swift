import Foundation
import Darwin
import SystemConfiguration
import os

struct NetworkRouteState: Equatable, Sendable {
    let router: String
    let primaryInterface: String
    let primaryService: String
    let dnsServers: [String]
    let isEthernet: Bool
    let expectedRouter: String

    init(router: String, primaryInterface: String, primaryService: String, dnsServers: [String], isEthernet: Bool = true, expectedRouter: String? = nil) {
        self.router = router
        self.primaryInterface = primaryInterface
        self.primaryService = primaryService
        self.dnsServers = dnsServers
        self.isEthernet = isEthernet
        self.expectedRouter = expectedRouter ?? (F50Trust.resolvedHost() ?? "")
    }

    var isF50Primary: Bool {
        isEthernet && !expectedRouter.isEmpty && router == expectedRouter && primaryInterface.hasPrefix("en")
    }

    var isDnsBypassed: Bool {
        if dnsServers.isEmpty { return true }
        let v4Prefix = F50Trust.subnetPrefix(for: expectedRouter)
        return dnsServers.allSatisfy { raw in
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let matchesLan = v4Prefix != nil && s.hasPrefix(v4Prefix!)
            let matchesUla = s.range(of: "^f[cd][0-9a-f]{2}:", options: .regularExpression) != nil
            return matchesLan || s.hasPrefix("fe80:") || matchesUla
        }
    }

    static func current() -> NetworkRouteState {
        var router = ""
        var iface = ""
        var service = ""
        if let v4 = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any] {
            router = v4["Router"] as? String ?? ""
            iface = v4["PrimaryInterface"] as? String ?? ""
            service = v4["PrimaryService"] as? String ?? ""
        }
        var servers: [String] = []
        if let dns = SCDynamicStoreCopyValue(nil, "State:/Network/Global/DNS" as CFString) as? [String: Any],
           let list = dns["ServerAddresses"] as? [String] {
            servers = list
        }
        let setup = service.isEmpty ? nil : (SCDynamicStoreCopyValue(nil, "Setup:/Network/Service/\(service)/Interface" as CFString) as? [String: Any])
        let ethernet = !service.isEmpty
            && (setup?["Type"] as? String == "Ethernet")
            && (setup?["DeviceName"] as? String == iface)
            && if_nametoindex(iface) != 0
        return NetworkRouteState(router: router, primaryInterface: iface, primaryService: service, dnsServers: servers, isEthernet: ethernet, expectedRouter: F50Trust.resolvedHost() ?? "")
    }
}

struct UnixHTTPResponse: Sendable {
    let statusCode: Int
    let body: Data
    var jsonObject: Any? {
        guard !body.isEmpty else { return nil }
        return try? JSONSerialization.jsonObject(with: body)
    }
}

enum MihomoSocketError: Error {
    case invalidPath
    case socketFailed
    case connectFailed(Int32)
    case ioFailed
    case badResponse
}

final class MihomoUnixClient: Sendable {
    let socketPath: String
    init(socketPath: String) { self.socketPath = socketPath }

    static func defaultCandidates() -> [String] {
        let uid = getuid()
        let serviceSock = URL(fileURLWithPath: "/var/run/clash-verge-service")
            .appendingPathComponent("users")
            .appendingPathComponent("\(uid)")
            .appendingPathComponent("verge-mihomo.sock")
            .path
        let tempSock = (NSTemporaryDirectory() as NSString).appendingPathComponent("verge-mihomo.sock")
        return [serviceSock, tempSock]
    }

    static func isValidSocket(_ path: String) -> Bool {
        let addr = sockaddr_un()
        guard path.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else { return false }
        guard (st.st_mode & S_IFMT) == S_IFSOCK else { return false }
        return st.st_uid == getuid() || st.st_uid == 0
    }

    static func discover(candidates: [String] = defaultCandidates()) -> MihomoUnixClient? {
        for path in candidates where isValidSocket(path) {
            return MihomoUnixClient(socketPath: path)
        }
        return nil
    }

    func request(method: String, path: String, jsonBody: [String: Any]? = nil, timeoutSeconds: Int = 3) throws -> UnixHTTPResponse {
        var addr = sockaddr_un()
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < maxLen, Self.isValidSocket(socketPath) else {
            throw MihomoSocketError.invalidPath
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw MihomoSocketError.socketFailed }
        defer { Darwin.close(fd) }

        var one: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen) { dst in
                for i in 0..<bytes.count { dst[i] = bytes[i] }
                dst[bytes.count] = 0
            }
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, len)
            }
        }
        guard rc == 0 else { throw MihomoSocketError.connectFailed(errno) }

        let bodyData: Data
        if let jsonBody {
            bodyData = try JSONSerialization.data(withJSONObject: jsonBody)
        } else {
            bodyData = Data()
        }
        var header = "\(method) \(path) HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n"
        if !bodyData.isEmpty {
            header += "Content-Type: application/json\r\nContent-Length: \(bodyData.count)\r\n"
        }
        header += "\r\n"
        var outbound = Data(header.utf8)
        outbound.append(bodyData)

        let wrote = outbound.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
        guard wrote else { throw MihomoSocketError.ioFailed }

        var response = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        while response.count < 2_097_152 {
            let n = Darwin.read(fd, &buf, buf.count)
            if n < 0 { throw MihomoSocketError.ioFailed }
            if n == 0 { break }
            response.append(contentsOf: buf[0..<n])
        }
        guard let split = response.range(of: Data("\r\n\r\n".utf8)),
              let headStr = String(data: response[..<split.lowerBound], encoding: .ascii),
              let firstLine = headStr.components(separatedBy: "\r\n").first else {
            throw MihomoSocketError.badResponse
        }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2, let code = Int(parts[1]) else {
            throw MihomoSocketError.badResponse
        }
        return UnixHTTPResponse(statusCode: code, body: Data(response[split.upperBound...]))
    }
}

enum ClashHealOutcome: Equatable, Sendable {
    case healthy
    case healed(dnsFixed: Bool, verified: Bool)
    case skipped(String)
}

actor ClashTunHealer {
    private static let logger = Logger(subsystem: "org.f50pro.Companion", category: "ClashTun")
    static let defaultPlaceholderDNS = "114.114.114.114\n223.5.5.5\n1.1.1.1"
    static let defaultSetDnsScript = "/Applications/Clash Verge.app/Contents/Resources/resources/set_dns.sh"
    static let defaultClashAppDir = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/io.github.clash-verge-rev.clash-verge-rev")

    typealias RouteProvider = @Sendable () -> NetworkRouteState
    typealias SocketProvider = @Sendable () -> MihomoUnixClient?
    typealias ConnectivityProbe = @Sendable () async -> Bool
    typealias DnsFixer = @Sendable () -> Bool
    typealias Clock = @Sendable () -> Date
    typealias Sleeper = @Sendable (UInt64) async -> Void

    private let routeProvider: RouteProvider
    private let socketProvider: SocketProvider
    private let probe: ConnectivityProbe
    private let dnsFixer: DnsFixer
    private let clock: Clock
    private let sleeper: Sleeper
    private let cooldownSeconds: TimeInterval
    private let maxHealsPerEpisode: Int

    private var inFlight = false
    private var lastHealAt: Date?
    private var healsInEpisode = 0

    init(
        routeProvider: @escaping RouteProvider = { NetworkRouteState.current() },
        socketProvider: @escaping SocketProvider = { MihomoUnixClient.discover() },
        probe: @escaping ConnectivityProbe = { await ClashTunHealer.defaultProbe() },
        dnsFixer: @escaping DnsFixer = { ClashTunHealer.defaultFixDns() },
        clock: @escaping Clock = { Date() },
        sleeper: @escaping Sleeper = { ns in try? await Task.sleep(nanoseconds: ns) },
        cooldownSeconds: TimeInterval = 20,
        maxHealsPerEpisode: Int = 2
    ) {
        self.routeProvider = routeProvider
        self.socketProvider = socketProvider
        self.probe = probe
        self.dnsFixer = dnsFixer
        self.clock = clock
        self.sleeper = sleeper
        self.cooldownSeconds = cooldownSeconds
        self.maxHealsPerEpisode = maxHealsPerEpisode
    }

    func resetEpisode() {
        healsInEpisode = 0
        lastHealAt = nil
    }

    func checkAndHealIfNeeded(reason: String) async -> ClashHealOutcome {
        guard !inFlight else { return .skipped("in_flight") }
        inFlight = true
        defer { inFlight = false }

        let state = routeProvider()
        guard state.isF50Primary else {
            return .skipped("not_f50_gateway")
        }
        guard let client = socketProvider() else {
            return .skipped("no_socket")
        }
        guard let cfgResp = try? client.request(method: "GET", path: "/configs", timeoutSeconds: 3),
              (200...299).contains(cfgResp.statusCode),
              let cfg = cfgResp.jsonObject as? [String: Any],
              let tun = cfg["tun"] as? [String: Any],
              tun["enable"] as? Bool == true else {
            return .skipped("tun_disabled")
        }

        if !state.isDnsBypassed, await probe() {
            Self.logger.info("ClashTun healthy (reason=\(reason, privacy: .public), iface=\(state.primaryInterface, privacy: .public))")
            return .healthy
        }

        let now = clock()
        if healsInEpisode >= maxHealsPerEpisode {
            return .skipped("episode_limit")
        }
        if let last = lastHealAt, now.timeIntervalSince(last) < cooldownSeconds {
            return .skipped("cooldown")
        }

        lastHealAt = now
        healsInEpisode += 1

        var dnsFixed = false
        if state.isDnsBypassed {
            dnsFixed = dnsFixer()
            Self.logger.notice("ClashTun DNS bypass detected (reason=\(reason, privacy: .public)), set_dns fixed=\(dnsFixed, privacy: .public)")
        }

        _ = try? client.request(method: "PATCH", path: "/configs", jsonBody: ["tun": ["enable": false]], timeoutSeconds: 3)
        await sleeper(350_000_000)

        var reenabled = false
        for attempt in 0...1 {
            if let r = try? client.request(method: "PATCH", path: "/configs", jsonBody: ["tun": ["enable": true]], timeoutSeconds: 3),
               (200...299).contains(r.statusCode) {
                reenabled = true
                break
            }
            if attempt == 0 {
                await sleeper(500_000_000)
            }
        }
        if !reenabled {
            Self.logger.error("ClashTun failed to re-enable TUN after PATCH false")
        }

        _ = try? client.request(method: "DELETE", path: "/connections", timeoutSeconds: 3)
        await sleeper(350_000_000)

        Self.wakeDeadGroups(client: client)
        await sleeper(350_000_000)

        let verified = await probe()
        Self.logger.notice("ClashTun healed (reason=\(reason, privacy: .public), dnsFixed=\(dnsFixed, privacy: .public), reenabled=\(reenabled, privacy: .public), verified=\(verified, privacy: .public))")
        return .healed(dnsFixed: dnsFixed, verified: verified)
    }

    private static func wakeDeadGroups(client: MihomoUnixClient) {
        guard let resp = try? client.request(method: "GET", path: "/group", timeoutSeconds: 3),
              (200...299).contains(resp.statusCode),
              let root = resp.jsonObject as? [String: Any],
              let groups = root["proxies"] as? [[String: Any]] else {
            return
        }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?&#%")
        var probed = 0
        for g in groups {
            guard probed < 4,
                  let type = g["type"] as? String,
                  type == "URLTest" || type == "Fallback",
                  let name = g["name"] as? String, !name.isEmpty,
                  let history = g["history"] as? [[String: Any]],
                  let last = history.last,
                  let delay = (last["delay"] as? NSNumber)?.intValue,
                  delay == 0,
                  let encoded = name.addingPercentEncoding(withAllowedCharacters: allowed) else {
                continue
            }
            let delayPath = "/group/\(encoded)/delay?url=https%3A%2F%2Fwww.gstatic.com%2Fgenerate_204&timeout=4000"
            _ = try? client.request(method: "GET", path: delayPath, timeoutSeconds: 5)
            probed += 1
        }
    }

    static func defaultProbe() async -> Bool {
        let targets: [(String, Set<Int>)] = [
            ("https://www.gstatic.com/generate_204", [204, 200]),
            ("https://www.cloudflare.com/cdn-cgi/trace", [200]),
        ]
        return await withTaskGroup(of: Bool.self) { group in
            for (rawURL, okCodes) in targets {
                group.addTask {
                    guard let url = URL(string: rawURL) else { return false }
                    let cfg = URLSessionConfiguration.ephemeral
                    cfg.timeoutIntervalForRequest = 3.5
                    cfg.timeoutIntervalForResource = 4.0
                    cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
                    cfg.urlCache = nil
                    let session = URLSession(configuration: cfg)
                    defer { session.invalidateAndCancel() }
                    var req = URLRequest(url: url)
                    req.timeoutInterval = 3.5
                    do {
                        let (_, resp) = try await session.data(for: req)
                        guard let http = resp as? HTTPURLResponse else { return false }
                        return okCodes.contains(http.statusCode)
                    } catch {
                        return false
                    }
                }
            }
            for await ok in group {
                if ok {
                    group.cancelAll()
                    return true
                }
            }
            return false
        }
    }

    static func defaultFixDns() -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: defaultSetDnsScript, isDirectory: &isDir), !isDir.boolValue,
              fm.fileExists(atPath: defaultClashAppDir, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = [defaultSetDnsScript, defaultPlaceholderDNS]
        task.currentDirectoryURL = URL(fileURLWithPath: defaultClashAppDir)
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        task.standardInput = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in done.signal() }
        do {
            try task.run()
        } catch {
            return false
        }
        if done.wait(timeout: .now() + 4.0) == .timedOut {
            task.terminate()
            return false
        }
        return task.terminationStatus == 0
    }
}
