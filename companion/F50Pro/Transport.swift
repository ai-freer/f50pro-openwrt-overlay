import Foundation
import Network
import Security
import CryptoKit
import Darwin
import IOKit
import IOKit.usb
import SystemConfiguration

enum DeviceFailure: String, LocalizedError {
    case unpaired = "尚未配对设备证书，请先运行 pair-device.sh 完成首次配对"
    case wrongCA = "设备 CA 缺失或已变化"
    case identity = "无法验证 F50 身份，已停止连接"
    case offline = "未连上 F50，请检查 Wi-Fi 或 USB"
    case timedOut = "F50 响应超时，请刷新确认状态"
    case credentials = "无法读取 F50 的钥匙串凭据"
    case denied = "管理登录失败或没有操作权限"
    case malformed = "设备响应异常，请刷新确认状态"
    case unsupported = "不支持此操作"
    var errorDescription: String? { rawValue }
}

struct F50PairingConfig: Equatable, Sendable {
    let host: String
    let caURL: URL
    let rootPin: String
    let leafPin: String
}

enum F50Trust {
    static func defaultConfigDirectory() -> URL {
        if let override = ProcessInfo.processInfo.environment["F50PRO_CONFIG_DIR"],
           !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".config/f50pro", isDirectory: true)
    }

    static func isValidIPv4(_ s: String) -> Bool {
        var addr = in_addr()
        return inet_pton(AF_INET, s, &addr) == 1
    }

    static func isValidPin(_ s: String) -> Bool {
        s.count == 64 && s.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    static func subnetPrefix(for host: String) -> String? {
        guard isValidIPv4(host) else { return nil }
        let parts = host.split(separator: ".")
        guard parts.count == 4 else { return nil }
        return parts.prefix(3).joined(separator: ".") + "."
    }

    static func discoverUsbRouterIPv4() -> String? {
        guard let dict = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary? else { return nil }
        dict["idVendor"] = 0x1d6b
        dict["idProduct"] = 0x0104
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, dict, &iter) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iter) }
        while true {
            let service = IOIteratorNext(iter)
            if service == 0 { break }
            defer { IOObjectRelease(service) }
            guard let bsdAny = IORegistryEntrySearchCFProperty(
                service,
                kIOServicePlane,
                "BSD Name" as CFString,
                kCFAllocatorDefault,
                IOOptionBits(kIORegistryIterateRecursively)
            ), let bsd = bsdAny as? String, !bsd.isEmpty else { continue }
            if let v4 = SCDynamicStoreCopyValue(nil, "State:/Network/Interface/\(bsd)/IPv4" as CFString) as? [String: Any] {
                if let router = v4["Router"] as? String, isValidIPv4(router) {
                    return router
                }
                if let addrs = v4["Addresses"] as? [String],
                   let first = addrs.first(where: { isValidIPv4($0) }),
                   let prefix = subnetPrefix(for: first),
                   isValidIPv4(prefix + "1") {
                    return prefix + "1"
                }
            }
        }
        return nil
    }

    static func resolvedHost(directory: URL = defaultConfigDirectory()) -> String? {
        let cfgURL = directory.appendingPathComponent("companion.json")
        if let data = try? Data(contentsOf: cfgURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let raw = (obj["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           isValidIPv4(raw) {
            return raw
        }
        return discoverUsbRouterIPv4()
    }

    static func loadConfig(directory: URL = defaultConfigDirectory()) throws -> F50PairingConfig {
        let cfgURL = directory.appendingPathComponent("companion.json")
        guard let data = try? Data(contentsOf: cfgURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DeviceFailure.unpaired
        }
        let rawHost = (obj["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let host: String
        if !rawHost.isEmpty {
            guard isValidIPv4(rawHost) else { throw DeviceFailure.unpaired }
            host = rawHost
        } else if let discovered = discoverUsbRouterIPv4() {
            host = discovered
        } else {
            throw DeviceFailure.unpaired
        }
        guard let rootPin = (obj["root_pin"] as? String)?.lowercased(), isValidPin(rootPin),
              let leafPin = (obj["leaf_pin"] as? String)?.lowercased(), isValidPin(leafPin) else {
            throw DeviceFailure.unpaired
        }
        let caName = (obj["ca_file"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedName = caName.isEmpty ? "management.crt" : caName
        guard !resolvedName.contains("/"), !resolvedName.contains("..") else {
            throw DeviceFailure.unpaired
        }
        let caURL = directory.appendingPathComponent(resolvedName)
        guard FileManager.default.isReadableFile(atPath: caURL.path) else {
            throw DeviceFailure.unpaired
        }
        return F50PairingConfig(host: host, caURL: caURL, rootPin: rootPin, leafPin: leafPin)
    }

    private static func digest(_ cert: SecCertificate) -> String {
        SHA256.hash(data: SecCertificateCopyData(cert) as Data).map { String(format: "%02x", $0) }.joined()
    }

    static func certificate(_ url: URL) throws -> SecCertificate {
        guard url.isFileURL, let text = try? String(contentsOf: url, encoding: .ascii),
              let pem = text.components(separatedBy: "-----BEGIN CERTIFICATE-----").dropFirst().first,
              let body = pem.components(separatedBy: "-----END CERTIFICATE-----").first,
              let der = Data(base64Encoded: body, options: .ignoreUnknownCharacters),
              let cert = SecCertificateCreateWithData(nil, der as CFData) else { throw DeviceFailure.wrongCA }
        return cert
    }

    static func anchor(_ url: URL, rootPin: String) throws -> SecCertificate {
        let ca = try certificate(url)
        guard isValidPin(rootPin), digest(ca) == rootPin else { throw DeviceFailure.wrongCA }
        return ca
    }

    // Use Apple's Basic X.509 validator for chain/signatures/validity, with explicit
    // IP SAN and serverAuth checks. The pinned root is the only permitted trust anchor.
    static func accepts(_ leaf: SecCertificate, ca: SecCertificate, rootPin: String,
                        leafPin: String, ip: String, now: Date = Date()) -> Bool {
        guard isValidPin(rootPin), isValidPin(leafPin),
              digest(leaf) == leafPin, digest(ca) == rootPin,
              let values = SecCertificateCopyValues(leaf, [kSecOIDSubjectAltName, kSecOIDExtendedKeyUsage] as CFArray, nil) as? [String: [String: Any]],
              let names = values[kSecOIDSubjectAltName as String]?["value"] as? [[String: Any]],
              names.contains(where: { $0["label"] as? String == "IP Address" && $0["value"] as? String == ip }),
              let purposes = values[kSecOIDExtendedKeyUsage as String]?["value"] as? [Data],
              purposes.contains(Data([0x2b, 6, 1, 5, 5, 7, 3, 1])) else { return false }
        var t: SecTrust?
        guard SecTrustCreateWithCertificates(leaf, SecPolicyCreateBasicX509(), &t) == errSecSuccess,
              let trust = t,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [ca] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetVerifyDate(trust, now as CFDate) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil),
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              chain.count == 2, digest(chain[1]) == rootPin else { return false }
        return true
    }
}

// Each request owns exactly one TLS connection. All callbacks and the deadline
// run on one serial queue. No redirects, pooled credentials, cookies or retries.
private final class RPCExchange: @unchecked Sendable {
    typealias Object = [String: Any]
    private let queue = DispatchQueue(label: "F50.rpc", qos: .utility)
    private var continuation: CheckedContinuation<Object, Error>?
    private var socket: NWConnection?
    private var verified = false
    private var sent = false
    private var received = Data()

    func run(host: String, ca: SecCertificate, rootPin: String, leafPin: String,
             timeout: Int, payload: @escaping () throws -> Object) async throws -> Object {
        try await withCheckedThrowingContinuation { callback in
            queue.async { [self] in
                continuation = callback
                let tls = NWProtocolTLS.Options()
                let options = tls.securityProtocolOptions
                sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
                sec_protocol_options_set_tls_resumption_enabled(options, false)
                sec_protocol_options_set_tls_tickets_enabled(options, false)
                sec_protocol_options_set_verify_block(options, { [weak self] _, peer, complete in
                    let trust = sec_trust_copy_ref(peer).takeRetainedValue()
                    guard let self, let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                          let server = chain.first,
                          F50Trust.accepts(server, ca: ca, rootPin: rootPin, leafPin: leafPin, ip: host) else {
                        complete(false)
                        self?.finish(.failure(DeviceFailure.identity))
                        return
                    }
                    self.verified = true
                    complete(true)
                }, queue)
                let params = NWParameters(tls: tls)
                params.preferNoProxies = true
                let connection = NWConnection(host: NWEndpoint.Host(host), port: 443, using: params)
                socket = connection
                connection.stateUpdateHandler = { [self] state in
                    guard continuation != nil else { return }
                    switch state {
                    case .ready:
                        guard !sent else { return }
                        guard verified else { return finish(.failure(DeviceFailure.identity)) }
                        sent = true
                        do {
                            let object = try payload()
                            guard JSONSerialization.isValidJSONObject(object) else { throw DeviceFailure.malformed }
                            let body = try JSONSerialization.data(withJSONObject: object)
                            // uHTTPd answers HTTP/1.0 with a close-delimited JSON body.
                            let header = "POST /ubus HTTP/1.0\r\nHost: \(host)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                            socket?.send(content: Data(header.utf8) + body, completion: .contentProcessed { [self] error in
                                if error != nil { finish(.failure(DeviceFailure.offline)) }
                                else { receive() }
                            })
                        } catch { finish(.failure(error as? DeviceFailure ?? .malformed)) }
                    case .failed(.tls(_)): finish(.failure(DeviceFailure.identity))
                    case .waiting, .failed, .cancelled: finish(.failure(DeviceFailure.offline))
                    default: break
                    }
                }
                queue.asyncAfter(deadline: .now() + 4) { [weak self] in
                    if self?.sent == false { self?.finish(.failure(DeviceFailure.offline)) }
                }
                queue.asyncAfter(deadline: .now() + Double(timeout)) { [weak self] in
                    self?.finish(.failure(DeviceFailure.timedOut))
                }
                connection.start(queue: queue)
            }
        }
    }

    private func receive() {
        socket?.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [self] bytes, _, end, error in
            guard continuation != nil else { return }
            if let bytes { received.append(bytes) }
            guard received.count <= 1_048_576 else { return finish(.failure(DeviceFailure.malformed)) }
            guard error == nil else { return finish(.failure(DeviceFailure.offline)) }
            guard end else { return receive() }
            guard let split = received.range(of: Data("\r\n\r\n".utf8)),
                  let headers = String(data: received[..<split.lowerBound], encoding: .ascii),
                  headers.hasPrefix("HTTP/1.0 200 ") || headers.hasPrefix("HTTP/1.1 200 "),
                  let obj = try? JSONSerialization.jsonObject(with: received[split.upperBound...]) as? Object,
                  obj["id"] as? Int == 1, obj["jsonrpc"] as? String == "2.0" else {
                return finish(.failure(DeviceFailure.malformed))
            }
            finish(.success(obj))
        }
    }

    private func finish(_ result: Result<Object, Error>) {
        guard let cb = continuation else { return }
        continuation = nil
        socket?.stateUpdateHandler = nil
        socket?.cancel()
        socket = nil
        cb.resume(with: result)
    }
}

actor DeviceAPI {
    private let configProvider: @Sendable () throws -> F50PairingConfig
    private var session: String?
    init(configProvider: @escaping @Sendable () throws -> F50PairingConfig = { try F50Trust.loadConfig() }) {
        self.configProvider = configProvider
    }

    private static func password() throws -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        task.arguments = ["find-generic-password", "-s", "F50Pro-f50app", "-a", "f50app", "-w"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        task.standardInput = FileHandle.nullDevice
        do { try task.run() } catch { throw DeviceFailure.credentials }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0, let value = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .newlines),
              !value.isEmpty else { throw DeviceFailure.credentials }
        return value
    }

    private static func request(_ params: [Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": 1, "method": "call", "params": params]
    }

    static let allowedMethods: Set<String> = ["summary", "switch_card", "switch_status", "route_mode", "service", "netcheck", "cameracheck"]

    func call(_ method: String, _ args: [String: Any] = [:], timeout: Int = 12) async throws -> [String: Any] {
        guard Self.allowedMethods.contains(method) else {
            throw DeviceFailure.unsupported
        }
        let cfg = try configProvider()
        let ca = try F50Trust.anchor(cfg.caURL, rootPin: cfg.rootPin)
        for attempt in 0...1 {
            if session == nil {
                let login = try await RPCExchange().run(host: cfg.host, ca: ca, rootPin: cfg.rootPin, leafPin: cfg.leafPin, timeout: 10) {
                    let pw = try Self.password()
                    return Self.request([String(repeating: "0", count: 32), "session", "login",
                                         ["username": "f50app", "password": pw, "timeout": 3600]])
                }
                guard let result = login["result"] as? [Any], result.count >= 2, result[0] as? Int == 0,
                      let record = result[1] as? [String: Any],
                      let sid = record["ubus_rpc_session"] as? String, !sid.isEmpty else { throw DeviceFailure.denied }
                session = sid
            }
            guard let sid = session else { throw DeviceFailure.denied }
            try Task.checkCancellation()
            let reply = try await RPCExchange().run(host: cfg.host, ca: ca, rootPin: cfg.rootPin, leafPin: cfg.leafPin, timeout: timeout) {
                Self.request([sid, "f50app", method, args])
            }
            let code = (reply["error"] as? [String: Any])?["code"] as? Int
            let result = reply["result"] as? [Any]
            let status = result?.first as? Int
            if code == -32002 || status == 6 || (code == -32000 && ["summary", "switch_status"].contains(method)) {
                session = nil
                if attempt == 0 { continue }
                throw DeviceFailure.denied
            }
            guard reply["error"] == nil, status == 0, let result, result.count >= 2,
                  let object = result[1] as? [String: Any] else { throw DeviceFailure.malformed }
            return object
        }
        throw DeviceFailure.denied
    }
}
