import Foundation
import Darwin

typealias Object = [String: Any]
extension Dictionary where Key == String, Value == Any {
    func obj(_ k:String) -> Object { self[k] as? Object ?? [:] }
    func list(_ k:String) -> [Object] { self[k] as? [Object] ?? [] }
    func num(_ k:String) -> Double? { (self[k] as? NSNumber)?.doubleValue }
    func yes(_ k:String) -> Bool { (self[k] as? NSNumber)?.boolValue == true }
    func str(_ k:String, _ fallback:String = "") -> String {
        let text = (self[k] as? String) ?? (self[k] as? NSNumber)?.stringValue ?? ""
        return text.isEmpty ? fallback : String(text.filter { !$0.isNewline }.prefix(80))
    }
}
func bytes(_ n:Double?, small:Bool = false) -> String {
    guard let n, n >= 0 else { return "—" }
    for (d, u) in [(1e12,"T"),(1e9,"G"),(1e6,"M"),(1e3,"K"),(1.0,"")] where n >= d || d == 1 {
        let v = n/d
        let decimals = (d == 1 || v == v.rounded()) ? 0 : (small ? (v >= 10 ? 0 : 1) : (v < 10 ? 2 : 1))
        return String(format:"%.*f",decimals,v) + (small ? (u.isEmpty ? "B" : u) : " " + u + "B")
    }
    return "—"
}
struct SIM: Identifiable {
    let data:Object
    var id:Int { data["card"] as? Int ?? 0 }
    var name:String { data.str("name",position) }
    var position:String { data.str("position","卡 \(id)") }
    var active:Bool { data.yes("active") }
    var empty:Bool { data.yes("empty") }
    var usage:Object { data.obj("usage") }
    var available:Bool { !empty && !active && data.yes("valid") && !data.yes("vowifi_protected") && (1...4).contains(id) }
    var state:String {
        if empty { return "空卡位" }
        if active { return "已选中" }
        if data.yes("vowifi_protected") { return "受保护" }
        if data.str("last_probe") == "searching" { return "上次搜网中" }
        if data.str("status") == "unregistered" { return "上次未注册" }
        if data["valid"] as? Bool == false { return "待核实" }
        if data.yes("mounted") { return "已接入" }
        return data.yes("valid") ? "未接入" : "未检测"
    }
}
struct Snapshot {
    let data:Object
    var active:Object { data.obj("active") }
    var cards:[SIM] { data.list("cards").map(SIM.init) }
    var current:SIM? { cards.first { $0.id == active["card"] as? Int } }
    var usage:Object { current?.usage ?? [:] }
    var up:Object { data.obj("uplink") }
    var wifi:Bool { up.str("kind") == "wifi" }
    var online:Bool { wifi ? up.obj("wifi").yes("connected") : up.yes("wan_up") && up.str("kind") != "none" }
    var uptime:Double? { data.num("uptime") }
    var temperature:Object { data.obj("temp") }
    var busy:Bool { data.obj("busy").yes("switching") || data.obj("busy").yes("probe") }
    var clients:[Object] { data.list("clients").filter { $0.yes("active") } }
    var mode:String { up.str("mode") }
    var modeLabel:String { Self.modeName(mode) }
    static func modeName(_ m:String) -> String {
        switch m {
        case "cell_only": return "仅流量卡 (cell_only)"
        case "wifi_only": return "仅 Wi-Fi 中继 (wifi_only)"
        case "cell_first": return "流量卡优先 (cell_first)"
        case "wifi_first": return "Wi-Fi 中继优先 (wifi_first)"
        default: return m.isEmpty ? "未知" : m
        }
    }
    var wifiFirst:Bool { mode.hasPrefix("wifi_") }
    var auto:Bool { mode.hasSuffix("_first") }
    var signal:Double {
        if wifi {
            guard let r = up.obj("wifi").num("signal") else { return 0 }
            return r >= -55 ? 1 : r >= -67 ? 0.67 : r >= -80 ? 0.34 : 0
        }
        return active.yes("registered") ? min(1,max(0,(active.num("bars") ?? 0)/4)) : 0
    }
    var shortName:String {
        let n = active.str("name",current?.name ?? "F50").replacingOccurrences(of:"中国",with:"")
        return n == "F50" ? n : String(n.prefix(2))
    }
    var cellularStatus:String {
        guard active.yes("registered") else { return "已选 · 未注册" }
        if !up.yes("wan_up") { return "已选 · 未拨通" }
        return wifi ? "蜂窝待机" : up.str("kind")=="cell" ? "使用中" : "已选中"
    }
    var cardNotice:String {
        if !active.yes("registered") { return "已选中上网卡，尚未确认蜂窝注册。" }
        if !up.yes("wan_up") { return "上网卡已注册，蜂窝 WAN 尚未连通。" }
        return wifi ? "蜂窝 WAN 已连接，当前优先使用 Wi-Fi 中继。" : "上网卡已注册，蜂窝 WAN 已连接。"
    }
    var title:String { shortName + " " + bytes(usage.num("today_used"),small:true) }
    func measure(_ k:String) -> String {
        guard let n=active.num(k) else { return "—" }
        return String(format:"%.1f",n)+(k=="rsrp" ? " dBm" : " dB")
    }
    var network:String {
        if wifi { return "Wi-Fi 中继 · " + up.obj("wifi").str("ssid","已连接") }
        if !active.yes("registered") { return "蜂窝网络未注册" }
        return [active.str("network"),active.str("rat"),active.str("quality")].filter { !$0.isEmpty }.joined(separator:" · ")
    }
    func running(_ name:String) -> Bool { data.obj("services").obj(name).yes("running") }
    func enabled(_ name:String) -> Bool { running(name) || data.obj("services").obj(name).yes("enabled") }
    func rate(since last:Snapshot?) -> (String,String)? {
        guard let last, last.current?.id == current?.id, last.wifi == wifi else { return nil }
        let a = last.up.obj("counters"), b = up.obj("counters")
        guard a.str("device") == b.str("device"), !a.str("device").isEmpty,
              let t = a.num("ts"), let u = b.num("ts"), u > t, u-t <= 100,
              let rx = a.num("rx"), let tx = a.num("tx"), let x = b.num("rx"), let y = b.num("tx"),
              x >= rx, y >= tx else { return nil }
        func fmt(_ n:Double) -> String { let m = n*8e-6/(u-t); return String(format:m < 1 ? "%.2f" : "%.1f",m) }
        return (fmt(x-rx),fmt(y-tx))
    }
}
enum Intent: Identifiable {
    case card(SIM), route(String), service(String,Bool)
    var id:String { title }
    var title:String {
        switch self {
        case .card(let c): return "切换到\(c.name)？"
        case .route(let m): return "切换为「\(Snapshot.modeName(m))」？"
        case .service(let n,let on): return (on ? "开启 " : "关闭 ") + (n == "tailscale" ? "Tailscale" : "OpenClash") + "？"
        }
    }
    var detail:String {
        switch self {
        case .card(let c): return c.position + " · 通道 " + c.data.str("channel") + "。同通道的另一张卡将下线，网络可能中断约一分钟。"
        case .route: return "切换出口会影响所有已连接的设备，当前网络连接可能中断。"
        case .service(let n,_): return n == "tailscale" ? "这会改变热点访问家庭内网的能力。" : "这会改变热点下所有设备的代理状态，请留意终端上的代理设置。"
        }
    }
    func allowed(_ s:Snapshot) -> Bool {
        guard !s.busy else { return false }
        switch self {
        case .card(let c): return s.cards.contains { $0.id == c.id && $0.available && $0.name == c.name }
        case .route(let m):
            guard ["cell_only","wifi_only","cell_first","wifi_first"].contains(m), m != s.mode else { return false }
            if m == "wifi_only" { return s.up.obj("wifi").yes("connected") }
            return !m.hasPrefix("wifi") || !s.up.obj("wifi").str("ssid").isEmpty
        case .service(let n,let on): return ["tailscale","openclash"].contains(n) && s.enabled(n) != on
        }
    }
    func matches(_ s:Snapshot) -> Bool {
        switch self {
        case .card(let c): return !s.busy && s.current?.id == c.id
        case .route(let m): return s.mode == m
        case .service(let n,let on): return on ? s.running(n) : !s.enabled(n)
        }
    }
}
func attached() -> Bool {
    guard let host = F50Trust.resolvedHost(), let prefix = F50Trust.subnetPrefix(for: host) else { return false }
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0 else { return false }
    defer { freeifaddrs(head) }
    var item = head
    while let p = item {
        defer { item = p.pointee.ifa_next }
        guard let addr = p.pointee.ifa_addr, addr.pointee.sa_family == AF_INET,
              p.pointee.ifa_flags & UInt32(IFF_UP) != 0, String(cString:p.pointee.ifa_name).hasPrefix("en") else { continue }
        var buf = [CChar](repeating:0,count:Int(INET_ADDRSTRLEN))
        if getnameinfo(addr,socklen_t(addr.pointee.sa_len),&buf,socklen_t(buf.count),nil,0,NI_NUMERICHOST) == 0,
           String(cString:buf).hasPrefix(prefix) { return true }
    }
    return false
}

