import Foundation
import Darwin

final class FakeMihomoServer: @unchecked Sendable {
    let socketPath: String
    private var listenFD: Int32 = -1
    private let lock = NSLock()
    private var running = false
    private var thread: Thread?

    var tunEnabled = true
    var failFirstReenable = false
    private var reenableAttempts = 0
    var requests: [(method: String, path: String, body: String)] = []
    var groups: [[String: Any]] = []

    init() {
        self.socketPath = "/tmp/f50ct-\(getpid())-\(Int.random(in: 1000...9999)).sock"
    }

    func resetRequests() {
        lock.lock(); defer { lock.unlock() }
        requests.removeAll()
        reenableAttempts = 0
    }

    func recorded() -> [(method: String, path: String, body: String)] {
        lock.lock(); defer { lock.unlock() }
        return requests
    }

    func start() throws {
        Darwin.unlink(socketPath)
        listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        precondition(listenFD >= 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        precondition(bytes.count < maxLen)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen) { dst in
                for i in 0..<bytes.count { dst[i] = bytes[i] }
                dst[bytes.count] = 0
            }
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(listenFD, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        precondition(rc == 0)
        precondition(Darwin.listen(listenFD, 8) == 0)
        running = true
        let t = Thread { [weak self] in self?.loop() }
        thread = t
        t.start()
    }

    func stop() {
        lock.lock()
        running = false
        lock.unlock()
        if listenFD >= 0 { Darwin.shutdown(listenFD, SHUT_RDWR); Darwin.close(listenFD); listenFD = -1 }
        Darwin.unlink(socketPath)
    }

    private func loop() {
        while true {
            lock.lock(); let active = running; lock.unlock()
            if !active { break }
            let cfd = Darwin.accept(listenFD, nil, nil)
            if cfd < 0 { break }
            handle(cfd)
            Darwin.close(cfd)
        }
    }

    private func handle(_ fd: Int32) {
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { break }
            data.append(contentsOf: buf[0..<n])
            if let split = data.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(data: data[..<split.lowerBound], encoding: .utf8) ?? ""
                let clLine = head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                let cl = clLine.flatMap { Int($0.split(separator: ":").last?.trimmingCharacters(in: .whitespaces) ?? "") } ?? 0
                if data.count >= split.upperBound + cl { break }
            }
        }
        guard let split = data.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: data[..<split.lowerBound], encoding: .utf8),
              let first = head.components(separatedBy: "\r\n").first else { return }
        let parts = first.split(separator: " ")
        let method = parts.count > 0 ? String(parts[0]) : ""
        let path = parts.count > 1 ? String(parts[1]) : ""
        let body = String(data: data[split.upperBound...], encoding: .utf8) ?? ""

        lock.lock()
        requests.append((method, path, body))
        var status = 200
        var respBody = Data()
        if method == "GET" && path == "/configs" {
            respBody = (try? JSONSerialization.data(withJSONObject: ["tun": ["enable": tunEnabled]])) ?? Data()
        } else if method == "PATCH" && path == "/configs" {
            if let obj = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
               let tun = obj["tun"] as? [String: Any],
               let want = tun["enable"] as? Bool {
                if want {
                    reenableAttempts += 1
                    if failFirstReenable && reenableAttempts == 1 {
                        status = 500
                    } else {
                        tunEnabled = true
                        status = 204
                    }
                } else {
                    tunEnabled = false
                    status = 204
                }
            }
        } else if method == "DELETE" && path == "/connections" {
            status = 204
        } else if method == "GET" && path == "/group" {
            respBody = (try? JSONSerialization.data(withJSONObject: ["proxies": groups])) ?? Data()
        } else if method == "GET" && path.hasPrefix("/group/") && path.contains("/delay") {
            respBody = Data("{\"a\":120}".utf8)
        }
        lock.unlock()

        let header = "HTTP/1.0 \(status) OK\r\nContent-Type: application/json\r\nContent-Length: \(respBody.count)\r\nConnection: close\r\n\r\n"
        var out = Data(header.utf8)
        out.append(respBody)
        out.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if n <= 0 { break }
                sent += n
            }
        }
    }
}

final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ v: T) { value = v }
}

