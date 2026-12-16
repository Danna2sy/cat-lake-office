import Cocoa
import Foundation
import WebKit

struct CatState {
    let id: String
    let name: String
    let role: String
    let status: String
    let msg: String
    let stage: String
    let prevResult: String
    let choices: [String]
}

final class CatOfficeWindow: NSWindow {
    var allowKeyFocus: Bool = true
    override var canBecomeKey: Bool { allowKeyFocus }
    override var canBecomeMain: Bool { allowKeyFocus }
}

final class CatLakeAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, NSWindowDelegate {
    private let port: Int = 8765
    private var hubURL: String { "http://127.0.0.1:\(port)" }
    private let launchAgentLabel = "com.zhaoyan.catlakeoffice"

    private var supportDir: URL!
    private var iconsDir: URL!
    private var serverProcess: Process?

    private var statusItem: NSStatusItem!
    private var menu: NSMenu!
    private var officeWindow: CatOfficeWindow?
    private var webView: WKWebView?

    private var animTimer: Timer?
    private var pollTimer: Timer?
    private var updateTimer: Timer?

    private var currentMode: String = "idle" // working | waiting | idle
    private var frameIndex: Int = 0
    private var workingCount: Int = 0
    private var studioName: String = "昭言的猫猫兵团"
    private var cats: [CatState] = []
    private var serverOnline: Bool = false

    private var availableVersion: String? = nil
    private var currentVersion: String = "1.3.0"
    private var imageCache: [String: NSImage] = [:]

    // MARK: - Persisted Preferences
    private var useMonoIcons: Bool {
        get { UserDefaults.standard.bool(forKey: "cat_menubar_mono") }
        set { UserDefaults.standard.set(newValue, forKey: "cat_menubar_mono") }
    }

    private var showWaitingLabel: Bool {
        get {
            if UserDefaults.standard.object(forKey: "cat_menubar_wait_label") == nil { return true }
            return UserDefaults.standard.bool(forKey: "cat_menubar_wait_label")
        }
        set { UserDefaults.standard.set(newValue, forKey: "cat_menubar_wait_label") }
    }

    private var displayMode: String {
        // "wallpaper" or "window"
        get { UserDefaults.standard.string(forKey: "cat_display_mode") ?? "wallpaper" }
        set { UserDefaults.standard.set(newValue, forKey: "cat_display_mode") }
    }

    private var preferredScreenIndex: Int {
        // -1 means auto (secondary screen if present, else main screen)
        get {
            if UserDefaults.standard.object(forKey: "cat_screen_index") == nil { return -1 }
            return UserDefaults.standard.integer(forKey: "cat_screen_index")
        }
        set { UserDefaults.standard.set(newValue, forKey: "cat_screen_index") }
    }

    private var wallpaperInteractive: Bool {
        get {
            if UserDefaults.standard.object(forKey: "cat_wallpaper_interactive") == nil { return true }
            return UserDefaults.standard.bool(forKey: "cat_wallpaper_interactive")
        }
        set { UserDefaults.standard.set(newValue, forKey: "cat_wallpaper_interactive") }
    }

