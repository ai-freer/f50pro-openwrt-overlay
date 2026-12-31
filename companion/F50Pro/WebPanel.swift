import AppKit
import WebKit
import Security

/// The menu-bar account never enters this window. LuCI owns its own WebKit login.
@MainActor final class WebPanel: NSObject, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate, NSToolbarDelegate {
    private final class PanelWindow: NSWindow {
        weak var owner: WebPanel?
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function]) == .command,
               attachedSheet == nil {
                switch event.charactersIgnoringModifiers?.lowercased() {
                case "1": owner?.open(advanced: false)
                case "2": owner?.open(advanced: true)
                case "r": owner?.reload()
                case "w": performClose(nil)
                default: return super.performKeyEquivalent(with: event)
                }
                return true
            }
            return super.performKeyEquivalent(with: event)
        }
    }

    private static let modeID = NSToolbarItem.Identifier("F50PanelMode")
    private static let refreshID = NSToolbarItem.Identifier("F50PanelRefresh")
    private static let home = "/cgi-bin/luci/admin/home"
    private static let dashboard = "/cgi-bin/luci/admin/dashboard"
    private var activeConfig: F50PairingConfig?
    private let window = PanelWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 760),
                                     styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                     backing: .buffered, defer: false)
    private lazy var modes = NSSegmentedControl(labels: ["简洁", "高级"], trackingMode: .selectOne,
                                               target: self, action: #selector(changeMode))
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let overlay = NSStackView()
    private let spinner = NSProgressIndicator()
    private lazy var retry = NSButton(title: "重新连接", target: self, action: #selector(reload))
    private var page: WKWebView?
    private var requestedAdvanced = false
    private var loadingRules = false
    private var identityError = false
    private var shown = false
    private var visiblePageURL: URL?
    private var useHomeOnRetry = false

    override init() {
        super.init()
        window.owner = self
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.title = "F50 Pro"
        window.titlebarAppearsTransparent = false
        window.toolbarStyle = .unified
        window.minSize = NSSize(width: 550, height: 465)
        window.center()
        window.setFrameAutosaveName("F50DevicePanel")
        let bar = NSToolbar(identifier: "F50PanelBar")
        bar.displayMode = .iconOnly
        bar.delegate = self
        bar.centeredItemIdentifiers = [Self.modeID]
        window.toolbar = bar
        modes.setWidth(68, forSegment: 0)
        modes.setWidth(68, forSegment: 1)
        modes.setToolTip("简洁面板  ⌘1", forSegment: 0)
        modes.setToolTip("高级设置  ⌘2", forSegment: 1)

        let content = window.contentView!
        errorLabel.font = .systemFont(ofSize: 14, weight: .medium)
        errorLabel.alignment = .center
        errorLabel.maximumNumberOfLines = 3
        errorLabel.preferredMaxLayoutWidth = 390
        spinner.style = .spinning
        spinner.controlSize = .regular
        overlay.orientation = .vertical
        overlay.spacing = 16
        overlay.alignment = .centerX
        for v in [spinner, errorLabel, retry] { overlay.addArrangedSubview(v) }
        overlay.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(overlay)
        NSLayoutConstraint.activate([overlay.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                                     overlay.centerYAnchor.constraint(equalTo: content.centerYAnchor)])
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.modeID, .flexibleSpace, Self.refreshID]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: id)
        switch id {
        case Self.modeID:
            item.label = "管理模式"
            item.view = modes
        case Self.refreshID:
            item.label = "刷新"
            item.toolTip = "刷新面板  ⌘R"
            item.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "刷新")
            item.target = self
            item.action = #selector(reload)
        default: return nil
        }
        return item
    }

    func open(advanced: Bool) {
        let alreadyThere = shown && page?.isHidden == false && visiblePageURL?.path == (advanced ? Self.dashboard : Self.home)
        requestedAdvanced = advanced
        modes.selectedSegment = advanced ? 1 : 0
        shown = true
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        if !alreadyThere { navigate() }
    }

    @objc private func changeMode() { open(advanced: modes.selectedSegment == 1) }
    @objc private func reload() {
        // Always issue a GET. Never resubmit a login form or a router action.
        navigate(refresh: true)
    }

    func windowWillClose(_ notification: Notification) {
        shown = false
        page?.stopLoading()
        page?.navigationDelegate = nil
        page?.uiDelegate = nil
        page?.removeFromSuperview()
        page = nil
        visiblePageURL = nil
        useHomeOnRetry = false
    }

    private func navigate(refresh: Bool = false) {
        guard shown, !loadingRules else { return }
        identityError = false
        status("正在连接 F50 Pro…", failed: false)
        guard let page else {
            prepareWebView()
            return
        }
        let cfg: F50PairingConfig
        do {
            cfg = try F50Trust.loadConfig()
        } catch {
            status((error as? DeviceFailure)?.localizedDescription ?? DeviceFailure.unpaired.localizedDescription, failed: true)
            return
        }
        activeConfig = cfg
        let path = requestedAdvanced ? Self.dashboard : Self.home
        let base = URL(string: "https://" + cfg.host + path)!
        let url = refresh && !useHomeOnRetry ? visiblePageURL ?? base : base
        useHomeOnRetry = false
        page.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 18))
    }

    private func status(_ message: String, failed: Bool) {
        page?.isHidden = true
        overlay.isHidden = false
        errorLabel.stringValue = message
        retry.isHidden = !failed
        spinner.isHidden = failed
        if failed { spinner.stopAnimation(nil) } else { spinner.startAnimation(nil) }
        window.subtitle = failed ? "连接未完成" : "正在验证设备"
    }

    /// Navigation policy alone does not cover scripts, images or XHR. Keep network
    /// subresources on this appliance too. Compile the policy before the first request.
    private func prepareWebView() {
        let cfg: F50PairingConfig
        do {
            cfg = try F50Trust.loadConfig()
            _ = try F50Trust.anchor(cfg.caURL, rootPin: cfg.rootPin)
        } catch {
            status((error as? DeviceFailure)?.localizedDescription ?? DeviceFailure.wrongCA.localizedDescription, failed: true)
            return
        }
        activeConfig = cfg
        loadingRules = true
        let host = cfg.host.replacingOccurrences(of: ".", with: "[.]")
        let rules = """
        [
          {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
          {"trigger":{"url-filter":"^https://\(host)(:443)?/"},"action":{"type":"ignore-previous-rules"}},
          {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}}
        ]
        """
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "F50LocalOnly-v2-" + cfg.host, encodedContentRuleList: rules) {
            [weak self] list, _ in
            guard let self else { return }
            self.loadingRules = false
            guard self.shown else { return }
            guard let list else {
                self.status("无法启用设备访问限制，已停止加载。", failed: true)
                return
            }
            let config = WKWebViewConfiguration()
            config.userContentController.add(list)
            // Only the embedded LuCI surface gets the compact header. Keep the
            // status, theme and logout controls even as LuCI replaces the view.
            let compact = """
            if (location.origin === 'https://\(cfg.host)' && location.pathname.startsWith('/cgi-bin/luci/admin')) {
              const css = document.createElement('style');
              css.textContent = '.fs-top .fs-mode, .fs-top .fs-brand > b, #f50app-mode {display:none!important} .fs-top .fs-brand span[data-k="sub"] {display:block!important} .fs-top {margin-bottom:12px!important}';
              (document.head || document.documentElement).appendChild(css);
            }
            """
            config.userContentController.addUserScript(WKUserScript(source:compact,injectionTime:.atDocumentEnd,forMainFrameOnly:true,in:.defaultClient))
            config.preferences.javaScriptCanOpenWindowsAutomatically = false
            config.websiteDataStore = .default()
            let content = self.window.contentView!
            let web = WKWebView(frame: content.bounds, configuration: config)
            web.autoresizingMask = [.width, .height]
            web.navigationDelegate = self
            web.uiDelegate = self
            web.isHidden = true
            content.addSubview(web, positioned: .below, relativeTo: self.overlay)
            self.page = web
            self.navigate()
        }
    }

    static func allows(_ url: URL?, host: String) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", url.host == host,
              (url.port ?? 443) == 443, url.user == nil, url.password == nil else { return false }
        return true
    }

    func webView(_ web: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let host = activeConfig?.host, Self.allows(action.request.url, host: host), action.targetFrame != nil else {
            decisionHandler(.cancel)
            if action.targetFrame == nil, let host = activeConfig?.host, Self.allows(action.request.url, host: host), action.request.httpMethod == "GET" {
                web.load(action.request)
            } else if action.targetFrame?.isMainFrame != false {
                if web.isHidden {
                    useHomeOnRetry = true
                    status("已阻止跳转至非设备地址。", failed: true)
                } else {
                    window.subtitle = "已阻止非设备地址"
                }
            }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ web: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        guard let host = activeConfig?.host, Self.allows(response.response.url, host: host), response.canShowMIMEType else {
            decisionHandler(.cancel)
            if response.isForMainFrame { status("该页面无法在设备面板中打开。", failed: true) }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ web: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard let cfg = activeConfig,
              space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              space.host == cfg.host, space.protocol == "https", space.port == 443,
              let trust = space.serverTrust,
              let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
              let ca = try? F50Trust.anchor(cfg.caURL, rootPin: cfg.rootPin),
              F50Trust.accepts(leaf, ca: ca, rootPin: cfg.rootPin, leafPin: cfg.leafPin, ip: cfg.host) else {
            identityError = true
            status(DeviceFailure.identity.localizedDescription, failed: true)
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func webView(_ web: WKWebView, didFinish navigation: WKNavigation!) {
        guard let url = web.url, let host = activeConfig?.host, Self.allows(url, host: host), !identityError else { return }
        visiblePageURL = url
        let path = url.path
        if path.hasPrefix("/cgi-bin/luci/admin/") {
            requestedAdvanced = path != Self.home
            modes.selectedSegment = requestedAdvanced ? 1 : 0
        }
        spinner.stopAnimation(nil)
        overlay.isHidden = true
        web.isHidden = false
        window.subtitle = host
        window.makeFirstResponder(web)
    }

    func webView(_ web: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed(error)
    }
    func webView(_ web: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed(error)
    }
    private func failed(_ error: Error) {
        let e = error as NSError
        guard shown, !identityError, !(e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled),
              !(e.domain == "WebKitErrorDomain" && e.code == 102) else { return }
        useHomeOnRetry = true
        status("无法打开 F50 Pro，请检查 Wi-Fi 或 USB 连接。", failed: true)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        useHomeOnRetry = true
        status("页面已停止运行，请重新连接。", failed: true)
    }

    // LuCI relies on these dialogs for confirmation. Never accept one implicitly.
    private func dialog(_ message: String, frame: WKFrameInfo, cancel: Bool,
                        input: NSTextField? = nil, completion: @escaping (Bool) -> Void) {
        guard shown, let host = activeConfig?.host, Self.allows(frame.request.url, host: host), window.attachedSheet == nil else {
            completion(false)
            return
        }
        let alert = NSAlert()
        alert.messageText = "F50 Pro"
        alert.informativeText = message
        alert.accessoryView = input
        alert.addButton(withTitle: "确定")
        if cancel { alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}" }
        alert.beginSheetModal(for: window) { result in completion(result == .alertFirstButtonReturn) }
        if let input { alert.window.makeFirstResponder(input) }
    }

    func webView(_ web: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        dialog(message, frame: frame, cancel: false) { _ in completionHandler() }
    }
    func webView(_ web: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        dialog(message, frame: frame, cancel: true, completion: completionHandler)
    }
    func webView(_ web: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 26))
        input.stringValue = defaultText ?? ""
        dialog(prompt, frame: frame, cancel: true, input: input) { ok in completionHandler(ok ? input.stringValue : nil) }
    }
}
