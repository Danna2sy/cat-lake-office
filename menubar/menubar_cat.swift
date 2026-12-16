import Cocoa
import Foundation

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

final class CatMenuBarDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let hubURL: String
    private let iconsDir: String
    private var statusItem: NSStatusItem!
    private var menu: NSMenu!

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
    private var currentVersion: String = "1.0.0"

    private var useMonoIcons: Bool {
        get { UserDefaults.standard.bool(forKey: "cat_menubar_mono") }
        set { UserDefaults.standard.set(newValue, forKey: "cat_menubar_mono") }
    }

    private var showWaitingLabel: Bool {
        get {
            if UserDefaults.standard.object(forKey: "cat_menubar_wait_label") == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: "cat_menubar_wait_label")
        }
        set { UserDefaults.standard.set(newValue, forKey: "cat_menubar_wait_label") }
    }

    private var imageCache: [String: NSImage] = [:]

    init(hubURL: String, iconsDir: String) {
        self.hubURL = hubURL.hasSuffix("/") ? String(hubURL.dropLast()) : hubURL
        self.iconsDir = iconsDir
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        preloadIcons()
        renderFrame()
        restartAnimationTimer()

        pollHubState()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.4, repeats: true) { [weak self] _ in
            self?.pollHubState()
        }

        // Gentle background check for online updates (first check after 8s, then every 30 min)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) { [weak self] in
            self?.checkOnlineUpdate(silent: true)
        }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { [weak self] _ in
            self?.checkOnlineUpdate(silent: true)
        }
    }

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
                let testPath = (iconsDir as NSString).appendingPathComponent("color_\(name).png")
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
                    let path = (iconsDir as NSString).appendingPathComponent("\(key).png")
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
        case "working":
            return seqCache["run"] ?? ["run_0", "run_1", "run_2", "run_3"]
        case "waiting":
            return seqCache["wait"] ?? ["wait_0", "wait_1"]
        default:
            return seqCache["sleep"] ?? ["sleep_0", "sleep_1"]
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
        let interval = frameInterval(for: currentMode)
        animTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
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
            button.toolTip = "\(studioName) · ⚡ \(names) 正在奔跑干活中"
        default:
            button.toolTip = serverOnline
                ? "\(studioName) · 💤 猫猫们正在竹筏上打盹"
                : "\(studioName) · 等待本地服务启动..."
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
                  let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
                return
            }

            let cfg = obj["config"] as? [String: Any]
            let newStudio = (cfg?["studio_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let ver = obj["version"] as? String
            let rawCats = obj["cats"] as? [[String: Any]] ?? []

            var parsed: [CatState] = []
            for item in rawCats {
                let c = CatState(
                    id: item["id"] as? String ?? "",
                    name: item["name"] as? String ?? "猫猫",
                    role: item["role"] as? String ?? "",
                    status: (item["status"] as? String ?? "idle").lowercased(),
                    msg: item["msg"] as? String ?? "",
                    stage: item["lastStage"] as? String ?? "",
                    prevResult: item["lastPrevResult"] as? String ?? "",
                    choices: item["lastChoices"] as? [String] ?? []
                )
                parsed.append(c)
            }

            let hasWaiting = parsed.contains(where: { $0.status == "waiting" })
            let workCount = parsed.filter { $0.status == "working" }.count
            let nextMode = hasWaiting ? "waiting" : (workCount > 0 ? "working" : "idle")

            DispatchQueue.main.async {
                self.serverOnline = true
                if let s = newStudio, !s.isEmpty { self.studioName = s }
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
        default: modeDesc = serverOnline ? "💤 全部猫猫正在打盹" : "⏳ 正在连接本地服务..."
        }

        let header = NSMenuItem(title: "🐾 \(studioName)  ·  \(modeDesc)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(NSMenuItem.separator())

        // Highlight waiting cats & their pending choices right inside the menu bar dropdown!
        let waitingCats = cats.filter { $0.status == "waiting" }
        if !waitingCats.isEmpty {
            for wc in waitingCats {
                let stageSuffix = wc.stage.isEmpty ? "" : " · \(truncate(wc.stage, maxLen: 22))"
                let titleItem = NSMenuItem(
                    title: "🙋 \(wc.name) 等你确认\(stageSuffix)",
                    action: #selector(openCatInLake(_:)),
                    keyEquivalent: ""
                )
                titleItem.target = self
                titleItem.representedObject = wc.id
                menu.addItem(titleItem)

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
                    chItem.toolTip = "点击复制此选项，可直接粘贴回复"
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
                action: #selector(openCatInLake(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = c.id
            menu.addItem(item)
        }

        menu.addItem(NSMenuItem.separator())

        let openItem = NSMenuItem(title: "🌊 打开 / 唤醒湖畔副屏", action: #selector(openLakeWindow), keyEquivalent: "o")
        openItem.target = self
        menu.addItem(openItem)

        let styleTitle = useMonoIcons ? "🎨 切换为：🧡 彩色小橘猫图标" : "🎨 切换为：⚫ 极简黑白模板图标"
        let styleItem = NSMenuItem(title: styleTitle, action: #selector(toggleIconStyle), keyEquivalent: "")
        styleItem.target = self
        menu.addItem(styleItem)

        let labelItem = NSMenuItem(title: "🏷️ 等待决策时在顶部显示猫名", action: #selector(toggleWaitingLabel), keyEquivalent: "")
        labelItem.target = self
        labelItem.state = showWaitingLabel ? .on : .off
        menu.addItem(labelItem)

        menu.addItem(NSMenuItem.separator())

        if let newVer = availableVersion {
            let updItem = NSMenuItem(
                title: "✨ 发现新版本 v\(newVer) · 一键线上更新",
                action: #selector(triggerOnlineUpdate),
                keyEquivalent: ""
            )
            updItem.target = self
            menu.addItem(updItem)
        } else {
            let chkItem = NSMenuItem(
                title: "🔄 检查线上更新（当前 v\(currentVersion)）",
                action: #selector(checkOnlineUpdateFromMenu),
                keyEquivalent: ""
            )
            chkItem.target = self
            menu.addItem(chkItem)
        }

        let quitItem = NSMenuItem(title: "🚪 退出猫猫兵团", action: #selector(quitAll), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - Actions
    @objc private func openLakeWindow() {
        openURLInAppMode(hubURL)
    }

    @objc private func openCatInLake(_ sender: NSMenuItem) {
        if let catId = sender.representedObject as? String, !catId.isEmpty {
            let encoded = catId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? catId
            openURLInAppMode("\(hubURL)/?cat=\(encoded)")
        } else {
            openURLInAppMode(hubURL)
        }
    }

    private func openURLInAppMode(_ urlStr: String) {
        let chromePath = "/Applications/Google Chrome.app"
        let edgePath = "/Applications/Microsoft Edge.app"
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        if FileManager.default.fileExists(atPath: chromePath) {
            task.arguments = ["-a", "Google Chrome", "--args", "--app=\(urlStr)", "--window-size=1440,810"]
        } else if FileManager.default.fileExists(atPath: edgePath) {
            task.arguments = ["-a", "Microsoft Edge", "--args", "--app=\(urlStr)", "--window-size=1440,810"]
        } else {
            task.arguments = [urlStr]
        }
        try? task.run()
    }

    @objc private func copyChoiceText(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    @objc private func toggleIconStyle() {
        useMonoIcons = !useMonoIcons
        renderFrame()
    }

    @objc private func toggleWaitingLabel() {
        showWaitingLabel = !showWaitingLabel
        renderFrame()
    }

    @objc private func checkOnlineUpdateFromMenu() {
        checkOnlineUpdate(silent: false)
    }

    private func checkOnlineUpdate(silent: Bool) {
        guard let url = URL(string: "\(hubURL)/api/update/check") else { return }
        let req = URLRequest(url: url, timeoutInterval: 8.0)
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let self = self,
                  let raw = data,
                  let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else {
                return
            }
            let hasUpd = obj["hasUpdate"] as? Bool ?? false
            let latest = obj["latestVersion"] as? String
            let current = obj["currentVersion"] as? String
            DispatchQueue.main.async {
                if let c = current { self.currentVersion = c }
                self.availableVersion = hasUpd ? latest : nil
                if !silent {
                    let alert = NSAlert()
                    if hasUpd, let lv = latest {
                        let notes = obj["notes"] as? String ?? "包含最新猫猫功能与体验优化"
                        alert.messageText = "✨ 发现新版本 v\(lv)"
                        alert.informativeText = "当前版本：v\(self.currentVersion)\n更新说明：\(notes)\n\n点击「立即更新」将自动在线拉取新版并保留你的所有猫猫配置。"
                        alert.addButton(withTitle: "立即更新")
                        alert.addButton(withTitle: "稍后再说")
                        if alert.runModal() == .alertFirstButtonReturn {
                            self.triggerOnlineUpdate()
                        }
                    } else {
                        alert.messageText = "🐾 已经是最新版本（v\(self.currentVersion)）"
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
        var req = URLRequest(url: url, timeoutInterval: 30.0)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = "{}".data(using: .utf8)

        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let self = self else { return }
            let obj = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let ok = obj?["ok"] as? Bool ?? false
            let newVer = obj?["newVersion"] as? String ?? ""
            let errMsg = obj?["error"] as? String ?? "请检查网络连接后重试"
            DispatchQueue.main.async {
                if ok {
                    self.availableVersion = nil
                    if !newVer.isEmpty { self.currentVersion = newVer }
                    self.preloadIcons()
                    self.renderFrame()
                    let alert = NSAlert()
                    alert.messageText = "✅ 已成功更新到 v\(self.currentVersion)！"
                    alert.informativeText = "副屏页面会自动刷新生效（你的猫猫名字、位置与配置已完整保留）。如使用了 Chrome 扩展，记得在扩展页点一下刷新按钮 ↻。"
                    alert.addButton(withTitle: "太棒了")
                    alert.runModal()
                } else {
                    let alert = NSAlert()
                    alert.messageText = "更新未完成"
                    alert.informativeText = errMsg
                    alert.addButton(withTitle: "知道了")
                    alert.runModal()
                }
            }
        }.resume()
    }

    @objc private func quitAll() {
        if let url = URL(string: "\(hubURL)/api/shutdown") {
            var req = URLRequest(url: url, timeoutInterval: 1.5)
            req.httpMethod = "POST"
            req.httpBody = "{}".data(using: .utf8)
            let sem = DispatchSemaphore(value: 0)
            URLSession.shared.dataTask(with: req) { _, _, _ in
                sem.signal()
            }.resume()
            _ = sem.wait(timeout: .now() + 1.0)
        }
        NSApplication.shared.terminate(nil)
    }
}

// Entry point
let args = CommandLine.arguments
let hubURL = args.count > 1 ? args[1] : "http://127.0.0.1:8765"
let exePath = (args[0] as NSString).standardizingPath
let exeDir = (exePath as NSString).deletingLastPathComponent
let iconsDir = args.count > 2 ? args[2] : (exeDir as NSString).appendingPathComponent("icons")

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = CatMenuBarDelegate(hubURL: hubURL, iconsDir: iconsDir)
app.delegate = delegate
app.run()
