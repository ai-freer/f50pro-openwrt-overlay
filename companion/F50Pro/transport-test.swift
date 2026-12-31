import Foundation
@main struct TransportTest {
    static func main() async throws {
        let cfgDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let root = URL(fileURLWithPath: CommandLine.arguments[2])
        let leaf = URL(fileURLWithPath: CommandLine.arguments[3])
        let cfg = try F50Trust.loadConfig(directory: cfgDir)
        let ca = try F50Trust.anchor(cfg.caURL, rootPin: cfg.rootPin)
        let cert = try F50Trust.certificate(leaf)
        precondition(cfg.host == "192.0.2.1")
        precondition(F50Trust.accepts(cert, ca: ca, rootPin: cfg.rootPin, leafPin: cfg.leafPin, ip: cfg.host))
        precondition(!F50Trust.accepts(cert, ca: ca, rootPin: cfg.rootPin, leafPin: String(repeating: "0", count: 64), ip: cfg.host))
        precondition(!F50Trust.accepts(cert, ca: ca, rootPin: cfg.rootPin, leafPin: cfg.leafPin, ip: "192.0.2.2"))
        precondition(!F50Trust.accepts(cert, ca: ca, rootPin: cfg.rootPin, leafPin: cfg.leafPin, ip: cfg.host, now: .distantPast))
        precondition(!F50Trust.accepts(cert, ca: ca, rootPin: cfg.rootPin, leafPin: cfg.leafPin, ip: cfg.host, now: .distantFuture))
        precondition(!F50Trust.accepts(cert, ca: cert, rootPin: cfg.rootPin, leafPin: cfg.leafPin, ip: cfg.host))
        do {
            _ = try F50Trust.loadConfig(directory: cfgDir.appendingPathComponent("missing"))
            fatalError("Missing config accepted")
        } catch DeviceFailure.unpaired {}
        do {
            let badCfg = F50PairingConfig(host: cfg.host, caURL: leaf, rootPin: cfg.rootPin, leafPin: cfg.leafPin)
            _ = try await DeviceAPI(configProvider: { badCfg }).call("summary")
            fatalError("Wrong root accepted")
        } catch DeviceFailure.wrongCA {}
        do {
            _ = try F50Trust.anchor(root, rootPin: String(repeating: "a", count: 64))
            fatalError("Mismatched root pin accepted")
        } catch DeviceFailure.wrongCA {}
        print("Certificate checks passed")
        guard CommandLine.arguments.contains("--live") else { return }
        let api = DeviceAPI()
        for _ in 1...2 {
            let summary = try await api.call("summary")
            guard summary["ok"] as? Int == 1, let cards = summary["cards"] as? [Any], cards.count == 4 else { throw DeviceFailure.malformed }
            print("Verified summary with four cards")
        }
    }
}
