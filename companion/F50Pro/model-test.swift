import Foundation
@main struct Tests {
    static func main() async throws {
        let a:Object=["card":1,"name":"中国电信","registered":true,"bars":3,"rsrp":-83.90000000001]
        let cs:[Object]=[["card":1,"active":true,"usage":["today_used":1581906691]],["card":2,"status":"unregistered","valid":false],["card":3,"name":"外置","valid":true],["card":4,"empty":true]]
        func sample(_ n:Int,_ w:String="cell") -> Snapshot {
            Snapshot(data:["active":a,"cards":cs,"uplink":["kind":w,"mode":"cell_first","wan_up":true,"counters":["device":"a","ts":n,"rx":n*125000,"tx":n*500000]]])
        }
        let s=sample(10)
        precondition(s.title=="电信 1.6G" && s.signal==0.75 && s.online)
        precondition(s.cards[1].state=="上次未注册" && s.cards[2].available && !s.cards[3].available)
        precondition(s.rate(since:sample(9))?.0=="1.0" && s.rate(since:sample(9))?.1=="4.0")
        precondition(s.rate(since:sample(12))==nil && s.rate(since:sample(9,"wifi"))==nil)
        precondition(Intent.card(s.cards[2]).allowed(s) && !Intent.card(s.cards[0]).allowed(s))
        precondition(!Intent.route("wifi_first").allowed(s) && Intent.route("cell_only").allowed(s))
        precondition(!Intent.service("fake",true).allowed(s) && !Intent.card(s.cards[2]).matches(s))
        precondition(s.measure("rsrp")=="-83.9 dBm")
        precondition(s.cellularStatus=="使用中")
        precondition(sample(9,"wifi").cellularStatus=="蜂窝待机")
        precondition(Snapshot(data:["active":a]).cardNotice.contains("尚未连通"))
        precondition(Snapshot(data:[:]).cardNotice.contains("尚未确认"))
        precondition(SIM(data:["last_probe":"searching","valid":true,"card":3]).state=="上次搜网中")
        print("13 model groups passed")
        func checkText(_ c:Object,_ s:Object)->String {
            NetworkCheck.lines(["channels":["home":["channel":c,"services":s]]])
        }
        let up:Object=["ok":true,"reason":"ok","text":"通"]
        let some:Object=["ok":false,"reason":"partial","text":"内网站点 5/6 页可用 · 节点 B 拒绝访问 403"]
        precondition(checkText(up,some).contains("回家通道  通\n家庭服务  内网站点 5/6 页可用 · 节点 B 拒绝访问 403"))
        precondition(checkText([:],[:]).contains("回家通道  未验证\n家庭服务  未验证"))
        precondition(NetworkCheck.diagnostic(["ok":false,"reason":"ok","text":"通"])=="未验证")
        precondition(NetworkCheck.diagnostic(["reason":"skipped","text":"未检测 · DNS 失败"])=="未检测 · DNS 失败")
        print("4 network check cases passed")
        let frame:Object=["ok":true,"reason":"ok","width":1920,"height":1080,"ms":9250,"text":"首帧 9.3 秒 · 1920×1080"]
        let pending:Object=["reason":"pending","ok":false,"text":"检测中…"]
        let job:Object=["id":"a","done":false,"first":frame,"second":pending]
        let initial:Object=["camera":job]
        precondition(NetworkCheck.cameraText(up)=="未验证")
        precondition(NetworkCheck.cameraText(frame)==frame.str("text"))
        let stale=NetworkCheck.update(initial,["id":"b","done":true])
        precondition(!stale.obj("camera").yes("done"))
        let expired=NetworkCheck.update(initial,[:],expired:true)
        precondition(expired.obj("camera").yes("done") && NetworkCheck.lines(expired).contains("摄像头 2  连接超时"))
        precondition(NetworkCheck.lines(expired).contains("摄像头 1  首帧 9.3 秒 · 1920×1080"))
        let final=NetworkCheck.update(initial,["id":"a","done":true,"second":frame,"first":frame])
        precondition(final.obj("camera").yes("done") && NetworkCheck.lines(final).contains("摄像头 2  首帧"))
        // Legacy kitchen/dining key compatibility
        let legacyInitial:Object=["camera":["id":"l","done":false,"kitchen":frame,"dining":pending]]
        let legacyExpired=NetworkCheck.update(legacyInitial,[:],expired:true)
        precondition(legacyExpired.obj("camera").yes("done") && NetworkCheck.lines(legacyExpired).contains("摄像头 2  连接超时"))
        precondition(NetworkCheck.lines(legacyExpired).contains("摄像头 1  首帧 9.3 秒 · 1920×1080"))
        // R03: direct HTTPS failure vetoes optimistic ping advice; uplink label displayed
        let vetoed = NetworkCheck.lines([
            "uplink": ["label": "Wi-Fi 中继（Office）"],
            "ping": ["avg_ms": 10, "jitter_ms": 1, "loss_pct": 0, "advice": "良好：适合视频会议"],
            "channels": ["direct": ["ok": false, "http_code": "000"], "home": ["channel": up, "services": some]]
        ])
        precondition(vetoed.contains("当前出口  Wi-Fi 中继（Office）"))
        precondition(vetoed.contains("公网直连  不通"))
        precondition(!vetoed.contains("适合视频会议") && vetoed.contains("不建议视频会议"))
        precondition(!vetoed.contains("摄像头 1") && !vetoed.contains("摄像头 2"))
        // R05: forbid wifi_only when upstream Wi-Fi is not connected; allow wifi_first when ssid exists
        let disconnWifi = Snapshot(data: ["uplink": ["mode": "cell_first", "wifi": ["ssid": "Hotel", "connected": false]]])
        precondition(!Intent.route("wifi_only").allowed(disconnWifi))
        precondition(Intent.route("wifi_first").allowed(disconnWifi))
        let connWifi = Snapshot(data: ["uplink": ["mode": "cell_first", "wifi": ["ssid": "Hotel", "connected": true]]])
        precondition(Intent.route("wifi_only").allowed(connWifi))
        // S04: least-privilege RPC method allowlist matches f50app.json
        precondition(DeviceAPI.allowedMethods == Set(["summary", "switch_card", "switch_status", "route_mode", "service", "netcheck", "cameracheck"]))
        precondition(Snapshot.modeName("cell_only") == "仅流量卡 (cell_only)")
        precondition(Intent.route("wifi_first").title == "切换为「Wi-Fi 中继优先 (wifi_first)」？")
        print("6 camera + red-team regression tests passed")
        if CommandLine.arguments.contains("--live") {
            precondition(attached())
            let api=DeviceAPI()
            let first=Snapshot(data:try await api.call("summary"))
            try await Task.sleep(for:.seconds(3))
            let second=Snapshot(data:try await api.call("summary"))
            precondition(first.cards.count==4 && second.rate(since:first) != nil)
            precondition(second.current != nil && second.signal >= 0 && second.signal <= 1)
            print("Live data + rates",second.up.str("kind"),second.title,second.signal)
        }
    }
}