extension Snapshot {
    // Older firmware sometimes selected a warm board when the chip was hot.
    var thermalLabel: String? {
        let t = temperature, level = t.str("level")
        let board = t.num("board"), chip = t.num("chip") ?? t.num("hottest")
        let source = t.str("alert_src")
        let value: Double?
        let label: String
        if level == "hot", source == "board", let b = board, b < 68, let c = chip, c >= 92 {
            (label, value) = ("芯片", c)
        } else if source == "board" {
            (label, value) = ("机身", t.num("alert_temp") ?? board)
        } else if source == "chip" {
            (label, value) = ("芯片", t.num("alert_temp") ?? chip)
        } else {
            (label, value) = ("温度", t.num("alert_temp") ?? t.num("hottest"))
        }
        guard let v = value else { return nil }
        let suffix = level == "hot" ? " 过热" : level == "warm" ? " 偏热" : ""
        return label + " " + String(format:"%.0f°C", v) + suffix
    }

    var quotaLabel: String? {
        let u = usage
        guard u.yes("live") else { return nil }
        if (u.num("monthly_limit") ?? 0) > 0 && u.yes("quota_blocked") { return "本期用量已达限额，流量已受限" }
        if (u.num("monthly_limit") ?? 0) > 0 && u.yes("over_limit") { return "本期用量已达限额，仅提醒" }
        if (u.num("daily_limit") ?? 0) > 0 && u.yes("daily_over_limit") { return "今日用量已达限额，仅提醒" }
        return nil
    }