@main struct ClashTunTests {
    static func main() async throws {
        let server = FakeMihomoServer()
        try server.start()
        defer { server.stop() }
        let sock = server.socketPath
        let noSleep: ClashTunHealer.Sleeper = { _ in }

        let f50Good = NetworkRouteState(router: "192.0.2.1", primaryInterface: "en17", primaryService: "S1", dnsServers: ["198.51.100.53", "203.0.113.53"], expectedRouter: "192.0.2.1")
        let f50Bypass = NetworkRouteState(router: "192.0.2.1", primaryInterface: "en17", primaryService: "S1", dnsServers: ["192.0.2.1"], expectedRouter: "192.0.2.1")
        let f50UlaBypass = NetworkRouteState(router: "192.0.2.1", primaryInterface: "en17", primaryService: "S1", dnsServers: ["fd12:3456:789a::1"], expectedRouter: "192.0.2.1")
        let otherNet = NetworkRouteState(router: "198.51.100.1", primaryInterface: "en0", primaryService: "S0", dnsServers: ["198.51.100.1"], expectedRouter: "192.0.2.1")
        precondition(f50Bypass.isDnsBypassed && f50UlaBypass.isDnsBypassed && !f50Good.isDnsBypassed, "dns bypass detection failed")

        // 1. Non-F50 gateway skips with zero socket calls
        server.resetRequests()
        let h1 = ClashTunHealer(
            routeProvider: { otherNet },
            socketProvider: { MihomoUnixClient(socketPath: sock) },
            probe: { false },
            dnsFixer: { true },
            sleeper: noSleep
        )
        let r1 = await h1.checkAndHealIfNeeded(reason: "t1")
        precondition(r1 == .skipped("not_f50_gateway") && server.recorded().isEmpty, "case 1 failed")

        // 2. TUN disabled skips with zero PATCH calls
        server.resetRequests()
        server.tunEnabled = false
        let h2 = ClashTunHealer(
            routeProvider: { f50Good },
            socketProvider: { MihomoUnixClient(socketPath: sock) },
            probe: { false },
            dnsFixer: { true },
            sleeper: noSleep
        )
        let r2 = await h2.checkAndHealIfNeeded(reason: "t2")
        precondition(r2 == .skipped("tun_disabled") && !server.recorded().contains { $0.method == "PATCH" }, "case 2 failed")

        // 3. Healthy TUN + valid DNS returns .healthy with zero PATCH calls
        server.resetRequests()
        server.tunEnabled = true
        let h3 = ClashTunHealer(
            routeProvider: { f50Good },
            socketProvider: { MihomoUnixClient(socketPath: sock) },
            probe: { true },
            dnsFixer: { fatalError("must not call dnsFixer") },
            sleeper: noSleep
        )
        let r3 = await h3.checkAndHealIfNeeded(reason: "t3")
        precondition(r3 == .healthy && !server.recorded().contains { $0.method == "PATCH" }, "case 3 failed")

        // 4. Failed probe reloads TUN, clears connections, wakes only dead delay==0 group (skips healthy lazy group)
        server.resetRequests()
        server.tunEnabled = true
        server.groups = [
            ["name": "DeadAuto", "type": "URLTest", "history": [["delay": 0]]],
            ["name": "HealthyLazy", "type": "Fallback", "history": [["delay": 180]]],
            ["name": "NeverTested", "type": "URLTest", "history": []],
            ["name": "DeadSelector", "type": "Selector", "history": [["delay": 0]]],
        ]
        let probeCalls4 = Box(0)
        let h4 = ClashTunHealer(
            routeProvider: { f50Good },
            socketProvider: { MihomoUnixClient(socketPath: sock) },
            probe: {
                probeCalls4.value += 1
                return probeCalls4.value >= 2
            },
            dnsFixer: { fatalError("must not fix dns when not bypassed") },
            sleeper: noSleep
        )
        let r4 = await h4.checkAndHealIfNeeded(reason: "t4")
        let req4 = server.recorded()
        let patchBodies4 = req4.filter { $0.method == "PATCH" }.map(\.body)
        precondition(r4 == .healed(dnsFixed: false, verified: true), "case 4 outcome: \(r4)")
        precondition(patchBodies4.count == 2 && patchBodies4[0].contains("false") && patchBodies4[1].contains("true"), "case 4 patch seq: \(patchBodies4)")
        precondition(req4.contains { $0.method == "DELETE" && $0.path == "/connections" }, "case 4 missing DELETE /connections")
        let delayPaths4 = req4.filter { $0.path.contains("/delay") }.map(\.path)
        precondition(delayPaths4.count == 1 && delayPaths4[0].hasPrefix("/group/DeadAuto/delay"), "case 4 delayPaths: \(delayPaths4)")

        // 5. DNS bypassed (192.0.2.1) invokes dnsFixer and reloads TUN
        server.resetRequests()
        server.tunEnabled = true
        server.groups = []
        let dnsCalled = Box(false)
        let h5 = ClashTunHealer(
            routeProvider: { f50Bypass },
            socketProvider: { MihomoUnixClient(socketPath: sock) },
            probe: { true },
            dnsFixer: { dnsCalled.value = true; return true },
            sleeper: noSleep
        )
        let r5 = await h5.checkAndHealIfNeeded(reason: "t5")
        precondition(r5 == .healed(dnsFixed: true, verified: true) && dnsCalled.value, "case 5 failed")

        // 6. Failed first PATCH tun=true retries and guarantees TUN ends up enabled
        server.resetRequests()
        server.tunEnabled = true
        server.failFirstReenable = true
        let h6 = ClashTunHealer(
            routeProvider: { f50Good },
            socketProvider: { MihomoUnixClient(socketPath: sock) },
            probe: { false },
            dnsFixer: { true },
            sleeper: noSleep
        )
        let r6 = await h6.checkAndHealIfNeeded(reason: "t6")
        server.failFirstReenable = false
        precondition(r6 == .healed(dnsFixed: false, verified: false) && server.tunEnabled == true, "case 6 failed: tunEnabled=\(server.tunEnabled)")
        let patches6 = server.recorded().filter { $0.method == "PATCH" }
        precondition(patches6.count == 3, "case 6 expected 3 PATCH calls (false, true, retry true), got \(patches6.count)")

        // 7. Cooldown blocks back-to-back heals
        let r7 = await h6.checkAndHealIfNeeded(reason: "t7")
        precondition(r7 == .skipped("cooldown"), "case 7 failed: \(r7)")

        // 8. Non-Ethernet (Wi-Fi hotspot sharing 192.0.2.1) skips with zero socket calls
        server.resetRequests()
        let f50Wifi = NetworkRouteState(router: "192.0.2.1", primaryInterface: "en0", primaryService: "SW", dnsServers: ["198.51.100.53"], isEthernet: false, expectedRouter: "192.0.2.1")
        let h8 = ClashTunHealer(
            routeProvider: { f50Wifi },
            socketProvider: { MihomoUnixClient(socketPath: sock) },
            probe: { false },
            dnsFixer: { true },
            sleeper: noSleep
        )
        let r8 = await h8.checkAndHealIfNeeded(reason: "t8")
        precondition(r8 == .skipped("not_f50_gateway") && server.recorded().isEmpty, "case 8 failed")

        print("8 ClashTun healer tests passed")
    }
}
