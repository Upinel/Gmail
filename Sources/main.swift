import AppKit
import Darwin
import WebKit

// MARK: - Settings (override with `defaults write local.gmail-shell <key> <value>`)

enum Settings {
    static let home = URL(string: "https://mail.google.com/mail/u/0/")!

    /// Recycle the web process above this size once the app has been in the background for `idleSeconds`.
    static var softLimitMB: Double { number("softLimitMB", 800) }
    /// Recycle above this size even while the app is in front (still never while you are typing).
    static var hardLimitMB: Double { number("hardLimitMB", 1200) }
    static var idleSeconds: Double { number("idleSeconds", 120) }
    static var checkInterval: Double { number("checkIntervalSeconds", 30) }
    /// Unload Gmail completely after this long in the background; it reloads when you come back.
    static var unloadAfterSeconds: Double {
        get { number("unloadAfterSeconds", 600) }
        set { UserDefaults.standard.set(newValue, forKey: "unloadAfterSeconds") }
    }
    /// Menu choices for the unload delay, in seconds. 0 means never unload.
    static let unloadChoices: [(title: String, seconds: Double)] = [
        ("Off", 0), ("10 Minutes", 600), ("30 Minutes", 1800), ("1 Hour", 3600), ("3 Hours", 10800),
        ("6 Hours", 21600), ("12 Hours", 43200), ("24 Hours", 86400),
    ]

    static var unloadInBackground: Bool {
        get { !UserDefaults.standard.bool(forKey: "keepLoadedInBackground") }
        set { UserDefaults.standard.set(!newValue, forKey: "keepLoadedInBackground") }
    }
    static var pageZoom: Double {
        get { number("pageZoom", 1) }
        set { UserDefaults.standard.set(newValue, forKey: "pageZoom") }
    }

    private static func number(_ key: String, _ fallback: Double) -> Double {
        let value = UserDefaults.standard.double(forKey: key)
        return value > 0 ? value : fallback
    }
}

// MARK: - Process memory

enum ProcessMemory {
    /// Physical footprint in MB, the same number Activity Monitor shows as "Memory".
    static func footprintMB(of pid: pid_t) -> Double? {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        return status == 0 ? Double(info.ri_phys_footprint) / 1_048_576 : nil
    }

    static func name(of pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        proc_name(pid, &buffer, UInt32(buffer.count))
        return String(cString: buffer)
    }
}

extension WKWebView {
    /// The pid of this view's WebContent process (WebKit keeps this private; fine for a personal app).
    var contentProcessID: pid_t? {
        let key = "_webProcessIdentifier"
        guard responds(to: Selector(key)), let number = value(forKey: key) as? NSNumber else { return nil }
        let pid = number.int32Value
        return pid > 0 ? pid : nil
    }
}