    func offlineAlert(after elapsed: Double) -> (key: String, text: String)? {
        guard !busy, !online, elapsed >= 0 else { return nil }
        if mode == "wifi_only" && !up.obj("wifi").yes("connected") {
            return elapsed >= 10 ? ("wan_wifi_only", "当前处于「仅 Wi-Fi 中继 (wifi_only)」且未连上热点，请切回「仅流量卡 (cell_only)」或三击机身按键。") : nil
        }
        if mode != "wifi_only" && !up.yes("wan_up") {
            return elapsed >= 25 ? ("wan_cell_down", "蜂窝网络尚未拨通，系统正在自动重连；若持续无网可切换另一张流量卡。") : nil
        }
        return elapsed >= 60 ? ("wan", "热点已超过一分钟无法上网。") : nil
    }
}

// One current state per pool and period kind, independent of the mounted SIM.
// Daily limits are reminders. Only a billing-cycle quota can actually block data.
struct UsageNotices {
    private enum Stage { case below, warning, reached, blocked }
    private var previous: [String: (period: String, stage: Stage)] = [:]

    mutating func update(_ s: Snapshot, now: Date = Date()) -> [String] {
        let u = s.usage
        guard !s.busy, u.yes("live"), let card = s.current, !card.empty else { return [] }
        let pool = card.data.str("pool", "card\(card.id)")
        let day = s.data.str("day_key",String(Calendar.current.startOfDay(for: now).timeIntervalSince1970))
        var messages: [String] = []
        for daily in [true,false] {
            let key = pool + (daily ? "/day" : "/cycle")
            let period = daily ? day : u.str("cycle_start", u.str("cycle_end"))
            let label = daily ? "今日" : "本期"
            let limitKey = daily ? "daily_limit" : "monthly_limit"
            guard let limit = u.num(limitKey) else { continue }
            let prior = previous[key]
            let old = prior?.period == period ? prior?.stage : nil
            let next: Stage
            if limit <= 0 { next = .below }
            else if !daily && u.yes("quota_blocked") { next = .blocked }
            else if u.yes(daily ? "daily_over_limit" : "over_limit") { next = .reached }
            else if let used = u.num(daily ? "today_used" : "cycle_used"), used >= 0 {
                next = used >= limit * 0.8 ? .warning : .below
            } else { continue }
            previous[key] = (period, next)
            guard old != next else { continue }
            if prior?.stage == .blocked && next != .blocked {
                messages.append(next == .reached ? "已解除流量限制，本期用量仍达限额，仅提醒" : "已解除流量限制。")
                continue
            }
            switch next {
            case .below: break
            case .warning:
                if old != .reached { messages.append(label + "用量已达到 80%") }
            case .reached: messages.append(label + "用量已达限额，仅提醒")
            case .blocked: messages.append("本期用量已达限额，流量已受限")
            }
        }
        return messages
    }
}

