import Cocoa
import AVFoundation
import Speech
import WebKit

// MARK: - permissions: everything is asked once, up front, in one setup window
func automationStatus(_ bid: String, ask: Bool) -> Int {
    var addr = AEAddressDesc()
    let bytes = Array(bid.utf8)
    let made = bytes.withUnsafeBytes { raw in AECreateDesc(DescType(typeApplicationBundleID), raw.baseAddress, bytes.count, &addr) }
    if made != 0 { return -600 }
    defer { AEDisposeDesc(&addr) }
    return Int(AEDeterminePermissionToAutomateTarget(&addr, AEEventClass(typeWildCard), AEEventID(typeWildCard), ask))
}
struct PermDef { let id: String; let title: String; let why: String; let group: String; let core: Bool; let bundle: String }
var permDefs: [PermDef] { return [
    PermDef(id: "mic", title: "Microphone", why: "Hear you when you hold Fn or use type mode.", group: "core", core: true, bundle: ""),
    PermDef(id: "speech", title: "Speech Recognition", why: "Turns your voice into text, on this Mac.", group: "core", core: true, bundle: ""),
    PermDef(id: "accessibility", title: "Accessibility", why: "Types, clicks and presses keys for you. Also makes Fn + Space work everywhere.", group: "core", core: true, bundle: ""),
    PermDef(id: "input", title: "Input Monitoring", why: "Sees the Fn key while another app is in front.", group: "core", core: false, bundle: ""),
    PermDef(id: "screen", title: "Screen Recording", why: "Lets Orby see your screen when you ask. Needs a restart of Orby after you allow it.", group: "core", core: false, bundle: ""),
    PermDef(id: "camera", title: "Camera", why: "Only used when you say “look at me”.", group: "core", core: false, bundle: ""),
    PermDef(id: "a:com.apple.Safari", title: "Safari", why: "Browser control.", group: "apps", core: true, bundle: "com.apple.Safari"),
    PermDef(id: "a:com.apple.systemevents", title: "System Events", why: "Keyboard and window helpers.", group: "apps", core: true, bundle: "com.apple.systemevents"),
    PermDef(id: "a:com.apple.finder", title: "Finder", why: "Files, selection, trash.", group: "apps", core: false, bundle: "com.apple.finder"),
    PermDef(id: "a:com.spotify.client", title: "Spotify", why: "Night Sky and music control.", group: "apps", core: false, bundle: "com.spotify.client"),
    PermDef(id: "a:com.apple.Music", title: "Music", why: "Music control.", group: "apps", core: false, bundle: "com.apple.Music"),
    PermDef(id: "a:com.apple.iCal", title: "Calendar", why: "Events and agenda.", group: "apps", core: false, bundle: "com.apple.iCal"),
    PermDef(id: "a:com.apple.reminders", title: "Reminders", why: "Reminders.", group: "apps", core: false, bundle: "com.apple.reminders"),
    PermDef(id: "a:com.apple.Notes", title: "Notes", why: "Notes.", group: "apps", core: false, bundle: "com.apple.Notes"),
    PermDef(id: "a:com.apple.mail", title: "Mail", why: "Reads mail and writes drafts.", group: "apps", core: false, bundle: "com.apple.mail"),
    PermDef(id: "a:com.apple.MobileSMS", title: "Messages", why: "Sends iMessages after you confirm.", group: "apps", core: false, bundle: "com.apple.MobileSMS"),
    PermDef(id: "a:com.apple.AddressBook", title: "Contacts", why: "Looks up phone numbers and emails.", group: "apps", core: false, bundle: "com.apple.AddressBook")
] }
func avState(_ t: AVMediaType) -> String {
    switch AVCaptureDevice.authorizationStatus(for: t) { case .authorized: return "ok"; case .notDetermined: return "ask"; default: return "no" }
}
func permState(_ d: PermDef) -> String {
    switch d.id {
    case "mic": return avState(.audio)
    case "camera": return avState(.video)
    case "speech":
        switch SFSpeechRecognizer.authorizationStatus() { case .authorized: return "ok"; case .notDetermined: return "ask"; default: return "no" }
    case "accessibility": return AXIsProcessTrusted() ? "ok" : "ask"
    case "screen": return CGPreflightScreenCaptureAccess() ? "ok" : "ask"
    case "input": return CGPreflightListenEventAccess() ? "ok" : "ask"
    default:
        let st = automationStatus(d.bundle, ask: false)
        if st == 0 { return "ok" }
        if st == -1743 { return "no" }
        return "ask"
    }
}
func permInstalled(_ d: PermDef) -> Bool {
    if d.bundle.isEmpty { return true }
    return NSWorkspace.shared.urlForApplication(withBundleIdentifier: d.bundle) != nil
}
func askAutomation(_ bid: String) {
    var launched = false
    if NSRunningApplication.runningApplications(withBundleIdentifier: bid).isEmpty, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false; cfg.hides = true
        let sem = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in sem.signal() }
        _ = sem.wait(timeout: .now() + 8)
        for _ in 0..<24 { if !NSRunningApplication.runningApplications(withBundleIdentifier: bid).isEmpty { break }; Thread.sleep(forTimeInterval: 0.25) }
        Thread.sleep(forTimeInterval: 1.2)
        launched = true
    }
    _ = automationStatus(bid, ask: true)          // shows the system dialog; waits for your answer
    if launched && bid != "com.apple.finder" && bid != "com.apple.systemevents" {
        NSRunningApplication.runningApplications(withBundleIdentifier: bid).forEach { $0.terminate() }
    }
}
func permRequest(_ d: PermDef) {
    switch d.id {
    case "mic": let sem = DispatchSemaphore(value: 0); AVCaptureDevice.requestAccess(for: .audio) { _ in sem.signal() }; _ = sem.wait(timeout: .now() + 120)
    case "camera": let sem = DispatchSemaphore(value: 0); AVCaptureDevice.requestAccess(for: .video) { _ in sem.signal() }; _ = sem.wait(timeout: .now() + 120)
    case "speech": let sem = DispatchSemaphore(value: 0); SFSpeechRecognizer.requestAuthorization { _ in sem.signal() }; _ = sem.wait(timeout: .now() + 120)
    case "accessibility": _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    case "screen": _ = CGRequestScreenCaptureAccess()
    case "input": _ = CGRequestListenEventAccess()
    default: askAutomation(d.bundle)
    }
}
extension App {
    func permItems() -> [[String: Any]] {
        return permDefs.filter { permInstalled($0) }.map { d in
            ["id": d.id, "title": d.title, "why": d.why, "group": d.group, "core": d.core, "state": permState(d)]
        }
    }
    func permPush() {
        guard let wv = permWV else { return }
        DispatchQueue.global(qos: .utility).async {
            let items = self.permItems()
            DispatchQueue.main.async { self.callJS(wv, "Setup.update", ["items": items, "busy": self.permRunning, "hotkey": FnSpace.installed]) }
        }
    }
    func showPerms() {
        if let w = permWin { NSApp.activate(ignoringOtherApps: true); w.makeKeyAndOrderFront(nil); permPush(); return }
        let conf = WKWebViewConfiguration()
        conf.userContentController.add(self, name: "native")
        let wv = WV(frame: NSRect(x: 0, y: 0, width: 560, height: 700), configuration: conf)
        wv.autoresizingMask = [.width, .height]
        wv.setValue(false, forKey: "drawsBackground")
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 700), styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isMovableByWindowBackground = true
        w.backgroundColor = NSColor(calibratedWhite: 0.07, alpha: 1)
        w.isReleasedWhenClosed = false
        w.contentView = wv
        w.center()
        permWV = wv; permWin = w
        pageFor[ObjectIdentifier(wv)] = "setup"
        loadPage(wv, "setup")
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        permTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
            guard let s = self else { return }
            if let w = s.permWin, !w.isVisible { s.closePerms(); return }
            s.permPush()
            if AXIsProcessTrusted() { FnSpace.install() }
            s.refreshMicAuth()
        }
    }
    func closePerms() {
        permTimer?.invalidate(); permTimer = nil
        if let wv = permWV {
            wv.configuration.userContentController.removeScriptMessageHandler(forName: "native")
            pageFor.removeValue(forKey: ObjectIdentifier(wv))
        }
        permWin?.orderOut(nil)
        permWin = nil; permWV = nil
    }
    func permOpenSettings(_ id: String) {
        var pane = "Privacy_Automation"
        switch id {
        case "mic": pane = "Privacy_Microphone"
        case "camera": pane = "Privacy_Camera"
        case "speech": pane = "Privacy_SpeechRecognition"
        case "accessibility": pane = "Privacy_Accessibility"
        case "screen": pane = "Privacy_ScreenCapture"
        case "input": pane = "Privacy_ListenEvent"
        default: break
        }
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane) { NSWorkspace.shared.open(u) }
    }
    func permMsg(_ b: [String: Any]) {
        let cmd = (b["cmd"] as? String) ?? ""
        switch cmd {
        case "ready": permPush()
        case "ask":
            let id = (b["id"] as? String) ?? ""
            guard let d = permDefs.first(where: { $0.id == id }) else { return }
            DispatchQueue.global(qos: .userInitiated).async { permRequest(d); self.permPush() }
        case "all":
            if permRunning { return }
            permRunning = true; permPush()
            DispatchQueue.global(qos: .userInitiated).async {
                // dialogs that wait for your answer first, the System Settings ones last
                let order = permDefs.filter { permInstalled($0) && permState($0) != "ok" }
                let quick = order.filter { !["accessibility", "screen", "input"].contains($0.id) }
                let slow = order.filter { ["accessibility", "screen", "input"].contains($0.id) }
                for d in quick + slow {
                    if permState(d) == "ok" { continue }
                    if permState(d) == "no" && !d.bundle.isEmpty { continue }       // already refused: only System Settings can change that
                    permRequest(d)
                    self.permPush()
                    Thread.sleep(forTimeInterval: slow.contains(where: { $0.id == d.id }) ? 1.6 : 0.4)
                }
                self.permRunning = false
                DispatchQueue.main.async { self.refreshMicAuth(); FnSpace.install(); self.permPush() }
            }
        case "open": permOpenSettings((b["id"] as? String) ?? "")
        case "done":
            settings["permsV"] = 2; saveSettings()
            refreshMicAuth(); FnSpace.install()
            closePerms()
            HUD.show("All set. Hold Fn to talk · Fn + Space to type.", hide: 4)
        case "relaunch":
            let path = Bundle.main.bundlePath
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "sleep 1; /usr/bin/open -n '" + path + "'"]
            try? p.run()
            NSApp.terminate(nil)
        default: break
        }
    }
}