func isInternal(_ url: URL?) -> Bool {
    guard let host = url?.host?.lowercased() else { return true } // about:blank and friends
    return host == "mail.google.com" || host == "accounts.google.com"
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation,
    WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {

    private var window: NSWindow!
    private var webView: WKWebView?
    /// Set while Gmail is unloaded in the background; where to reopen it.
    private var suspendedURL: URL?
    private var titleObservation: NSKeyValueObservation?
    private var popups: [NSWindow] = []
    private var timer: Timer?
    private var lastActive = Date()
    private var recycleCount = 0
    private let memoryItem = NSMenuItem(title: "Memory: –", action: nil, keyEquivalent: "")

    // MARK: Launch

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()

        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 860),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false)
        window.title = "Gmail"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("MainWindow")

        installWebView(loading: Settings.home)
        window.makeKeyAndOrderFront(nil)

        timer = Timer.scheduledTimer(withTimeInterval: Settings.checkInterval, repeats: true) { [weak self] _ in
            self?.checkMemory()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in self?.checkMemory() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window.makeKeyAndOrderFront(nil)
        resume()
        return true
    }

    func applicationDidResignActive(_ notification: Notification) { lastActive = Date() }

    func applicationDidBecomeActive(_ notification: Notification) {
        if window?.isVisible == true { resume() }
    }

    // MARK: Web view lifecycle

    private func makeConfiguration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default() // sign-in persists across recycles and launches
        // Present as Safari so Google serves the full web app and allows sign-in.
        configuration.applicationNameForUserAgent = "Version/18.5 Safari/605.1.15"
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        return configuration
    }

    private func installWebView(loading url: URL) {
        let view = WKWebView(frame: window.contentView!.bounds, configuration: makeConfiguration())
        view.autoresizingMask = [.width, .height]
        view.navigationDelegate = self
        view.uiDelegate = self
        view.pageZoom = Settings.pageZoom
        window.contentView!.addSubview(view)
        webView = view
        suspendedURL = nil

        titleObservation = view.observe(\.title, options: [.new]) { [weak self] view, _ in
            self?.titleChanged(view.title ?? "")
        }
        view.load(URLRequest(url: url))
    }

    private func titleChanged(_ title: String) {
        window.title = title.isEmpty ? "Gmail" : title
        // Gmail titles look like "Inbox (3) - you@example.com - Gmail".
        if let match = title.range(of: #"\((\d[\d,]*)\)"#, options: .regularExpression) {
            NSApp.dockTile.badgeLabel = String(title[match].dropFirst().dropLast())
        } else {
            NSApp.dockTile.badgeLabel = nil
        }
    }

    /// Removes the web view and makes sure its process exits. Returns the URL to reopen later.
    private func tearDownWebView() -> URL {
        guard let view = webView else { return suspendedURL ?? Settings.home }
        let oldPID = view.contentProcessID
        let url = isInternal(view.url) ? (view.url ?? Settings.home) : Settings.home

        titleObservation = nil
        view.navigationDelegate = nil
        view.uiDelegate = nil
        view.removeFromSuperview()
        webView = nil

        // WebKit may keep the old process cached for a while; make sure its memory really goes away.
        if let oldPID {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, self.webView?.contentProcessID != oldPID,
                      ProcessMemory.name(of: oldPID).contains("WebContent") else { return }
                kill(oldPID, SIGKILL)
            }
        }
        return url
    }

    /// Throw away the web process (and everything it leaked) and reopen Gmail where it was.
    private func recycle(reason: String) {
        let url = tearDownWebView()
        NSLog("Recycling web process (%@), restoring %@", reason, url.absoluteString)
        recycleCount += 1
        installWebView(loading: url)
        window.makeFirstResponder(webView)
    }

    /// Unload Gmail entirely; `resume()` brings it back at the same place.
    private func suspend() {
        guard webView != nil else { return }
        suspendedURL = tearDownWebView()
        memoryItem.title = "Memory: unloaded in background"
        NSLog("Unloaded Gmail in the background")
    }

    private func resume() {
        guard webView == nil, let url = suspendedURL else { return }
        NSLog("Reloading Gmail at %@", url.absoluteString)
        installWebView(loading: url)
        window.makeFirstResponder(webView)
    }

    // MARK: Memory watchdog

    private func checkMemory() {
        guard let view = webView else { return }
        let inFront = NSApp.isActive && window.isVisible
        let idle = inFront ? 0 : Date().timeIntervalSince(lastActive)
        let busy = !popups.isEmpty || !downloadDestinations.isEmpty

        if Settings.unloadInBackground, idle >= Settings.unloadAfterSeconds, !busy {
            ifNotTyping { [weak self] in self?.suspend() }
            return
        }

        guard let pid = view.contentProcessID, let mb = ProcessMemory.footprintMB(of: pid) else {
            memoryItem.title = "Memory: unavailable"
            return
        }
        memoryItem.title = String(format: "Memory: %.0f MB (recycled %d×)", mb, recycleCount)
        NSLog("Web process %d footprint: %.0f MB", pid, mb)

        let overSoft = mb > Settings.softLimitMB && idle >= Settings.idleSeconds
        let overHard = mb > Settings.hardLimitMB
        guard overSoft || overHard, !busy else { return }

        ifNotTyping { [weak self] in
            self?.recycle(reason: String(format: "%.0f MB", mb))
        }
    }

    /// Runs `action` only when no compose/reply editor is open and no text field holds unsent input.
    private func ifNotTyping(_ action: @escaping () -> Void) {
        let script = """
        (function () {
          var a = document.activeElement;
          var typing = a && (a.isContentEditable ||
            ((a.tagName === 'INPUT' || a.tagName === 'TEXTAREA') && a.value));
          var composing = document.querySelector(
            'div[contenteditable="true"][role="textbox"], div[g_editable="true"]');
          return !!(typing || composing);
        })()
        """
        guard let webView else { return }
        webView.evaluateJavaScript(script) { result, _ in
            if (result as? Bool) == false { action() }
        }
    }

    // MARK: Navigation

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        let url = navigationAction.request.url
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? false
        let isPopup = webView !== self.webView
        // Links to other sites go to the default browser. Sign-in redirects in the main view are left alone.
        if isMainFrame, !isInternal(url), let url, ["http", "https", "mailto"].contains(url.scheme ?? ""),
           isPopup ? !(url.host ?? "").hasSuffix("google.com") : navigationAction.navigationType == .linkActivated {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
            if isPopup { webView.window?.close() }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(navigationResponse.canShowMIMEType ? .allow : .download)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === self.webView { webView.load(URLRequest(url: Settings.home)) }
    }

    // MARK: New windows (pop-out compose, sign-in) and external links

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url, !isInternal(url) {
            NSWorkspace.shared.open(url)
            return nil
        }
        let frame = NSRect(x: 0, y: 0,
                           width: windowFeatures.width?.doubleValue ?? 760,
                           height: windowFeatures.height?.doubleValue ?? 640)
        let popupWindow = NSWindow(contentRect: frame,
                                   styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                   backing: .buffered, defer: false)
        let popup = WKWebView(frame: frame, configuration: configuration)
        popup.navigationDelegate = self
        popup.uiDelegate = self
        popupWindow.contentView = popup
        popupWindow.title = "Gmail"
        popupWindow.isReleasedWhenClosed = false
        popupWindow.delegate = self
        popupWindow.center()
        popupWindow.makeKeyAndOrderFront(nil)
        popups.append(popupWindow)
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        if webView !== self.webView { webView.window?.close() }
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        if closing === window { lastActive = Date() }
        popups.removeAll { $0 === closing }
    }

    // MARK: Dialogs and file pickers

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.runModal()
        completionHandler()
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        completionHandler(alert.runModal() == .alertFirstButtonReturn)
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.begin { completionHandler($0 == .OK ? panel.urls : nil) }
    }

    // MARK: Downloads (attachments go to ~/Downloads)

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let name = (suggestedFilename as NSString).lastPathComponent
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var destination = folder.appendingPathComponent(name)
        var counter = 1
        while FileManager.default.fileExists(atPath: destination.path) {
            counter += 1
            destination = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)")
        }
        downloadDestinations[ObjectIdentifier(download)] = destination
        completionHandler(destination)
    }

    private var downloadDestinations: [ObjectIdentifier: URL] = [:]

    func downloadDidFinish(_ download: WKDownload) {
        guard let url = downloadDestinations.removeValue(forKey: ObjectIdentifier(download)) else { return }
        DistributedNotificationCenter.default().post(
            name: Notification.Name("com.apple.DownloadFileFinished"), object: url.path)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        downloadDestinations.removeValue(forKey: ObjectIdentifier(download))
        let alert = NSAlert(error: error)
        alert.runModal()
    }

    // MARK: Menu

    @objc private func recycleNow(_ sender: Any?) { recycle(reason: "manual") }
    @objc private func reloadPage(_ sender: Any?) { webView?.reload() }
    @objc private func showMainWindow(_ sender: Any?) {
        window.makeKeyAndOrderFront(nil)
        resume()
    }
    @objc private func zoomIn(_ sender: Any?) { setZoom(Settings.pageZoom + 0.1) }
    @objc private func zoomOut(_ sender: Any?) { setZoom(Settings.pageZoom - 0.1) }
    @objc private func zoomReset(_ sender: Any?) { setZoom(1) }

    private func setZoom(_ zoom: Double) {
        Settings.pageZoom = min(max(zoom, 0.5), 3)
        webView?.pageZoom = Settings.pageZoom
    }

    /// The menu item's tag is the delay in seconds; 0 turns unloading off.
    @objc private func chooseUnloadDelay(_ sender: NSMenuItem) {
        Settings.unloadInBackground = sender.tag > 0
        if sender.tag > 0 { Settings.unloadAfterSeconds = Double(sender.tag) }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(chooseUnloadDelay) {
            let current = Settings.unloadInBackground ? Int(Settings.unloadAfterSeconds) : 0
            menuItem.state = menuItem.tag == current ? .on : .off
        }
        return true
    }

    private func buildMenu() {
        let main = NSMenu()

        func submenu(_ title: String, _ build: (NSMenu) -> Void) {
            let item = NSMenuItem()
            let menu = NSMenu(title: title)
            build(menu)
            item.submenu = menu
            main.addItem(item)
        }
        func add(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String,
                 _ modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = target
        }

        submenu("Gmail") { menu in
            menu.addItem(memoryItem)
            add(menu, "Free Memory Now", #selector(recycleNow), "r", [.command, .shift], target: self)
            let unloadItem = menu.addItem(withTitle: "Unload in Background", action: nil, keyEquivalent: "")
            let unloadMenu = NSMenu(title: "Unload in Background")
            for choice in Settings.unloadChoices {
                let item = unloadMenu.addItem(
                    withTitle: choice.title, action: #selector(chooseUnloadDelay), keyEquivalent: "")
                item.tag = Int(choice.seconds)
                item.target = self
                if choice.seconds == 0 { unloadMenu.addItem(.separator()) }
            }
            unloadItem.submenu = unloadMenu
            menu.addItem(.separator())
            add(menu, "Hide Gmail", #selector(NSApplication.hide(_:)), "h")
            add(menu, "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option])
            menu.addItem(.separator())
            add(menu, "Quit Gmail", #selector(NSApplication.terminate(_:)), "q")
        }
        submenu("Edit") { menu in
            add(menu, "Undo", Selector(("undo:")), "z")
            add(menu, "Redo", Selector(("redo:")), "z", [.command, .shift])
            menu.addItem(.separator())
            add(menu, "Cut", #selector(NSText.cut(_:)), "x")
            add(menu, "Copy", #selector(NSText.copy(_:)), "c")
            add(menu, "Paste", #selector(NSText.paste(_:)), "v")
            add(menu, "Paste and Match Style", #selector(NSTextView.pasteAsPlainText(_:)), "v", [.command, .shift])
            add(menu, "Select All", #selector(NSText.selectAll(_:)), "a")
        }
        submenu("View") { menu in
            add(menu, "Reload", #selector(reloadPage), "r", target: self)
            menu.addItem(.separator())
            add(menu, "Actual Size", #selector(zoomReset), "0", target: self)
            add(menu, "Zoom In", #selector(zoomIn), "+", target: self)
            add(menu, "Zoom Out", #selector(zoomOut), "-", target: self)
            menu.addItem(.separator())
            add(menu, "Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control])
        }
        submenu("Window") { menu in
            add(menu, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
            add(menu, "Close", #selector(NSWindow.performClose(_:)), "w")
            menu.addItem(.separator())
            add(menu, "Gmail", #selector(showMainWindow), "1", target: self)
            NSApp.windowsMenu = menu
        }

        NSApp.mainMenu = main
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
