import Cocoa
import WebKit

// MARK: - Spotify night-sky screen (full-screen black overlay with a lyrics constellation)
final class SpotWin: NSWindow {
    override var canBecomeKey: Bool { return true }
    override var canBecomeMain: Bool { return true }
}
final class SpotBlack: NSView {
    var onClick: (() -> Void)?
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { return true }
}
func httpReq(_ urlStr: String, method: String, headers: [String: String], body: String?, timeout: Double) -> (Int, String) {
    guard let url = URL(string: urlStr) else { return (0, "bad url") }
    var req = URLRequest(url: url, timeoutInterval: timeout)
    req.httpMethod = method
    for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
    if let b = body { req.httpBody = b.data(using: .utf8) }
    var out = ""
    var code = 0
    let sem = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: req) { data, resp, err in
        code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if let d = data { out = String(data: d.prefix(2_000_000), encoding: .utf8) ?? "" }
        else if let e = err { out = e.localizedDescription }
        sem.signal()
    }.resume()
    _ = sem.wait(timeout: .now() + timeout + 2)
    return (code, out)
}
extension App {
    func spotShow() {
        if spotOn { return }
        spotOn = true
        spotMigrate()
        NSApp.activate(ignoringOtherApps: true)
        let screens = NSScreen.screens
        if screens.isEmpty { spotOn = false; return }
        spotActivity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled, .idleSystemSleepDisabled], reason: "Night Sky is on screen")
        NSApp.presentationOptions = [.hideDock, .hideMenuBar]
        spotMouse = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .scrollWheel]) { [weak self] e in
            guard let s = self, s.spotOn, let v = s.spotWV else { return e }
            let now = Date()
            let mag: Double = e.type == .mouseMoved ? Double(abs(e.deltaX) + abs(e.deltaY)) : 99
            if mag >= 99 || now.timeIntervalSince(s.spotLastWake) > 0.03 {
                s.spotLastWake = now
                v.evaluateJavaScript("window.wake&&wake(\(mag))", completionHandler: nil)
            }
            return e
        }
        let primary = NSScreen.main ?? screens[0]
        let lvl = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        for sc in screens {
            let w: NSWindow
            if sc == primary {
                let sw = SpotWin(contentRect: sc.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                let conf = WKWebViewConfiguration()
                conf.userContentController.add(self, name: "native")
                let wv = WV(frame: NSRect(origin: .zero, size: sc.frame.size), configuration: conf)
                wv.setValue(false, forKey: "drawsBackground")
                wv.autoresizingMask = [.width, .height]
                sw.acceptsMouseMovedEvents = true
                sw.contentView = wv
                wv.navigationDelegate = self
                spotWV = wv
                pageFor[ObjectIdentifier(wv)] = "spot"
                loadPage(wv, "spot")
                w = sw
            } else {
                let bw = NSWindow(contentRect: sc.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                let v = SpotBlack(frame: NSRect(origin: .zero, size: sc.frame.size))
                v.onClick = { [weak self] in self?.spotHide() }
                bw.contentView = v
                w = bw
            }
            w.isReleasedWhenClosed = false
            w.backgroundColor = .black
            w.isOpaque = true
            w.hasShadow = false
            w.level = lvl
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            w.setFrame(sc.frame, display: true)
            w.alphaValue = 0
            w.orderFrontRegardless()
            spotWins.append(w)
        }
        spotWins.first?.makeKey()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.35
            for w in self.spotWins { w.animator().alphaValue = 1 }
        }, completionHandler: nil)
        spotObs = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.spotRaise() }
    }
    /// bring over the Spotify sign-in and settings from the standalone Night Sky app
    func spotMigrate() {
        let fm = FileManager.default
        let from = HOME + "/.nightsky/spot.json", to = DATA + "/spot.json"
        func date(_ p: String) -> Date? { return (try? fm.attributesOfItem(atPath: p))?[.modificationDate] as? Date }
        guard let a = date(from) else { return }
        if let b = date(to), b >= a { return }
        try? fm.removeItem(atPath: to)
        try? fm.copyItem(atPath: from, toPath: to)
    }
    func spotRaise() {
        guard spotOn else { return }
        let lvl = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        for w in spotWins { w.level = lvl; w.orderFrontRegardless() }
        spotWins.first?.makeKey()
    }
    func spotHide() {
        guard spotOn else { return }
        spotOn = false
        if let a = spotActivity { ProcessInfo.processInfo.endActivity(a); spotActivity = nil }
        if let m = spotMouse { NSEvent.removeMonitor(m); spotMouse = nil }
        NSApp.presentationOptions = []
        if let o = spotObs { NotificationCenter.default.removeObserver(o); spotObs = nil }
        let wins = spotWins
        spotWins = []
        if let wv = spotWV {
            wv.configuration.userContentController.removeScriptMessageHandler(forName: "native")
            pageFor.removeValue(forKey: ObjectIdentifier(wv))
        }
        spotWV = nil
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.25
            for w in wins { w.animator().alphaValue = 0 }
        }, completionHandler: {
            for w in wins { w.orderOut(nil) }
        })
    }
    func spotReply(_ id: Int, _ v: String) {
        guard let wv = spotWV else { return }
        let m: [String: Any] = ["id": id, "v": v]
        callJS(wv, "Spot.reply", m)
    }
    func spotMsg(_ b: [String: Any]) {
        let cmd = (b["cmd"] as? String) ?? ""
        let id = (b["id"] as? Int) ?? 0
        switch cmd {
        case "exit":
            spotHide()
        case "load":
            let s = (try? String(contentsOfFile: DATA + "/spot.json", encoding: .utf8)) ?? "{}"
            spotReply(id, s)
        case "save":
            if let s = b["data"] as? String {
                let p = DATA + "/spot.json"
                try? s.write(toFile: p, atomically: true, encoding: .utf8)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: p)
            }
        case "np":
            DispatchQueue.global(qos: .userInitiated).async {
                let pg = runProc("/usr/bin/pgrep", ["-x", "Spotify"], timeout: 2)
                if pg.code != 0 { self.spotReply(id, "OFF"); return }
                let lines = [
                    "tell application \"Spotify\"",
                    "if player state is stopped then return \"IDLE\"",
                    "set t to current track",
                    "set aw to \"\"",
                    "try",
                    "set aw to artwork url of t",
                    "end try",
                    "set su to \"\"",
                    "try",
                    "set su to spotify url of t",
                    "end try",
                    "return (name of t) & tab & (artist of t) & tab & (album of t) & tab & (duration of t) & tab & (player position) & tab & (player state as text) & tab & su & tab & aw & tab & (sound volume) & tab & (shuffling as text) & tab & (repeating as text)",
                    "end tell"
                ]
                let r = osa(lines, timeout: 5)
                self.spotReply(id, r.2 == 0 ? r.0 : "ERR:" + r.1)
            }
        case "launch":
            DispatchQueue.global(qos: .userInitiated).async {
                let fm = FileManager.default
                let cands = ["/Applications/Spotify.app", HOME + "/Applications/Spotify.app"]
                guard let p = cands.first(where: { fm.fileExists(atPath: $0) }) else { self.spotReply(id, "MISSING"); return }
                if runProc("/usr/bin/pgrep", ["-x", "Spotify"], timeout: 2).code != 0 {
                    _ = runProc("/usr/bin/open", ["-g", "-j", "-a", p], timeout: 10)
                }
                self.spotReply(id, "OK")
            }
        case "http":
            let url = (b["url"] as? String) ?? ""
            let method = (b["method"] as? String) ?? "GET"
            let headers = (b["headers"] as? [String: String]) ?? [:]
            let body = b["body"] as? String
            DispatchQueue.global(qos: .userInitiated).async {
                let r = httpReq(url, method: method, headers: headers, body: body, timeout: 14)
                let m: [String: Any] = ["status": r.0, "body": r.1]
                self.spotReply(id, jsonString(m))
            }
        case "sh":
            let command = (b["command"] as? String) ?? ""
            let secs = (b["timeout"] as? NSNumber)?.doubleValue ?? 30
            DispatchQueue.global(qos: .userInitiated).async {
                let r = runProc("/bin/zsh", ["-c", command], timeout: secs)
                self.spotReply(id, r.out.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        case "open":
            if let u = b["url"] as? String, let url = URL(string: u) {
                for w in spotWins { w.level = .normal }
                NSWorkspace.shared.open(url)
            }
            spotReply(id, "ok")
        case "img":
            let urlS = (b["url"] as? String) ?? ""
            DispatchQueue.global(qos: .utility).async {
                guard let u = URL(string: urlS), u.scheme == "https" || u.scheme == "http" else { self.spotReply(id, ""); return }
                var rq = URLRequest(url: u, timeoutInterval: 12)
                rq.setValue("Orby", forHTTPHeaderField: "User-Agent")
                let sem = DispatchSemaphore(value: 0)
                var out = ""
                URLSession.shared.dataTask(with: rq) { data, resp, _ in
                    if let d = data, d.count > 0, d.count < 4_000_000 {
                        let mime = (resp as? HTTPURLResponse)?.mimeType ?? "image/jpeg"
                        out = "data:" + mime + ";base64," + d.base64EncodedString()
                    }
                    sem.signal()
                }.resume()
                _ = sem.wait(timeout: .now() + 14)
                self.spotReply(id, out)
            }
        case "idle":
            NSCursor.setHiddenUntilMouseMoves(true)
            spotReply(id, "ok")
        case "front":
            NSApp.activate(ignoringOtherApps: true)
            spotRaise()
            spotReply(id, "ok")
        default:
            break
        }
    }
}