enum NetworkCheck {
    static func diagnostic(_ item:Object) -> String {
        let reason=item.str("reason")
        guard !reason.isEmpty, (reason=="ok")==item.yes("ok"),
              let text=item["text"] as? String, !text.isEmpty else { return "未验证" }
        return String(text.filter { !$0.isNewline }.prefix(256))
    }
    static func cameraText(_ item:Object) -> String {
        if item.str("reason")=="ok" {
            guard (item.num("ms") ?? 0)>0, (item.num("width") ?? 0)>0, (item.num("height") ?? 0)>0 else { return "未验证" }
        }
        return diagnostic(item)
    }
    private static func cameraSlot(_ camera: Object, primary: String, legacy: String) -> Object {
        let p = camera.obj(primary)
        return p.isEmpty ? camera.obj(legacy) : p
    }
    static func update(_ result:Object, _ incoming:Object, expired:Bool=false) -> Object {
        var out=result, job=result.obj("camera")
        guard !job.yes("done"), !job.str("id").isEmpty else { return out }
        if job.str("id")==incoming.str("id") { job=incoming }
        if expired && !job.yes("done") {
            let useLegacy = (!job.obj("kitchen").isEmpty || !job.obj("dining").isEmpty) && job.obj("first").isEmpty && job.obj("second").isEmpty
            let keys = useLegacy ? ["kitchen", "dining"] : ["first", "second"]
            for k in keys where job.obj(k).isEmpty || job.obj(k).str("reason")=="pending" {
                job[k]=["ok":false,"reason":"timeout","text":"连接超时"]
            }
            job["done"]=true
        }
        out["camera"]=job
        return out
    }
    static func advice(_ result:Object) -> String? {
        let direct = result.obj("channels").obj("direct")
        if !direct.isEmpty && !direct.yes("ok") {
            return "异常：公网 HTTPS 失败，不建议视频会议"
        }
        let text = result.obj("ping").str("advice")
        return text.isEmpty ? nil : text
    }
    static func cameraLines(_ camera:Object) -> String {
        return [
            "摄像头 1  \(cameraText(cameraSlot(camera, primary: "first", legacy: "kitchen")))",
            "摄像头 2  \(cameraText(cameraSlot(camera, primary: "second", legacy: "dining")))"
        ].joined(separator:"\n")
    }
    static func lines(_ result:Object) -> String {
        let camera=result.obj("camera")
        let p=result.obj("ping"), ch=result.obj("channels"), h=ch.obj("home"), proxy=ch.obj("proxy"), direct=ch.obj("direct")
        let oc=proxy.yes("running") ? (proxy.yes("ok") ? "通" : "不通") : "未开"
        var rows: [String] = []
        let uplink = result.obj("uplink").str("label")
        if !uplink.isEmpty { rows.append("当前出口  \(uplink)") }
        rows.append("延迟 \(p.str("avg_ms","—")) ms · 抖动 \(p.str("jitter_ms","—")) ms · 丢包 \(p.str("loss_pct","—"))%")
        if !direct.isEmpty { rows.append("公网直连  \(direct.yes("ok") ? "通" : "不通")") }
        rows.append("代理  \(oc)")
        rows.append("回家通道  \(diagnostic(h.obj("channel")))")
        rows.append("家庭服务  \(diagnostic(h.obj("services")))")
        if !camera.isEmpty {
            rows.append("摄像头 1  \(cameraText(cameraSlot(camera, primary: "first", legacy: "kitchen")))")
            rows.append("摄像头 2  \(cameraText(cameraSlot(camera, primary: "second", legacy: "dining")))")
        }
        if let adv = advice(result) { rows.append("参会建议  \(adv)") }
        return rows.joined(separator:"\n")
    }
}
