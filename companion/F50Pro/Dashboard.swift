import SwiftUI

private let accent = Color.accentColor
private let mint = Color(red:0.05,green:0.65,blue:0.51)
extension View {
    func surface() -> some View {
        padding(12).background(.background.opacity(0.72),in:RoundedRectangle(cornerRadius:15))
            .overlay(RoundedRectangle(cornerRadius:15).stroke(.primary.opacity(0.065)))
    }
}
struct Dashboard:View {
    @ObservedObject var m:Monitor
    @State private var detail=false
    var body:some View {
        VStack(spacing:10) {
            HStack(spacing:8) {
                Image(systemName:"personalhotspot").font(.system(size:17,weight:.bold)).foregroundStyle(accent)
                Text("F50 Pro").font(.system(size:15,weight:.bold))
                Spacer()
                if !m.activity.isEmpty { ProgressView().controlSize(.small);Text(m.activity).font(.caption) }
                else if let t=m.updated { Text(t,style:.time).font(.caption).foregroundStyle(.secondary) }
                Button { m.refresh() } label: { Image(systemName:"arrow.clockwise") }.help("刷新").disabled(!m.activity.isEmpty)
                Menu {
                    Toggle("菜单栏显示下载速率",isOn:$m.useRate)
                    Toggle("桌面提醒",isOn:Binding(get:{m.alerts},set:m.requestAlerts))
                    Divider()
                    Button("退出 F50 Pro") { NSApp.terminate(nil) }.keyboardShortcut("q")
                } label:{ Image(systemName:"ellipsis.circle") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }.buttonStyle(.plain).padding(.horizontal,4).frame(height:22)
            if let s=m.snapshot {
                ScrollView {
                    VStack(spacing:10) {
                        hero(s)
                        if let dt=m.checked,Date().timeIntervalSince(dt)<600,!m.check.isEmpty {
                            Text("上次体检  "+dt.formatted(date:.omitted,time:.shortened)+" · 从 F50 检测\n"+m.check)
                                .font(.caption).lineSpacing(3).fixedSize(horizontal:false,vertical:true).frame(maxWidth:.infinity,alignment:.leading).surface()
                        }
                        if let dt=m.cameraChecked,Date().timeIntervalSince(dt)<600,!m.cameraCheck.isEmpty {
                            Text("摄像头检测  "+dt.formatted(date:.omitted,time:.shortened)+" · 按需拉流\n"+m.cameraCheck)
                                .font(.caption).lineSpacing(3).fixedSize(horizontal:false,vertical:true).frame(maxWidth:.infinity,alignment:.leading).surface()
                        }
                        Picker("",selection:$detail) {
                            Text("上网卡").tag(false)
                            Text("网络与设备").tag(true)
                        }.pickerStyle(.segmented).labelsHidden()
                        if detail { diagnostics(s) } else { sims(s) }
                        controls(s)

                    }.padding(1)
                }.scrollBounceBehavior(.basedOnSize)
            } else {
                Spacer()
                Image(systemName:m.failure.isEmpty ? "personalhotspot" : "antenna.radiowaves.left.and.right.slash")
                    .font(.system(size:34)).foregroundStyle(.secondary)
                Text(m.failure.isEmpty ? "正在连接" : "暂未连接").font(.headline)
                Text(m.failure).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("重新连接") { m.refresh() }.disabled(!m.activity.isEmpty)
                Spacer()
            }
            if !m.message.isEmpty {
                HStack {
                    Text(m.message).font(.caption).fixedSize(horizontal:false,vertical:true)
                    Spacer();Button {m.message=""} label:{Image(systemName:"xmark.circle.fill")}.buttonStyle(.plain)
                }.foregroundStyle(.secondary)
            }
            HStack {
                Button { m.testNetwork() } label: { Label("网络体检",systemImage:"waveform.path.ecg") }.disabled(m.disabled).help("低流量检查当前出口、公网、代理和内网服务")
                Button { m.testCamera() } label: { Label("摄像头",systemImage:"video") }.disabled(m.disabled).help("按需拉取两路摄像头首帧，最多约 3 MiB")
                Spacer()
                Button("高级设置"){m.openWeb(true)}.keyboardShortcut("2").disabled(m.snapshot==nil)
                Button("打开面板"){m.openWeb(false)}.buttonStyle(.borderedProminent).keyboardShortcut("1").disabled(m.snapshot==nil)
            }.controlSize(.regular).buttonStyle(.bordered)
        }.padding(14).frame(maxWidth:.infinity,maxHeight:.infinity)
            .background(LinearGradient(colors:[accent.opacity(0.105),Color.primary.opacity(0.025)],startPoint:.topLeading,endPoint:.bottomTrailing))
            .background(Color(nsColor:.windowBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius:18))
            .overlay(RoundedRectangle(cornerRadius:18).strokeBorder(.primary.opacity(0.14)))
            .alert(item:$m.asking) { op in
                Alert(title:Text(op.title),message:Text(op.detail),primaryButton:.destructive(Text("确认")){m.apply(op)},secondaryButton:.cancel(Text("取消")))
            }
    }
    private func hero(_ s:Snapshot) -> some View {
        let temp=s.temperature
        let level=temp.str("level")
        let tint:Color = level=="hot" ? .red : level=="warm" ? .orange : .secondary
        let u=s.usage
        return VStack(alignment:.leading,spacing:12) {
            HStack {
                VStack(alignment:.leading,spacing:4) {
                    Text(s.active.str("name",s.current?.name ?? "未选卡")).font(.system(size:21,weight:.bold)).lineLimit(1)
                    HStack(spacing:5) {
                        Image(systemName:s.wifi ? "wifi" : "cellularbars",variableValue:s.signal)
                            .foregroundStyle(s.online ? mint : .orange)
                        Text(s.online ? s.network : "未联网 · "+s.network).lineLimit(1).minimumScaleFactor(0.8)
                        if s.active.yes("roaming") { Text("漫游").foregroundStyle(.orange) }
                    }.font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let heat = s.thermalLabel {
                    Label(heat,systemImage:"thermometer.medium")
                        .font(.caption.weight(.semibold)).foregroundStyle(tint).padding(.vertical,5).padding(.horizontal,8).background(tint.opacity(0.10),in:Capsule())
                        .help("机身 "+temp.str("board","—")+"°C · 芯片 "+temp.str("chip","—")+"°C")
                }
            }
            HStack(spacing:9) {
                metric("下载",m.speed?.0 ?? "—","Mbps","arrow.down")
                Divider().frame(height:29)
                metric("上传",m.speed?.1 ?? "—","Mbps","arrow.up")
                Divider().frame(height:29)
                Button {detail=true} label:{metric("连接设备",String(s.clients.count),"台","laptopcomputer.and.iphone")}.buttonStyle(.plain)
            }
            meter(s.wifi ? "今日 · 流量卡" : "今日",u.num("today_used"),u.num("daily_limit"),accent)
            meter("本期"+(!u.yes("has_plan") || u.str("cycle_end").isEmpty ? "" : " · "+String(u.str("cycle_end").suffix(5))+" 重置"),u.num("cycle_used"),u.num("monthly_limit"),mint)
            if let quota = s.quotaLabel {
                Text(quota).font(.caption).foregroundStyle(.orange)
            }
        }.surface()
    }
    private func metric(_ label:String,_ value:String,_ unit:String,_ icon:String) -> some View {
        VStack(alignment:.leading,spacing:3) {
            Label(label,systemImage:icon).font(.caption).foregroundStyle(.secondary)
            HStack(alignment:.firstTextBaseline,spacing:3) {
                Text(value).font(.system(size:18,weight:.semibold,design:.rounded)).monospacedDigit()
                Text(unit).font(.system(size:10)).foregroundStyle(.secondary)
            }.lineLimit(1).minimumScaleFactor(0.7)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
    private func meter(_ title:String,_ value:Double?,_ limit:Double?,_ tint:Color) -> some View {
        VStack(spacing:5) {
            HStack {
                Text(title).foregroundStyle(.secondary)
                Spacer()
                Text(bytes(value)).fontWeight(.semibold)
                if let l=limit,l>0 {Text("/ "+bytes(l)).foregroundStyle(.secondary)}
            }.font(.system(size:12)).monospacedDigit()
            if let n=value,let l=limit,l>0 {
                let ratio=min(1,max(0,n/l))
                GeometryReader { g in
                    Capsule().fill(.secondary.opacity(0.12)).overlay(alignment:.leading) {
                        Capsule().fill(ratio>=0.8 ? Color.orange : tint).frame(width:g.size.width*ratio)
                    }
                }.frame(height:5)
            }
        }
    }
    private func sims(_ s:Snapshot) -> some View {
        VStack(spacing:7) {
            ForEach([1,2],id:\.self) { channel in
                if channel==2 { Divider() }
                HStack {
                    Text("通道 \(channel)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    if channel==1 {Text(s.busy ? "设备忙碌" : "同通道二选一").font(.caption2).foregroundStyle(.secondary)}
                }
                ForEach(s.cards.filter { $0.data["channel"] as? Int == channel }) { c in
                    HStack(spacing:7) {
                        Image(systemName:c.active ? "checkmark.circle.fill" : "simcard").frame(width:16)
                            .foregroundStyle(c.active ? mint : .secondary)
                        Text(c.empty ? c.position : c.name).fontWeight(c.active ? .semibold : .regular).lineLimit(1)
                        if c.name != c.position && !c.empty {Text(c.position).font(.caption).foregroundStyle(.secondary)}
                        Spacer(minLength:2)
                        Text(c.active ? s.cellularStatus : c.state).font(.caption).foregroundStyle(c.active ? (s.active.yes("registered") && s.up.yes("wan_up") ? mint : .orange) : .secondary).lineLimit(1).minimumScaleFactor(0.8)
                        if !c.empty && !c.active && !c.data.yes("vowifi_protected") && !c.data.yes("valid") {
                            Button("去检测"){m.openWeb(true)}.controlSize(.small).disabled(m.disabled).help("前往高级面板的「检测有效卡」。检测可能临时断网，完成后返回刷新。")
                        }
                        if c.available { Button("切换"){ m.asking = .card(c) }.controlSize(.small).disabled(m.disabled) }
                    }.frame(height:21).help((c.data.yes("pool_shared") ? "内置共享 · " : "")+"本期 "+bytes(c.usage.num("cycle_used"))+((c.usage.num("monthly_limit") ?? 0)>0 ? " / "+bytes(c.usage.num("monthly_limit")) : ""))
                }
            }
        }.surface()
    }
    private func diagnostics(_ s:Snapshot) -> some View {
        VStack(alignment:.leading,spacing:9) {
            HStack {
                Text("蜂窝信号").bold();Spacer()
                Text(s.active.str("rat")+" · Band "+s.active.str("band","—")).foregroundStyle(.secondary)
            }
            HStack {
                ForEach(["rsrp","rsrq","sinr"],id:\.self) { key in
                    VStack(alignment:.leading) {
                        Text(key.uppercased()).font(.caption).foregroundStyle(.secondary)
                        Text(s.measure(key)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                    }.frame(maxWidth:.infinity,alignment:.leading)
                }
            }
            Divider()
            Text("连接设备 · \(s.clients.count)").bold()
            ForEach(Array(s.clients.enumerated()),id:\.offset) { _,c in
                HStack {
                    Image(systemName:c.str("via")=="wifi" ? "wifi" : "cable.connector")
                    Text(c.str("name","未命名")).lineLimit(1)
                    Spacer();Text(c.str("ip")).foregroundStyle(.secondary)
                }.font(.caption)
            }
            if s.clients.isEmpty { Text("暂无活跃设备").foregroundStyle(.secondary) }
            Divider()
            Text("机身 "+s.temperature.str("board","—")+"°C  ·  芯片 "+s.temperature.str("chip","—")+"°C").font(.caption).foregroundStyle(.secondary)
        }.surface()
    }
    private func controls(_ s:Snapshot) -> some View {
        let modeOK=["wifi_only","cell_only","wifi_first","cell_first"].contains(s.mode)
        return VStack(spacing:8) {
            HStack {
                Text("当前模式").foregroundStyle(.secondary)
                Spacer()
                Text(modeOK ? s.modeLabel : "未知").foregroundStyle(.secondary)
            }.font(.caption)
            HStack {
                Text("上网方式")
                Spacer()
                Menu {
                    Button("流量卡"){ m.asking = .route(s.auto ? "cell_first" : "cell_only") }.disabled(!s.wifiFirst)
                    Button("Wi-Fi 中继"){ m.asking = .route(s.auto ? "wifi_first" : "wifi_only") }.disabled(s.wifiFirst || s.up.obj("wifi").str("ssid").isEmpty)
                } label:{Text(!modeOK ? "未知" : s.wifiFirst ? "Wi-Fi 中继" : "流量卡")}.frame(width:125).disabled(!modeOK)
            }
            HStack {
                Text("断线自动切换")
                Spacer()
                Toggle("断线自动切换",isOn:Binding(get:{s.auto},set:{ on in m.asking = .route((s.wifiFirst ? "wifi" : "cell")+(on ? "_first" : "_only"))})).labelsHidden().disabled(!modeOK || (s.wifiFirst && s.auto && !s.up.obj("wifi").yes("connected")))
            }
            ForEach(["tailscale","openclash"],id:\.self) { key in
                HStack {
                    Text(key=="tailscale" ? "回家" : "代理")
                    Text((key=="tailscale" ? "Tailscale" : "OpenClash")+(s.running(key) ? " 运行中" : s.enabled(key) ? " 已启用，未运行" : " 已关闭")).foregroundStyle(.secondary).font(.caption)
                    Spacer()
                    Toggle(key=="tailscale" ? "回家" : "代理",isOn:Binding(get:{s.enabled(key)},set:{m.asking = .service(key,$0)})).labelsHidden()
                }
            }
        }.toggleStyle(.switch).controlSize(.small).font(.system(size:13)).disabled(m.disabled).surface()
    }
}
