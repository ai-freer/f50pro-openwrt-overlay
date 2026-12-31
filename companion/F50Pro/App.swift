import AppKit
import SwiftUI

private final class MenuPanel:NSPanel {
    override var canBecomeKey:Bool {true}
    override var canBecomeMain:Bool {false}
    override func cancelOperation(_ sender:Any?) { orderOut(nil) }
}

@MainActor final class Companion:NSObject,NSApplicationDelegate,NSWindowDelegate {
    private let model=Monitor()
    private lazy var status = NSStatusBar.system.statusItem(withLength:NSStatusItem.variableLength)
    private lazy var web = WebPanel()
    private lazy var panel:MenuPanel = {
        let w=MenuPanel(contentRect:NSRect(x:0,y:0,width:382,height:638),styleMask:[.borderless],backing:.buffered,defer:false)
        w.title="F50 Pro · 快捷面板"
        w.isReleasedWhenClosed=false
        w.isFloatingPanel=true
        w.isOpaque=false
        w.backgroundColor = .clear
        w.hasShadow=true
        w.hidesOnDeactivate=false
        w.level = .popUpMenu
        w.collectionBehavior=[.canJoinAllSpaces,.fullScreenAuxiliary,.transient,.ignoresCycle]
        w.animationBehavior = .none
        let host=NSHostingView(rootView:Dashboard(m:model))
        host.sizingOptions=[]
        host.autoresizingMask=[.width,.height]
        w.contentView=host
        w.delegate=self
        return w
    }()
    private var presenting=false
    private var usbMonitor: F50USBMonitor?
    private var wakeObserver: NSObjectProtocol?
    private lazy var autoExit = DisconnectAutoExitController(
        timeoutSeconds: 30.0,
        isConnected: { attached() || F50USBDetector.isUsbDevicePresent() },
        onTerminate: { NSApp.terminate(nil) }
    )
    func handleUsbEvent() {
        autoExit.evaluate()
        model.refresh()
    }
    func applicationDidFinishLaunching(_ notification:Notification) {
        NSApp.setActivationPolicy(.accessory)
        let menu=NSMenu(), edit=NSMenu(title:"编辑")
        for (name,action,key) in [("剪切","cut:","x"),("复制","copy:","c"),("粘贴","paste:","v"),("全选","selectAll:","a")] {
            edit.addItem(withTitle:name,action:Selector(action),keyEquivalent:key)
        }
        let mainMenu=NSMenu(title:"F50 Pro")
        mainMenu.addItem(withTitle:"退出 F50 Pro",action:#selector(NSApp.terminate(_:)),keyEquivalent:"q")
        menu.addItem(withTitle:"F50 Pro",action:nil,keyEquivalent:"").submenu=mainMenu
        let item=menu.addItem(withTitle:"编辑",action:nil,keyEquivalent:"")
        item.submenu=edit
        NSApp.mainMenu=menu
        status.autosaveName="F50Pro.Monitor"
        status.button?.target=self
        status.button?.action=#selector(toggle)
        // macOS MenuBarAgent draws a title even with imageOnly on some builds.
        // Supply one SF Symbol and one plain title, with a separate stable AX label.
        status.button?.imagePosition = .imageLeading
        status.button?.font = .monospacedDigitSystemFont(ofSize:12.5,weight:.medium)
        status.button?.setAccessibilityLabel("F50 Pro")
        model.changed = { [weak self] in self?.drawStatus() }
        model.openWeb = { [weak self] advanced in
            self?.requestPage(advanced)
        }
        model.onConnectionStateEvaluated = { [weak self] in
            self?.autoExit.evaluate()
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.autoExit.handleSystemWake() }
        }
        usbMonitor = F50USBMonitor { [weak self] in
            self?.handleUsbEvent()
        }
        model.start()
        autoExit.evaluate()
        drawStatus()
        if !UserDefaults.standard.bool(forKey:"welcomePositionedPanel") {
            UserDefaults.standard.set(true,forKey:"welcomePositionedPanel")
            DispatchQueue.main.asyncAfter(deadline:.now()+0.6) { [weak self] in
                guard let self,!self.presenting,!self.panel.isVisible else { return }
                self.show(at:self.status.button?.window?.frame.origin ?? NSEvent.mouseLocation)
            }
        }
    }
    private func requestPage(_ advanced:Bool) {
        guard !presenting else {return}
        presenting=true
        panel.orderOut(nil)
        DispatchQueue.main.async { [weak self] in
            guard let self else {return}
            self.web.open(advanced:advanced)
            self.presenting=false
        }
    }
    func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows flag:Bool)->Bool {
        if !flag && !presenting && !panel.isVisible { requestPage(false) }
        return false
    }
    func applicationDidResignActive(_ notification:Notification) { dismissIfIdle() }
    func windowDidResignKey(_ notification:Notification) {
        guard let w=notification.object as? NSWindow,w === panel else {return}
        DispatchQueue.main.async { [weak self] in
            guard let self,!self.panel.isKeyWindow else {return}
            self.dismissIfIdle()
        }
    }
    private func dismissIfIdle() {
        guard panel.isVisible,panel.attachedSheet==nil,model.asking==nil else {return}
        panel.orderOut(nil)
    }
    func applicationDidChangeScreenParameters(_ notification: Notification) {
        if panel.isVisible { position(at:NSEvent.mouseLocation) }
    }
    @objc func toggle() {
        guard !presenting else {return}
        if panel.isVisible {dismissIfIdle()} else {show(at:NSEvent.mouseLocation)}
    }
    private func position(at point:NSPoint) {
        let screen=NSScreen.screens.first { $0.frame.contains(point) } ?? status.button?.window?.screen ?? NSScreen.main
        guard let screen else {return}
        let top=screen.frame.maxY-max(NSStatusBar.system.thickness,screen.safeAreaInsets.top)
        let rect=Placement.frame(visible:screen.visibleFrame,top:top,anchorX:point.x)
        panel.setFrame(rect,display:true,animate:false)
    }
    private func show(at point:NSPoint) {
        model.refresh()
        position(at:point)
        NSApp.activate(ignoringOtherApps:true)
        panel.makeKeyAndOrderFront(nil)
    }
    func drawStatus() {
        guard let b=status.button else { return }
        let s=model.snapshot
        var text = s?.title ?? "F50"
        if let s {
            if model.useRate { text=s.shortName+" ↓"+(model.speed?.0 ?? "—")+"M" }
            if s.busy || model.activity=="操作中，请稍候" { text=s.shortName+" …" }
            if !s.online { text=s.shortName+" 离线" }
        }
        b.alphaValue=s==nil ? 0.55 : 1
        BarArtwork.update(b,text:text,signal:s?.signal ?? 0,wifi:s?.wifi == true)
    }
}

@MainActor enum BarArtwork {
    static func update(_ b:NSButton,text:String,signal:Double,wifi:Bool) {
        let symbol = NSImage(systemSymbolName:wifi ? "wifi" : "cellularbars",variableValue:signal,accessibilityDescription:nil)?.withSymbolConfiguration(.init(pointSize:13,weight:.medium))
        symbol?.isTemplate=true
        b.image=symbol
        b.title=" "+text
        b.setAccessibilityLabel("F50 Pro")
        b.toolTip="F50 Pro"
    }
}
@main struct F50 {
    @MainActor static func main() {
        let app=NSApplication.shared
        let delegate=Companion()
        app.delegate=delegate
        LaunchdEventConsumer.registerIfLaunchedByLaunchd {
            delegate.handleUsbEvent()
        }
        withExtendedLifetime(delegate) { app.run() }
    }
}
