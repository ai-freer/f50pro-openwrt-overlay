import SwiftUI
import UserNotifications
import Network

@MainActor final class Monitor: ObservableObject {
    @Published var snapshot: Snapshot?
    @Published var updated: Date?
    @Published var speed:(String,String)?
    @Published var activity = ""
    @Published var failure = ""
    @Published var message = ""
    @Published var check = ""
    @Published var checked:Date?
    @Published var cameraCheck = ""
    @Published var cameraChecked:Date?
    @Published var asking:Intent?
    @Published var showClients = false
    @Published var useRate = UserDefaults.standard.bool(forKey:"showRate") {
        didSet { UserDefaults.standard.set(useRate,forKey:"showRate"); changed() }
    }
    @Published var alerts = UserDefaults.standard.bool(forKey:"notify") {
        didSet { UserDefaults.standard.set(alerts,forKey:"notify") }
    }
    var changed: () -> Void = {}
    var openWeb: (Bool) -> Void = { _ in }
    var onConnectionStateEvaluated: () -> Void = {}
    private let path = NWPathMonitor()
    private let api = DeviceAPI()
    private let clashHealer = ClashTunHealer()
    private var ticker:Timer?
    private var fastRetry:Task<Void, Never>?
    private var tunRetryTask:Task<Void, Never>?
    private var needsTunCheck = true
    private var offlineSince:Date?
    private var seen = Set<String>()
    private var usageNotices = UsageNotices()
    var disabled:Bool { !activity.isEmpty || snapshot?.busy != false }
    func start() {
        path.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in
                self?.needsTunCheck = true
                self?.onConnectionStateEvaluated()
                self?.refresh()
            }
        }
        path.start(queue:DispatchQueue(label:"F50.path"))
        ticker = Timer.scheduledTimer(withTimeInterval:30,repeats:true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        ticker?.tolerance = 2
        NSWorkspace.shared.notificationCenter.addObserver(forName:NSWorkspace.didWakeNotification,object:nil,queue:.main) { [weak self] _ in
            Task { @MainActor in
                self?.needsTunCheck = true
                self?.onConnectionStateEvaluated()
                self?.refresh()
            }
        }
        refresh()
    }
    func requestAlerts(_ on:Bool) {
        if !on { alerts=false; return }
        Task {
            alerts = (try? await UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound])) == true
            if !alerts { message = "未获得通知权限，可在系统设置中开启。" }
        }
    }
    private func notify(_ text:String) {
        guard alerts else { return }
        let item = UNMutableNotificationContent()
        item.title = "F50 Pro"; item.body = text
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier:UUID().uuidString,content:item,trigger:nil),withCompletionHandler:nil)
    }
    private func notices(_ s:Snapshot) {
        guard alerts && !s.busy else { return }
        func once(_ k:String,_ condition:Bool,_ text:String) {
            if !condition { seen.remove(k) }
            else if seen.insert(k).inserted { notify(text) }
        }
        for notice in usageNotices.update(s) { notify(notice) }
        let heat = s.thermalLabel
        once("heat",s.temperature.str("level") == "hot" && heat != nil,(heat ?? "")+"，请注意散热。")
        once("roam",s.active.yes("roaming"),"当前 SIM 正在漫游。")
        if s.online {
            offlineSince = nil
            seen.remove("wan"); seen.remove("wan_wifi_only"); seen.remove("wan_cell_down")
        } else {
            if offlineSince == nil { offlineSince = Date() }
            if let alert = s.offlineAlert(after: Date().timeIntervalSince(offlineSince!)) {
                once(alert.key, true, alert.text)
            }
        }
    }
    private func clear(_ text:String) {
        fastRetry?.cancel(); fastRetry = nil
        tunRetryTask?.cancel(); tunRetryTask = nil
        needsTunCheck = true
        Task { await clashHealer.resetEpisode() }
        snapshot=nil; updated=nil; speed=nil; offlineSince=nil; failure=text
        asking=nil; check=""; cameraCheck=""; cameraChecked=nil; changed(); onConnectionStateEvaluated()
    }
    private func read() async throws -> Snapshot {
        guard attached() else { throw DeviceFailure.offline }
        let s = Snapshot(data:try await api.call("summary"))
        guard s.data.yes("ok"),s.data["v"] as? Int == 1, Set(s.cards.map(\.id)) == Set(1...4),s.cards.count == 4 else { throw DeviceFailure.malformed }
        guard attached() else { throw DeviceFailure.offline }
        return s
    }
    private func triggerClashHeal(reason:String, uptime:Double?) {
        Task { [weak self] in
            guard let self else { return }
            let outcome = await self.clashHealer.checkAndHealIfNeeded(reason: reason)
            await MainActor.run {
                switch outcome {
                case .healed(_, let verified):
                    self.message = verified ? "已自动重载本机 Clash TUN 并恢复联网。" : "已自动重载本机 Clash TUN，正在等待上游就绪。"
                    if !verified {
                        self.scheduleTunRetry(after: 8, reason: "post_heal_retry")
                    }
                case .skipped("not_f50_gateway"):
                    if let u = uptime, u < 90 {
                        self.scheduleTunRetry(after: 6, reason: "boot_route_wait")
                    }
                default:
                    break
                }
            }
        }
    }
    private func scheduleTunRetry(after seconds:Double, reason:String) {
        tunRetryTask?.cancel()
        tunRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, let s = self.snapshot, s.online, !s.busy else { return }
                self.triggerClashHeal(reason: reason, uptime: s.uptime)
            }
        }
    }
    private func publish(_ s:Snapshot) {
        let prev = snapshot
        fastRetry?.cancel(); fastRetry = nil
        speed=s.rate(since:snapshot); snapshot=s; updated=Date(); failure=""
        notices(s); changed(); onConnectionStateEvaluated()
        let becameOnline = (prev == nil || prev?.online == false) && s.online
        let rebooted = prev != nil && (s.uptime ?? 0) + 5 < (prev?.uptime ?? 0)
        if s.online && !s.busy && (becameOnline || rebooted || needsTunCheck) {
            needsTunCheck = false
            let why = rebooted ? "device_reboot" : becameOnline ? "became_online" : "path_change"
            triggerClashHeal(reason: why, uptime: s.uptime)
        }
        if !s.online && attached() {
            fastRetry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard !Task.isCancelled else { return }
                await MainActor.run { self?.refresh() }
            }
        }
    }
    func refresh() {
        onConnectionStateEvaluated()
        guard activity.isEmpty else { return }
        guard attached() else { clear("连接 F50 的 Wi-Fi 或 USB 后自动刷新。"); return }
        activity="刷新中"
        Task {
            defer { activity="" }
            do { publish(try await read()) } catch { clear(error.localizedDescription) }
        }
    }
    func testNetwork() {
        guard !disabled,attached() else { return }
        activity="正在检查网络"; check=""; message=""
        Task {
            defer { activity=""; refresh() }
            do {
                let r=try await api.call("netcheck",timeout:25)
                guard r.yes("ok") else { throw DeviceFailure.malformed }
                checked = Date()
                check=NetworkCheck.lines(r)
            } catch { message="体检未完成。"+error.localizedDescription }
        }
    }
    func testCamera() {
        guard !disabled,attached() else { return }
        activity="检查摄像头首帧"; cameraCheck=""; message=""
        Task {
            defer { activity=""; refresh() }
            do {
                var r=try await api.call("cameracheck",timeout:15)
                guard r.yes("ok") else { throw DeviceFailure.malformed }
                cameraChecked = Date()
                cameraCheck=NetworkCheck.cameraLines(r.obj("camera"))
                let deadline=Date().addingTimeInterval(32)
                while !r.obj("camera").yes("done") && !r.obj("camera").str("id").isEmpty {
                    try await Task.sleep(for:.seconds(2))
                    guard attached() else { clear("连接 F50 后重试。"); return }
                    var next:Object=[:]
                    if Date()<deadline {
                        do { next=try await api.call("summary",timeout:5).obj("camera") }
                        catch {
                            r=NetworkCheck.update(r,[:],expired:true)
                            cameraCheck=NetworkCheck.cameraLines(r.obj("camera"))
                            message="摄像头结果读取失败。"+error.localizedDescription
                            return
                        }
                    }
                    r=NetworkCheck.update(r,next,expired:Date()>=deadline)
                    cameraCheck=NetworkCheck.cameraLines(r.obj("camera"))
                }
            } catch { message="摄像头检测未完成。"+error.localizedDescription }
        }
    }
    private func submit(_ op:Intent) async throws {
        let result:Object
        switch op {
        case .card(let c):
            result=try await api.call("switch_card",["card":c.id],timeout:30)
            guard !result.yes("already") else { return }
            guard result.yes("ok"), !result.str("id").isEmpty else { throw OperationError.rejected }
            let end=Date().addingTimeInterval(150)
            while Date()<end {
                try await Task.sleep(for:.seconds(2))
                do {
                    let st = try await api.call("switch_status",["id":result.str("id")],timeout:10)
                    if st.str("state")=="error" { throw OperationError.failed }
                    if st.str("state")=="done" {
                        guard st.yes("ok") else { throw OperationError.failed }
                        return
                    }
                } catch DeviceFailure.offline { continue } catch DeviceFailure.timedOut { continue }
            }
            throw OperationError.unknown
        case .route(let m): result=try await api.call("route_mode",["mode":m],timeout:35)
        case .service(let n,let on): result=try await api.call("service",["name":n,"on":on],timeout:20)
        }
        guard result.yes("ok") else { throw OperationError.rejected }
    }
    func apply(_ op:Intent) {
        guard !disabled,let before=snapshot,op.allowed(before) else { message="状态已变化，请刷新后重试。";return }
        activity="正在确认设备状态"; message=""; check=""
        Task {
            defer { activity=""; changed() }
            do {
                let live=try await read()
                guard op.allowed(live),live.current?.id==before.current?.id,live.mode==before.mode else { throw OperationError.changed }
                activity="操作中，请稍候"; changed()
                try await submit(op)
                activity="正在回读"
                for attempt in 0..<6 {
                    try await Task.sleep(for:.seconds(2))
                    let s=try await read()
                    publish(s)
                    if op.matches(s) {
                        if case .card = op {
                            if attempt < 5 && (!s.active.yes("registered") || !s.up.yes("wan_up")) { continue }
                            message=s.cardNotice
                            if s.online { triggerClashHeal(reason: "intent_applied", uptime: s.uptime) }
                        } else if case .route = op {
                            if attempt < 5 && !s.online { continue }
                            message=s.online ? "已回读确认，设置已生效且网络已连通。" : "模式已切换，但当前出口尚未联网，请留意或切回可用线路。"
                            if s.online { triggerClashHeal(reason: "intent_applied", uptime: s.uptime) }
                        } else { message="已回读确认，设置已生效。" }
                        notify(message)
                        return
                    }
                }
                throw OperationError.unknown
            } catch {
                message=(error as? OperationError)?.localizedDescription ?? "未确认结果，请勿重复提交。"+error.localizedDescription
                notify(message)
                do { publish(try await read()) } catch { clear(error.localizedDescription) }
            }
        }
    }
}
enum OperationError:String, LocalizedError {
    case rejected="设备未接受操作，请查看管理面板。"
    case failed="切换失败，请核对当前卡位和网络。"
    case changed="设备状态已变化，未提交操作。"
    case unknown="暂未确认操作结果，请勿重复提交。"
    var errorDescription:String? { rawValue }
}