    private var pet3DEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: "cat_pet_3d_enabled") == nil { return true }
            return UserDefaults.standard.bool(forKey: "cat_pet_3d_enabled")
        }
        set { UserDefaults.standard.set(newValue, forKey: "cat_pet_3d_enabled") }
    }

    private var lakeVisible: Bool = true
    private var petWindow: CatOfficeWindow?
    private var petWebView: WKWebView?

    // MARK: - Lifecycle
    func applicationDidFinishLaunching(_ notification: Notification) {
        setupSupportDirectory()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        preloadIcons()
        renderFrame()
        restartAnimationTimer()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        startLocalHubAndShowWindow()

        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.4, repeats: true) { [weak self] _ in
            self?.pollHubState()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 9.0) { [weak self] in
            self?.checkOnlineUpdate(silent: true)
        }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { [weak self] _ in
            self?.checkOnlineUpdate(silent: true)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let proc = serverProcess, proc.isRunning {
            proc.terminate()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        lakeVisible = true
        showOrRefreshOfficeWindow(bringToFrontIfWindow: true)
        return true
    }

    // MARK: - Support Directory & Payload Sync
    private func parseSemver(_ v: String) -> [Int] {
        let parts = v.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        return parts.isEmpty ? [0] : parts
    }

    private func isSemverNewer(_ candidate: String, than base: String) -> Bool {
        let a = parseSemver(candidate)
        let b = parseSemver(base)
        let n = max(a.count, b.count)
        for i in 0..<n {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            if av != bv { return av > bv }
        }
        return false
    }

    private func readVersionString(at dir: URL) -> String? {
        let file = dir.appendingPathComponent("version.json")
        guard let data = try? Data(contentsOf: file),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ver = obj["version"] as? String else {
            return nil
        }
        return ver
    }

    private func setupSupportDirectory() {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        supportDir = appSupport.appendingPathComponent("CatLakeOffice", isDirectory: true)
        try? fm.createDirectory(at: supportDir, withIntermediateDirectories: true)

        // Sync bundled server/ payload on first launch or when app bundle has a newer version (never overwrites data/)
        if let resPath = Bundle.main.resourcePath {
            let bundledServer = URL(fileURLWithPath: resPath).appendingPathComponent("server", isDirectory: true)
            if fm.fileExists(atPath: bundledServer.path) {
                let bundledVer = readVersionString(at: bundledServer) ?? "1.3.0"
                let existingVer = readVersionString(at: supportDir)
                let needsSync = !fm.fileExists(atPath: supportDir.appendingPathComponent("server.py").path)
                    || existingVer == nil
                    || isSemverNewer(bundledVer, than: existingVer!)

                if needsSync {
                    copyTreePreservingData(from: bundledServer, to: supportDir)
                }
            }
        }

        // One-time migration from legacy ~/Desktop/cat-lake-office/data if Support data/state.json doesn't exist yet
        let dataDir = supportDir.appendingPathComponent("data", isDirectory: true)
        try? fm.createDirectory(at: dataDir, withIntermediateDirectories: true)
        let stateFile = dataDir.appendingPathComponent("state.json")
        if !fm.fileExists(atPath: stateFile.path) {
            let legacyData = fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Desktop/cat-lake-office/data", isDirectory: true)
            if fm.fileExists(atPath: legacyData.appendingPathComponent("state.json").path) {
                for fn in ["state.json", "config.json"] {
                    let src = legacyData.appendingPathComponent(fn)
                    let dst = dataDir.appendingPathComponent(fn)
                    if fm.fileExists(atPath: src.path) && !fm.fileExists(atPath: dst.path) {
                        try? fm.copyItem(at: src, to: dst)
                    }
                }
            }
        }

        currentVersion = readVersionString(at: supportDir) ?? "1.3.0"
        iconsDir = supportDir.appendingPathComponent("menubar/icons", isDirectory: true)
    }

    private func copyTreePreservingData(from srcRoot: URL, to dstRoot: URL) {
        let fm = FileManager.default
        let stdSrc = srcRoot.standardizedFileURL
        let prefix = stdSrc.path.hasSuffix("/") ? stdSrc.path : stdSrc.path + "/"
        guard let enumerator = fm.enumerator(
            at: stdSrc,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        for case let srcURL as URL in enumerator {
            let stdItem = srcURL.standardizedFileURL.path
            guard stdItem.hasPrefix(prefix) else { continue }
            let relPath = String(stdItem.dropFirst(prefix.count))
            if relPath == "data" || relPath.hasPrefix("data/") || relPath.contains("__pycache__") {
                continue
            }
            let dstURL = dstRoot.appendingPathComponent(relPath)
            let isDir = (try? srcURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir {
                try? fm.createDirectory(at: dstURL, withIntermediateDirectories: true)
            } else {
                try? fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: dstURL.path) {
                    try? fm.removeItem(at: dstURL)
                }
                try? fm.copyItem(at: srcURL, to: dstURL)
            }
        }
    }

    // MARK: - Embedded Silent Local Hub (server.py)
    private func findPython3() -> String? {
        let fm = FileManager.default
        let candidates = [
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3"
        ]
        for path in candidates {
            if fm.isExecutableFile(atPath: path) {
                let check = Process()
                check.executableURL = URL(fileURLWithPath: path)
                check.arguments = ["-c", "import sys; assert sys.version_info >= (3, 8)"]
                check.standardOutput = Pipe()
                check.standardError = Pipe()
                if (try? check.run()) != nil {
                    check.waitUntilExit()
                    if check.terminationStatus == 0 {
                        return path
                    }
                }
            }
        }
        return nil
    }

    private func isHubHealthySync() -> Bool {
        guard let url = URL(string: "\(hubURL)/api/health") else { return false }
        var req = URLRequest(url: url, timeoutInterval: 0.6)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        URLSession.shared.dataTask(with: req) { _, resp, err in
            if err == nil, let http = resp as? HTTPURLResponse, http.statusCode == 200 {
                ok = true
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 0.8)
        return ok
    }

    private func startLocalHubAndShowWindow() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            if !self.isHubHealthySync() {
                guard let py = self.findPython3() else {
                    DispatchQueue.main.async {
                        let alert = NSAlert()
                        alert.messageText = "需要系统 Python 3 运行环境"
                        alert.informativeText = "未检测到可用的 Python 3。请点击系统提示安装 Apple 命令行开发者工具（或在终端执行 xcode-select --install）后重新打开「昭言的猫猫兵团」。"
                        alert.addButton(withTitle: "知道了")
                        alert.runModal()
                    }
                    return
                }

                let serverScript = self.supportDir.appendingPathComponent("server.py").path
                let logPath = self.supportDir.appendingPathComponent("data/server.log")
                FileManager.default.createFile(atPath: logPath.path, contents: nil)
                let logHandle = try? FileHandle(forWritingTo: logPath)
                logHandle?.seekToEndOfFile()

                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: py)
                proc.arguments = [serverScript, "--port", "\(self.port)"]
                proc.currentDirectoryURL = self.supportDir
                var env = ProcessInfo.processInfo.environment
                env["CAT_LAKE_APP_BUNDLE_PATH"] = Bundle.main.bundlePath
                let bundleVer = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.3.3"
                env["CAT_LAKE_APP_VERSION"] = bundleVer
                proc.environment = env
                if let lh = logHandle {
                    proc.standardOutput = lh
                    proc.standardError = lh
                }
                do {
                    try proc.run()
                    self.serverProcess = proc
                } catch {
                    DispatchQueue.main.async {
                        let alert = NSAlert()
                        alert.messageText = "本地状态服务启动失败"
                        alert.informativeText = "\(error.localizedDescription)"
                        alert.runModal()
                    }
                    return
                }

                // Wait up to 6s for /api/health
                for _ in 0..<30 {
                    if self.isHubHealthySync() { break }
                    Thread.sleep(forTimeInterval: 0.2)
                }
            }

            DispatchQueue.main.async {
                self.pollHubState()
                self.buildAndShowOfficeWindow()
                self.showOrHidePetWindow()
            }
        }
    }

    // MARK: - Native WKWebView Window (Wallpaper Layer <-> Floating Window)
    private func resolveTargetScreen() -> NSScreen {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return NSScreen.main! }
        let idx = preferredScreenIndex
        if idx >= 0 && idx < screens.count {
            return screens[idx]
        }
        // Auto mode: prefer secondary monitor when plugged in, else primary!
        return screens.count > 1 ? screens[1] : screens[0]
    }

    private var editorWindow: CatOfficeWindow?
    private var overlayAutoElevated: Bool = false
    private var manualEditPinned: Bool = false
    private var isCurrentlyElevated: Bool = false

    private func ensureWebView() -> WKWebView {
        if let existing = webView { return existing }
        let cfg = WKWebViewConfiguration()
        cfg.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")
        cfg.userContentController.add(self, name: "catHost")
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.setValue(false, forKey: "drawsBackground")
        wv.autoresizingMask = [.width, .height]
        webView = wv
        if let url = URL(string: hubURL) {
            wv.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        }
        return wv
    }

    private func detachWebView(from win: NSWindow?) {
        guard let win = win, let wv = webView, win.contentView === wv else { return }
        wv.removeFromSuperview()
        win.contentView = NSView(frame: NSRect(origin: .zero, size: win.frame.size))
    }

    private func ensureEditorWindow(for screen: NSScreen) -> CatOfficeWindow {
        if let ew = editorWindow {
            ew.setFrame(screen.frame, display: true)
            return ew
        }
        // Dedicated NON-stationary floating window: guaranteed by macOS WindowServer to sit
        // cleanly ABOVE Finder desktop icons/folders and normal windows, while staying below
        // the macOS menu bar, <select> dropdowns, Chinese IME candidates, and NSOpenPanel!
        let ew = CatOfficeWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        ew.setFrame(screen.frame, display: true)
        ew.level = .floating
        ew.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        ew.backgroundColor = NSColor(red: 0.08, green: 0.14, blue: 0.22, alpha: 1.0)
        ew.isOpaque = true
        ew.hasShadow = false
        ew.isMovable = false
        ew.hidesOnDeactivate = false
        ew.ignoresMouseEvents = false
        ew.allowKeyFocus = true
        ew.isReleasedWhenClosed = false
        editorWindow = ew
        return ew
    }

    private func activateAndFrontEditorWindow(_ ew: CatOfficeWindow, webView wv: WKWebView) {
        ew.level = .floating
        ew.orderFrontRegardless()
        if #available(macOS 14.0, *) {
            NSApp.activate()
        }
        NSApp.activate(ignoringOtherApps: true)
        ew.makeKeyAndOrderFront(nil)
        ew.makeFirstResponder(wv)
        // Follow-up pulse after any in-flight Finder desktop mouseUp finishes!
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self, weak ew, weak wv] in
            guard let self = self, self.isCurrentlyElevated, let ew = ew, let wv = wv else { return }
            ew.level = .floating
            ew.orderFrontRegardless()
            ew.makeKey()
            ew.makeFirstResponder(wv)
        }
    }

    private func refreshWallpaperElevation(forceFocus: Bool = false) {
        guard displayMode == "wallpaper" else {
            if isCurrentlyElevated {
                isCurrentlyElevated = false
                overlayAutoElevated = false
                manualEditPinned = false
                detachWebView(from: editorWindow)
                editorWindow?.orderOut(nil)
            }
            return
        }
        guard let wallWin = officeWindow else { return }
        let wv = ensureWebView()
        let sc = resolveTargetScreen()
        let wantElevated = lakeVisible && (overlayAutoElevated || manualEditPinned)

        if wantElevated {
            let ew = ensureEditorWindow(for: sc)
            if !isCurrentlyElevated || ew.contentView !== wv {
                detachWebView(from: wallWin)
                wallWin.orderOut(nil)
                wv.frame = NSRect(origin: .zero, size: ew.frame.size)
                ew.contentView = wv
                isCurrentlyElevated = true
                activateAndFrontEditorWindow(ew, webView: wv)
                wv.evaluateJavaScript("if (typeof window.__setNativeElevated === 'function') window.__setNativeElevated(true);", completionHandler: nil)
            } else if forceFocus {
                activateAndFrontEditorWindow(ew, webView: wv)
            }
        } else {
            if isCurrentlyElevated || wallWin.contentView !== wv {
                detachWebView(from: editorWindow)
                editorWindow?.orderOut(nil)
                wallWin.setFrame(sc.frame, display: true)
                wv.frame = NSRect(origin: .zero, size: wallWin.frame.size)
                wallWin.contentView = wv
                wallWin.ignoresMouseEvents = !wallpaperInteractive
                wallWin.allowKeyFocus = wallpaperInteractive
                isCurrentlyElevated = false
                if lakeVisible {
                    wallWin.orderBack(nil)
                } else {
                    wallWin.orderOut(nil)
                }
                wv.evaluateJavaScript("if (typeof window.__setNativeElevated === 'function') window.__setNativeElevated(false);", completionHandler: nil)
            }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "petHost", let body = message.body as? [String: Any], let type = body["type"] as? String {
            DispatchQueue.main.async {
                if type == "drag", let pw = self.petWindow {
                    let dx = body["dx"] as? CGFloat ?? CGFloat(body["dx"] as? Double ?? 0)
                    let dy = body["dy"] as? CGFloat ?? CGFloat(body["dy"] as? Double ?? 0)
                    var origin = pw.frame.origin
                    origin.x += dx
                    origin.y -= dy
                    pw.setFrameOrigin(origin)
                } else if type == "stroll", let pw = self.petWindow {
                    let dx = body["dx"] as? CGFloat ?? CGFloat(body["dx"] as? Double ?? 0)
                    let sc = pw.screen ?? NSScreen.main ?? NSScreen.screens.first
                    let vf = sc?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
                    var origin = pw.frame.origin
                    origin.x += dx
                    let minX = vf.minX + 12
                    let maxX = vf.maxX - pw.frame.width - 12
                    if origin.x <= minX {
                        origin.x = minX
                        self.petWebView?.evaluateJavaScript("if (typeof window.__setPetWallBounce === 'function') window.__setPetWallBounce(1);", completionHandler: nil)
                    } else if origin.x >= maxX {
                        origin.x = maxX
                        self.petWebView?.evaluateJavaScript("if (typeof window.__setPetWallBounce === 'function') window.__setPetWallBounce(-1);", completionHandler: nil)
                    }
                    pw.setFrameOrigin(origin)
                } else if type == "openCat", let catId = body["catId"] as? String, !catId.isEmpty {
                    self.lakeVisible = true
                    if self.displayMode == "wallpaper" {
                        self.overlayAutoElevated = true
                    }
                    self.showOrRefreshOfficeWindow(bringToFrontIfWindow: true)
                    if self.displayMode == "wallpaper" {
                        self.refreshWallpaperElevation(forceFocus: true)
                    }
                    let safeId = catId.replacingOccurrences(of: "'", with: "\\'")
                    self.webView?.evaluateJavaScript("if (typeof openCatDrawer === 'function') openCatDrawer('\(safeId)', true, false);", completionHandler: nil)
                }
            }
            return
        }

        guard message.name == "catHost",
              let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }
        if type == "overlay" {
            let active = body["active"] as? Bool ?? false
            DispatchQueue.main.async {
                self.overlayAutoElevated = active
                self.refreshWallpaperElevation(forceFocus: active)
            }
        } else if type == "exitEditMode" {
            DispatchQueue.main.async {
                self.manualEditPinned = false
                self.overlayAutoElevated = false
                self.refreshWallpaperElevation()
            }
        } else if type == "appRestarting" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                if let proc = self.serverProcess, proc.isRunning {
                    proc.terminate()
                }
                NSApplication.shared.terminate(nil)
            }
        }
    }

    // MARK: - 3D Desktop Companion Pet Window
    private func showOrHidePetWindow() {
        if !pet3DEnabled {
            petWindow?.orderOut(nil)
            return
        }
        if let pw = petWindow {
            pw.orderFrontRegardless()
            return
        }
        let sc = NSScreen.main ?? NSScreen.screens.first
        let vf = sc?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let size = NSSize(width: 240, height: 240)
        let rect = NSRect(x: vf.maxX - size.width - 36, y: vf.minY + 14, width: size.width, height: size.height)

        let pw = CatOfficeWindow(
            contentRect: rect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        pw.level = .floating
        pw.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        pw.backgroundColor = .clear
        pw.isOpaque = false
        pw.hasShadow = false
        pw.isMovable = false
        pw.hidesOnDeactivate = false
        pw.ignoresMouseEvents = false
        pw.allowKeyFocus = true
        pw.isReleasedWhenClosed = false

        let cfg = WKWebViewConfiguration()
        cfg.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")
        cfg.userContentController.add(self, name: "petHost")
        let wv = WKWebView(frame: NSRect(origin: .zero, size: size), configuration: cfg)
        wv.setValue(false, forKey: "drawsBackground")
        wv.autoresizingMask = [.width, .height]
        if let url = URL(string: "\(hubURL)/pet3d.html") {
            wv.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        }
        pw.contentView = wv
        petWebView = wv
        petWindow = pw
        pw.orderFrontRegardless()
    }

    private func buildAndShowOfficeWindow() {
        let wv = ensureWebView()
        detachWebView(from: editorWindow)
        editorWindow?.orderOut(nil)
        editorWindow = nil
        detachWebView(from: officeWindow)
        officeWindow?.orderOut(nil)
        officeWindow = nil
        isCurrentlyElevated = false
        manualEditPinned = false

        let targetScreen = resolveTargetScreen()
        let isWallpaper = (displayMode == "wallpaper")

        let win: CatOfficeWindow
        if isWallpaper {
            win = CatOfficeWindow(
                contentRect: targetScreen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.setFrame(targetScreen.frame, display: true)
            // Sit cleanly above macOS static wallpaper and below desktop icons & normal app windows!
            win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
            win.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            win.backgroundColor = NSColor(red: 0.08, green: 0.14, blue: 0.22, alpha: 1.0)
            win.isOpaque = true
            win.hasShadow = false
            win.isMovable = false
            win.ignoresMouseEvents = !wallpaperInteractive
            win.allowKeyFocus = wallpaperInteractive
        } else {
            let vf = targetScreen.visibleFrame
            let w = min(1360.0, max(960.0, vf.width * 0.82))
            let h = min(820.0, max(600.0, vf.height * 0.82))
            let rect = NSRect(
                x: vf.midX - w / 2.0,
                y: vf.midY - h / 2.0,
                width: w,
                height: h
            )
            win = CatOfficeWindow(
                contentRect: rect,
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            win.title = studioName
            win.titlebarAppearsTransparent = true
            win.titleVisibility = .hidden
            win.level = .normal
            win.collectionBehavior = [.fullScreenPrimary]
            win.isReleasedWhenClosed = false
            win.ignoresMouseEvents = false
            win.allowKeyFocus = true
            win.delegate = self
        }

        wv.frame = NSRect(origin: .zero, size: win.frame.size)
        win.contentView = wv
        officeWindow = win

        if lakeVisible {
            if isWallpaper {
                if overlayAutoElevated {
                    refreshWallpaperElevation(forceFocus: true)
                } else {
                    win.orderBack(nil)
                    wv.evaluateJavaScript("if (typeof window.__setNativeElevated === 'function') window.__setNativeElevated(false);", completionHandler: nil)
                }
            } else {
                win.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                wv.evaluateJavaScript("if (typeof window.__setNativeElevated === 'function') window.__setNativeElevated(false);", completionHandler: nil)
            }
        }
    }

    private func showOrRefreshOfficeWindow(bringToFrontIfWindow: Bool) {
        if officeWindow == nil {
            buildAndShowOfficeWindow()
            return
        }
        guard let win = officeWindow else { return }
        lakeVisible = true
        if displayMode == "wallpaper" {
            let sc = resolveTargetScreen()
            win.setFrame(sc.frame, display: true)
            editorWindow?.setFrame(sc.frame, display: true)
            if overlayAutoElevated || manualEditPinned {
                refreshWallpaperElevation(forceFocus: true)
            } else {
                win.ignoresMouseEvents = !wallpaperInteractive
                win.allowKeyFocus = wallpaperInteractive
                win.orderBack(nil)
            }
        } else {
            win.makeKeyAndOrderFront(nil)
            if bringToFrontIfWindow {
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // Hide window cleanly while keeping the menu bar cat & local hub alive!
        sender.orderOut(nil)
        lakeVisible = false
        return false
    }

    @objc private func handleScreenParametersChanged() {
        if displayMode == "wallpaper" {
            let sc = resolveTargetScreen()
            officeWindow?.setFrame(sc.frame, display: true)
            editorWindow?.setFrame(sc.frame, display: true)
        }
    }

    // MARK: - WKUIDelegate & WKNavigationDelegate (File Uploads + External Links)
    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping ([URL]?) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            completionHandler(response == .OK ? panel.urls : nil)
        }
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url {
            NSWorkspace.shared.open(url)
        }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if let url = navigationAction.request.url {
            let host = url.host ?? ""
            if host != "127.0.0.1" && host != "localhost" && (url.scheme == "http" || url.scheme == "https") {
                NSWorkspace.shared.open(url)
                decisionHandler(.cancel)
                return
            }
        }
        decisionHandler(.allow)
    }

    // MARK: - Menu Bar Animated Cat
    private var seqCache: [String: [String]] = [:]

    private func preloadIcons() {
        imageCache.removeAll()
        seqCache.removeAll()
        let fm = FileManager.default
        let prefixes = ["color", "mono"]
        let groups = ["run", "wait", "sleep"]

        for g in groups {
            var found: [String] = []
            for idx in 0..<32 {
                let name = "\(g)_\(idx)"
                let testPath = iconsDir.appendingPathComponent("color_\(name).png").path
                if fm.fileExists(atPath: testPath) {
                    found.append(name)
                } else if !found.isEmpty {
                    break
                }
            }
            if !found.isEmpty {
                seqCache[g] = found
            }
            for p in prefixes {
                for n in found {
                    let key = "\(p)_\(n)"
                    let path = iconsDir.appendingPathComponent("\(key).png").path
                    if let img = NSImage(contentsOfFile: path) {
                        let aspect = img.size.height > 0 ? (img.size.width / img.size.height) : 1.3
                        img.size = NSSize(width: max(20.0, round(22.0 * aspect)), height: 22.0)
                        img.isTemplate = (p == "mono")
                        imageCache[key] = img
                    }
                }
            }
        }
    }

    private func frameSequence(for mode: String) -> [String] {
        switch mode {
        case "working": return seqCache["run"] ?? ["run_0", "run_1", "run_2", "run_3"]
        case "waiting": return seqCache["wait"] ?? ["wait_0", "wait_1"]
        default:        return seqCache["sleep"] ?? ["sleep_0", "sleep_1"]
        }
    }

    private func frameInterval(for mode: String) -> TimeInterval {
        switch mode {
        case "working":
            let count = (seqCache["run"] ?? []).count
            if count >= 8 {
                return workingCount >= 2 ? 0.060 : 0.085
            }
            return workingCount >= 2 ? 0.11 : 0.15
        case "waiting":
            return 0.30
        default:
            return 0.55
        }
    }

    private func restartAnimationTimer() {
        animTimer?.invalidate()
        animTimer = Timer.scheduledTimer(withTimeInterval: frameInterval(for: currentMode), repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let seq = self.frameSequence(for: self.currentMode)
            self.frameIndex = (self.frameIndex + 1) % max(1, seq.count)
            self.renderFrame()
        }
    }

    private func renderFrame() {
        guard let button = statusItem.button else { return }
        let seq = frameSequence(for: currentMode)
        let frameName = seq[frameIndex % max(1, seq.count)]
        let prefix = useMonoIcons ? "mono" : "color"
        if let img = imageCache["\(prefix)_\(frameName)"] {
            button.image = img
            button.imagePosition = .imageLeading
        }

        if currentMode == "waiting" && showWaitingLabel {
            if let firstWait = cats.first(where: { $0.status == "waiting" }) {
                let extra = firstWait.choices.isEmpty ? "" : "(\(firstWait.choices.count))"
                button.title = " \(firstWait.name)\(extra)"
            } else {
                button.title = " !"
            }
        } else {
            button.title = ""
        }

        switch currentMode {
        case "waiting":
            let names = cats.filter { $0.status == "waiting" }.map { $0.name }.joined(separator: "、")
            button.toolTip = "\(studioName) · 🙋 \(names) 等你做决定（点击查看选项）"
        case "working":
            let names = cats.filter { $0.status == "working" }.map { $0.name }.joined(separator: "、")
            button.toolTip = "\(studioName) · 🏃 \(names) 正在奔跑干活中"
        default:
            button.toolTip = serverOnline
                ? "\(studioName) · 💤 猫猫们正在竹筏上打盹"
                : "\(studioName) · 正在唤醒本地服务..."
        }
    }

    private func pollHubState() {
        guard let url = URL(string: "\(hubURL)/api/state") else { return }
        var req = URLRequest(url: url, timeoutInterval: 1.2)
        req.cachePolicy = .reloadIgnoringLocalCacheData

        URLSession.shared.dataTask(with: req) { [weak self] data, _, err in
            guard let self = self else { return }
            if err != nil || data == nil {
                DispatchQueue.main.async {
                    self.serverOnline = false
                    if self.currentMode != "idle" {
                        self.currentMode = "idle"
                        self.frameIndex = 0
                        self.restartAnimationTimer()
                    }
                    self.renderFrame()
                }
                return
            }

            guard let raw = data,
                  let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else { return }

            let cfg = obj["config"] as? [String: Any]
            let newStudio = (cfg?["studio_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let ver = obj["version"] as? String
            let rawCats = obj["cats"] as? [[String: Any]] ?? []

            let parsed: [CatState] = rawCats.map { item in
                CatState(
                    id: item["id"] as? String ?? "",
                    name: item["name"] as? String ?? "猫猫",
                    role: item["role"] as? String ?? "",
                    status: (item["status"] as? String ?? "idle").lowercased(),
                    msg: item["msg"] as? String ?? "",
                    stage: item["lastStage"] as? String ?? "",
                    prevResult: item["lastPrevResult"] as? String ?? "",
                    choices: item["lastChoices"] as? [String] ?? []
                )
            }

            let hasWaiting = parsed.contains(where: { $0.status == "waiting" })
            let workCount = parsed.filter { $0.status == "working" }.count
            let nextMode = hasWaiting ? "waiting" : (workCount > 0 ? "working" : "idle")

            DispatchQueue.main.async {
                self.serverOnline = true
                if let s = newStudio, !s.isEmpty {
                    self.studioName = s
                    if self.displayMode == "window" { self.officeWindow?.title = s }
                }
                if let v = ver, !v.isEmpty { self.currentVersion = v }
                self.cats = parsed
                let speedChanged = (nextMode == "working" && (self.workingCount >= 2) != (workCount >= 2))
                self.workingCount = workCount
                if nextMode != self.currentMode || speedChanged {
                    self.currentMode = nextMode
                    self.frameIndex = 0
                    self.restartAnimationTimer()
                }
                self.renderFrame()
            }
        }.resume()
    }

    // MARK: - NSMenuDelegate
    func menuWillOpen(_ menu: NSMenu) {
        rebuildMenu()
    }

    private func truncate(_ text: String, maxLen: Int) -> String {
        if text.count <= maxLen { return text }
        let idx = text.index(text.startIndex, offsetBy: maxLen)
        return String(text[..<idx]) + "…"
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        let modeDesc: String
        switch currentMode {
        case "waiting": modeDesc = "🙋 举手等你做决定"
        case "working": modeDesc = "🏃 \(workingCount) 只猫猫奔跑干活中"
        default:        modeDesc = serverOnline ? "💤 全部猫猫正在打盹" : "⏳ 正在连接本地服务..."
        }
        let header = NSMenuItem(title: "🐾 \(studioName)  ·  \(modeDesc)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(NSMenuItem.separator())

        // Waiting cats & pending choices right at top of menu
        let waitingCats = cats.filter { $0.status == "waiting" }
        if !waitingCats.isEmpty {
            for wc in waitingCats {
                let stageSuffix = wc.stage.isEmpty ? "" : " · \(truncate(wc.stage, maxLen: 22))"
                let titleItem = NSMenuItem(
                    title: "🙋 \(wc.name) 等你确认\(stageSuffix)",
                    action: #selector(openCatDrawerFromMenu(_:)),
                    keyEquivalent: ""
                )
                titleItem.target = self
                titleItem.representedObject = wc.id
                menu.addItem(titleItem)

                let confirmItem = NSMenuItem(
                    title: "   ✅ 已确认「\(wc.name)」（消除待确认提醒）",
                    action: #selector(confirmWaitingCatFromMenu(_:)),
                    keyEquivalent: ""
                )
                confirmItem.target = self
                confirmItem.representedObject = wc.id
                menu.addItem(confirmItem)

                if !wc.prevResult.isEmpty {
                    let prevItem = NSMenuItem(
                        title: "   ✅ 上轮：\(truncate(wc.prevResult, maxLen: 34))",
                        action: nil,
                        keyEquivalent: ""
                    )
                    prevItem.isEnabled = false
                    menu.addItem(prevItem)
                }

                for ch in wc.choices.prefix(6) {
                    let chItem = NSMenuItem(
                        title: "   📋 \(truncate(ch, maxLen: 36))",
                        action: #selector(copyChoiceText(_:)),
                        keyEquivalent: ""
                    )
                    chItem.target = self
                    chItem.representedObject = ch
                    chItem.toolTip = "点击复制此条目，直接粘回豆包/Gemini 回复"
                    menu.addItem(chItem)
                }
            }
            menu.addItem(NSMenuItem.separator())
        }

        // All cats status overview
        for c in cats {
            let icon: String
            switch c.status {
            case "working": icon = "⚡"
            case "waiting": icon = "❗"
            case "done":    icon = "✅"
            default:        icon = "💤"
            }
            let summary = c.msg.isEmpty ? c.role : truncate(c.msg, maxLen: 24)
            let item = NSMenuItem(
                title: "\(icon) \(c.name)（\(c.role)）· \(summary)",
                action: #selector(openCatDrawerFromMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = c.id
            menu.addItem(item)
        }

        menu.addItem(NSMenuItem.separator())

        // Display Mode: Wallpaper Layer <-> Floating Window
        let isWall = (displayMode == "wallpaper")
        if isWall {
            let pinTitle = isCurrentlyElevated
                ? "📌 退出编辑置顶，返回桌面壁纸层"
                : "✏️ 置顶编辑猫猫与状态（盖过桌面文件夹）"
            let pinItem = NSMenuItem(title: pinTitle, action: #selector(toggleManualEditPin), keyEquivalent: "e")
            pinItem.target = self
            menu.addItem(pinItem)
        }

        let switchModeItem = NSMenuItem(
            title: isWall ? "🪟 切换为：独立悬浮窗口（方便编辑设置）" : "🖼️ 切换为：副屏动态壁纸层（不挡任何窗口）",
            action: #selector(toggleDisplayMode),
            keyEquivalent: "w"
        )
        switchModeItem.target = self
        menu.addItem(switchModeItem)

        // Screen selector submenu
        let screenRoot = NSMenuItem(title: "🖥️ 显示屏幕选择", action: nil, keyEquivalent: "")
        let screenSub = NSMenu()
        let autoItem = NSMenuItem(title: "自动选择（优先副屏，无副屏则主屏）", action: #selector(selectScreenIndex(_:)), keyEquivalent: "")
        autoItem.target = self
        autoItem.tag = -1
        autoItem.state = (preferredScreenIndex == -1) ? .on : .off
        screenSub.addItem(autoItem)
        screenSub.addItem(NSMenuItem.separator())

        for (i, sc) in NSScreen.screens.enumerated() {
            let role = (i == 0) ? "主屏" : "副屏 \(i)"
            let w = Int(sc.frame.width)
            let h = Int(sc.frame.height)
            let sItem = NSMenuItem(title: "显示器 \(i + 1)（\(role) · \(w)×\(h)）", action: #selector(selectScreenIndex(_:)), keyEquivalent: "")
            sItem.target = self
            sItem.tag = i
            sItem.state = (preferredScreenIndex == i) ? .on : .off
            screenSub.addItem(sItem)
        }
        screenRoot.submenu = screenSub
        menu.addItem(screenRoot)

        if isWall {
            let interItem = NSMenuItem(title: "🖱️ 壁纸层允许点击猫猫交互", action: #selector(toggleWallpaperInteractive), keyEquivalent: "")
            interItem.target = self
            interItem.state = wallpaperInteractive ? .on : .off
            menu.addItem(interItem)
        }

        let visItem = NSMenuItem(
            title: lakeVisible ? "🙈 暂时隐藏湖畔画面" : "🌊 显示湖畔画面",
            action: #selector(toggleLakeVisibility),
            keyEquivalent: ""
        )
        visItem.target = self
        menu.addItem(visItem)

        menu.addItem(NSMenuItem.separator())

        // Appearance, 3D Pet & Launch at Login
        let petItem = NSMenuItem(title: "🐱 桌面 3D 陪伴小猫（办公伴侣+播报状态）", action: #selector(togglePet3D), keyEquivalent: "p")
        petItem.target = self
        petItem.state = pet3DEnabled ? .on : .off
        menu.addItem(petItem)

        if pet3DEnabled {
            let poseItem = NSMenuItem(title: "🐾 让 3D 小猫换姿势（坐 / 溜达 / 趴睡）", action: #selector(cyclePet3DPose), keyEquivalent: "")
            poseItem.target = self
            menu.addItem(poseItem)
        }

        let styleTitle = useMonoIcons ? "🎨 切换菜单栏图标：🧡 彩色小橘猫" : "🎨 切换菜单栏图标：⚫ 极简黑白模板"
        let styleItem = NSMenuItem(title: styleTitle, action: #selector(toggleIconStyle), keyEquivalent: "")
        styleItem.target = self
        menu.addItem(styleItem)

        let labelItem = NSMenuItem(title: "🏷️ 等待决策时在顶部显示猫名", action: #selector(toggleWaitingLabel), keyEquivalent: "")
        labelItem.target = self
        labelItem.state = showWaitingLabel ? .on : .off
        menu.addItem(labelItem)

        let loginItem = NSMenuItem(title: "🚀 开机自动启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = isLaunchAtLoginEnabled() ? .on : .off
        menu.addItem(loginItem)

        menu.addItem(NSMenuItem.separator())

        // Integration helpers (permanent paths inside ~/Library/Application Support/CatLakeOffice/)
        let extItem = NSMenuItem(title: "📂 打开 Chrome 扩展文件夹（接 Gemini / 豆包网页）", action: #selector(revealChromeExtensionDir), keyEquivalent: "")
        extItem.target = self
        menu.addItem(extItem)

        let mcpItem = NSMenuItem(title: "📋 复制豆包工作 MCP 脚本路径", action: #selector(copyMcpBridgePath), keyEquivalent: "")
        mcpItem.target = self
        menu.addItem(mcpItem)

        menu.addItem(NSMenuItem.separator())

        if let newVer = availableVersion {
            let updItem = NSMenuItem(title: "✨ 发现新版本 v\(newVer) · 一键线上更新", action: #selector(triggerOnlineUpdate), keyEquivalent: "")
            updItem.target = self
            menu.addItem(updItem)
        } else {
            let chkItem = NSMenuItem(title: "🔄 检查线上更新（当前 v\(currentVersion)）", action: #selector(checkOnlineUpdateFromMenu), keyEquivalent: "")
            chkItem.target = self
            menu.addItem(chkItem)
        }

        let quitItem = NSMenuItem(title: "🚪 退出猫猫兵团", action: #selector(quitAll), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - Menu Actions
    @objc private func toggleManualEditPin() {
        lakeVisible = true
        if isCurrentlyElevated {
            manualEditPinned = false
            overlayAutoElevated = false
            webView?.evaluateJavaScript("if (typeof window.__closeAllOverlays === 'function') window.__closeAllOverlays();", completionHandler: nil)
            refreshWallpaperElevation()
        } else {
            manualEditPinned = true
            showOrRefreshOfficeWindow(bringToFrontIfWindow: true)
            refreshWallpaperElevation(forceFocus: true)
        }
    }

    @objc private func openCatDrawerFromMenu(_ sender: NSMenuItem) {
        lakeVisible = true
        if displayMode == "wallpaper" {
            overlayAutoElevated = true
        }
        showOrRefreshOfficeWindow(bringToFrontIfWindow: true)
        if displayMode == "wallpaper" {
            refreshWallpaperElevation(forceFocus: true)
        }
        if let catId = sender.representedObject as? String, !catId.isEmpty {
            let safeId = catId.replacingOccurrences(of: "'", with: "\\'")
            webView?.evaluateJavaScript("if (typeof openCatDrawer === 'function') openCatDrawer('\(safeId)', true, false);", completionHandler: nil)
        }
    }

    @objc private func toggleDisplayMode() {
        displayMode = (displayMode == "wallpaper") ? "window" : "wallpaper"
        lakeVisible = true
        buildAndShowOfficeWindow()
    }

    @objc private func selectScreenIndex(_ sender: NSMenuItem) {
        preferredScreenIndex = sender.tag
        lakeVisible = true
        buildAndShowOfficeWindow()
    }

    @objc private func toggleWallpaperInteractive() {
        wallpaperInteractive = !wallpaperInteractive
        if displayMode == "wallpaper", let win = officeWindow, !isCurrentlyElevated {
            win.ignoresMouseEvents = !wallpaperInteractive
            win.allowKeyFocus = wallpaperInteractive
        }
    }

    @objc private func toggleLakeVisibility() {
        lakeVisible = !lakeVisible
        if lakeVisible {
            showOrRefreshOfficeWindow(bringToFrontIfWindow: true)
        } else {
            manualEditPinned = false
            overlayAutoElevated = false
            refreshWallpaperElevation()
            editorWindow?.orderOut(nil)
            officeWindow?.orderOut(nil)
        }
    }

    @objc private func confirmWaitingCatFromMenu(_ sender: NSMenuItem) {
        guard let catId = sender.representedObject as? String, !catId.isEmpty,
              let url = URL(string: "\(hubURL)/api/report") else { return }
        var req = URLRequest(url: url, timeoutInterval: 3.0)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "cat": catId,
            "status": "done",
            "msg": "主人已确认完毕，本喵收工啦 ✅",
            "source": "menubar-confirm"
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        URLSession.shared.dataTask(with: req) { [weak self] _, _, _ in
            DispatchQueue.main.async {
                self?.pollHubState()
            }
        }.resume()
    }

    @objc private func togglePet3D() {
        pet3DEnabled = !pet3DEnabled
        showOrHidePetWindow()
    }

    @objc private func cyclePet3DPose() {
        pet3DEnabled = true
        showOrHidePetWindow()
        petWebView?.evaluateJavaScript("if (typeof window.__cyclePetPose === 'function') window.__cyclePetPose();", completionHandler: nil)
    }

    @objc private func toggleIconStyle() {
        useMonoIcons = !useMonoIcons
        renderFrame()
    }

    @objc private func toggleWaitingLabel() {
        showWaitingLabel = !showWaitingLabel
        renderFrame()
    }

    @objc private func copyChoiceText(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    @objc private func revealChromeExtensionDir() {
        let extDir = supportDir.appendingPathComponent("chrome-extension", isDirectory: true)
        NSWorkspace.shared.activateFileViewerSelecting([extDir])
    }

    @objc private func copyMcpBridgePath() {
        let mcpPath = supportDir.appendingPathComponent("mcp_bridge.py").path
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(mcpPath, forType: .string)

        let alert = NSAlert()
        alert.messageText = "📋 已复制豆包工作 MCP 路径"
        alert.informativeText = "命令（Command）：python3\n参数（Args）：\(mcpPath)\n\n直接粘贴进豆包工作客户端的本地 MCP 配置即可！"
        alert.addButton(withTitle: "好的")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    // MARK: - Launch at Login (Standard macOS LaunchAgent, zero entitlement needed)
    private func launchAgentURL() -> URL {
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(launchAgentLabel).plist")
    }

    private func isLaunchAtLoginEnabled() -> Bool {
        return FileManager.default.fileExists(atPath: launchAgentURL().path)
    }

    @objc private func toggleLaunchAtLogin() {
        let fm = FileManager.default
        let plistURL = launchAgentURL()
        if fm.fileExists(atPath: plistURL.path) {
            try? fm.removeItem(at: plistURL)
        } else {
            try? fm.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let appPath = Bundle.main.bundlePath
            let plist: [String: Any] = [
                "Label": launchAgentLabel,
                "ProgramArguments": ["/usr/bin/open", "-a", appPath],
                "RunAtLoad": true,
                "KeepAlive": false
            ]
            if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? data.write(to: plistURL)
            }
        }
    }

    // MARK: - Sparkle-Style Online Auto-Updater
    @objc private func checkOnlineUpdateFromMenu() {
        checkOnlineUpdate(silent: false)
    }

    private func checkOnlineUpdate(silent: Bool) {
        guard let url = URL(string: "\(hubURL)/api/update/check") else { return }
        let req = URLRequest(url: url, timeoutInterval: 8.0)
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let self = self,
                  let raw = data,
                  let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else { return }
            let hasUpd = obj["hasUpdate"] as? Bool ?? false
            let needsApp = obj["needsAppBinaryUpdate"] as? Bool ?? false
            let latest = obj["latestVersion"] as? String
            let current = obj["currentVersion"] as? String
            DispatchQueue.main.async {
                if let c = current { self.currentVersion = c }
                self.availableVersion = hasUpd ? latest : nil
                if !silent {
                    NSApp.activate(ignoringOtherApps: true)
                    let alert = NSAlert()
                    if hasUpd, let lv = latest {
                        let notes = obj["notes"] as? String ?? "包含最新猫猫功能与体验优化"
                        alert.messageText = "✨ 发现新版本 v\(lv)"
                        let actionDesc = needsApp
                            ? "本次包含 .app 原生壳升级：点击「立即更新」将自动下载新版 .app 并无缝重启（所有猫猫与配置完整保留）。"
                            : "点击「立即更新」将自动在线拉取新版并刷新湖畔副屏（你的所有猫猫配置完整保留）。"
                        alert.informativeText = "当前版本：v\(self.currentVersion)\n更新说明：\(notes)\n\n\(actionDesc)"
                        alert.addButton(withTitle: "立即更新")
                        alert.addButton(withTitle: "稍后再说")
                        if alert.runModal() == .alertFirstButtonReturn {
                            self.triggerOnlineUpdate()
                        }
                    } else {
                        alert.messageText = "🐾 已是最新版本（v\(self.currentVersion)）"
                        alert.informativeText = "你的「\(self.studioName)」已经同步到线上最新代码啦！"
                        alert.addButton(withTitle: "好耶")
                        alert.runModal()
                    }
                }
            }
        }.resume()
    }

    @objc private func triggerOnlineUpdate() {
        guard let url = URL(string: "\(hubURL)/api/update/apply") else { return }
        var req = URLRequest(url: url, timeoutInterval: 95.0)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = "{}".data(using: .utf8)

        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let self = self else { return }
            let obj = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let ok = obj?["ok"] as? Bool ?? false
            let appRestarting = obj?["appRestarting"] as? Bool ?? false
            let newVer = obj?["newVersion"] as? String ?? ""
            let errMsg = obj?["error"] as? String ?? "请检查网络连接后重试"
            DispatchQueue.main.async {
                if ok && appRestarting {
                    // Server has spawned detached relauncher that swaps .app & reopens it!
                    // Exit cleanly right away without blocking on a modal alert.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        if let proc = self.serverProcess, proc.isRunning {
                            proc.terminate()
                        }
                        NSApplication.shared.terminate(nil)
                    }
                    return
                }
                NSApp.activate(ignoringOtherApps: true)
                if ok {
                    self.availableVersion = nil
                    if !newVer.isEmpty { self.currentVersion = newVer }
                    self.preloadIcons()
                    self.frameIndex = 0
                    self.restartAnimationTimer()
                    self.renderFrame()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                        self.webView?.reloadFromOrigin()
                    }
                    let alert = NSAlert()
                    alert.messageText = "✅ 已成功更新到 v\(self.currentVersion)！"
                    alert.informativeText = "副屏与菜单栏小猫已自动刷新生效，你的所有猫猫与配置已完整保留。"
                    alert.addButton(withTitle: "太棒了")
                    alert.runModal()
                } else {
                    let alert = NSAlert()
                    alert.messageText = "线上更新未完成"
                    alert.informativeText = errMsg
                    alert.addButton(withTitle: "知道了")
                    alert.runModal()
                }
            }
        }.resume()
    }

    @objc private func quitAll() {
        if let proc = serverProcess, proc.isRunning {
            proc.terminate()
        } else if let url = URL(string: "\(hubURL)/api/shutdown") {
            var req = URLRequest(url: url, timeoutInterval: 1.0)
            req.httpMethod = "POST"
            req.httpBody = "{}".data(using: .utf8)
            let sem = DispatchSemaphore(value: 0)
            URLSession.shared.dataTask(with: req) { _, _, _ in sem.signal() }.resume()
            _ = sem.wait(timeout: .now() + 0.8)
        }
        NSApplication.shared.terminate(nil)
    }
}

// Entry Point
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = CatLakeAppDelegate()
app.delegate = delegate
app.run()
