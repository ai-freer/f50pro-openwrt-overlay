import Foundation

@main struct NotificationTests {
    static func main() {
        func sample(_ extra: Object = [:], card: Int = 1, pool: String = "builtin_pool",
                    day: String = "2026-12-26", busy: Bool = false) -> Snapshot {
            let defaults: Object = ["today_used": 0, "cycle_used": 0, "live": true,
                                    "daily_limit": 100, "monthly_limit": 1000,
                                    "cycle_start": "2026-12-03", "quota_blocked": false,
                                    "daily_over_limit": false, "over_limit": false]
            let item: Object = ["card": card, "pool": pool, "active": true,
                                "usage": defaults.merging(extra, uniquingKeysWith: { _, v in v })]
            return Snapshot(data: ["cards":[item], "active":["card":card], "day_key":day,
                                   "busy":["switching":busy]])
        }
        var seen = UsageNotices()
        let day80: Object = ["today_used":80]
        let day100: Object = ["today_used":100,"daily_over_limit":true]
        let over: Object = ["cycle_used":1100,"over_limit":true]
        let blocked: Object = ["cycle_used":1100,"over_limit":true,"quota_blocked":true]
        precondition(seen.update(sample(["today_used":79,"cycle_used":799])).isEmpty)
        precondition(seen.update(sample(day80)) == ["今日用量已达到 80%"])
        precondition(seen.update(sample(day80,card:2)).isEmpty)
        precondition(seen.update(sample(day80,card:3,pool:"card3")) == ["今日用量已达到 80%"])
        precondition(seen.update(sample(day100)) == ["今日用量已达限额，仅提醒"])
        precondition(seen.update(sample(day100,card:2)).isEmpty)
        precondition(seen.update(sample(day100,day:"2026-12-27")) == ["今日用量已达限额，仅提醒"])
        precondition(seen.update(sample(["cycle_used":800])) == ["本期用量已达到 80%"])
        precondition(seen.update(sample(over)) == ["本期用量已达限额，仅提醒"])
        precondition(seen.update(sample(blocked,card:2)) == ["本期用量已达限额，流量已受限"])
        precondition(seen.update(sample(blocked)).isEmpty)
        precondition(seen.update(sample(over)) == ["已解除流量限制，本期用量仍达限额，仅提醒"])
        precondition(seen.update(sample(over,card:2)).isEmpty)
        let both = blocked.merging(day100, uniquingKeysWith: { _, v in v })
        precondition(seen.update(sample(both)) == ["今日用量已达限额，仅提醒","本期用量已达限额，流量已受限"])
        precondition(seen.update(sample(["cycle_start":"2027-01-03"])) == ["已解除流量限制。"])
        precondition(seen.update(sample(["cycle_used": 10,"over_limit": true])) == ["本期用量已达限额，仅提醒"])
        precondition(seen.update(sample(["cycle_used": 1250, "monthly_limit": 0, "daily_limit":0, "has_plan":false])).isEmpty)
        precondition(seen.update(sample(["today_used": 85, "monthly_limit": 0, "has_plan":false])) == ["今日用量已达到 80%"])
        precondition(seen.update(sample(["cycle_used":1000,"over_limit":true,"live":false])).isEmpty)
        precondition(seen.update(sample(blocked,busy:true)).isEmpty)
        precondition(seen.update(sample(blocked)) == ["本期用量已达限额，流量已受限"])
        precondition(sample().quotaLabel == nil)
        precondition(sample(day100).quotaLabel == "今日用量已达限额，仅提醒")
        precondition(sample(over).quotaLabel == "本期用量已达限额，仅提醒")
        precondition(sample(both).quotaLabel == "本期用量已达限额，流量已受限")
        func thermal(_ t:Object) -> String? { Snapshot(data:["temp":t]).thermalLabel }
        precondition(thermal(["level":"hot","alert_src":"board","board":70,"alert_temp":70,"chip":84,"hottest":84]) == "机身 70°C 过热")
        precondition(thermal(["level":"warm","alert_src":"board","board":61,"hottest":81]) == "机身 61°C 偏热")
        precondition(thermal(["level":"hot","alert_src":"chip","alert_temp":93,"board":61]) == "芯片 93°C 过热")
        precondition(thermal(["level":"hot","alert_src":"board","alert_temp":61,"board":61,"chip":93]) == "芯片 93°C 过热")
        precondition(thermal(["level":"hot","alert_src":"board","hottest":85]) == nil)
        precondition(thermal(["level":"unknown"]) == nil)
        let wifiOnlyOff = Snapshot(data:["uplink":["mode":"wifi_only","kind":"none","wan_up":false,"wifi":["connected":false]]])
        precondition(wifiOnlyOff.offlineAlert(after: 9) == nil)
        precondition(wifiOnlyOff.offlineAlert(after: 10)?.key == "wan_wifi_only")
        let cellDown = Snapshot(data:["uplink":["mode":"cell_first","kind":"none","wan_up":false,"wifi":["connected":false]]])
        precondition(cellDown.offlineAlert(after: 24) == nil)
        precondition(cellDown.offlineAlert(after: 25)?.key == "wan_cell_down")
        let cellOnline = Snapshot(data:["uplink":["mode":"cell_first","kind":"cell","wan_up":true,"wifi":["connected":false]]])
        precondition(cellOnline.offlineAlert(after: 120) == nil)
        let busyOff = Snapshot(data:["busy":["switching":true],"uplink":["mode":"wifi_only","kind":"none","wan_up":false,"wifi":["connected":false]]])
        precondition(busyOff.offlineAlert(after: 120) == nil)
        print("31 quota and temperature checks passed")
    }
}
