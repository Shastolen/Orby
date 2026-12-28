import Cocoa
import AVFoundation
import Speech
import Carbon.HIToolbox

// MARK: - instant commands (no language model): "type …", "open …", "press …", "google …", "play … on youtube" …
struct FAct {
    var type: String
    var text = ""
    var key = ""
    var mods: [String] = []
    var app = ""
    var url = ""
    var query = ""
}
func fact(_ t: String, _ f: (inout FAct) -> Void = { _ in }) -> FAct { var a = FAct(type: t); f(&a); return a }

enum FastPath {
    static let seps = [" and then ", " then ", " and ", ", ", ". "]
    static let fillers = ["please ", "hey ", "okay ", "ok ", "can you ", "could you ", "would you ", "i want you to ", "i want to ", "let's ", "lets ", "orby ", "sara ", "sha ", "yellow "]
    static let reserved: Set<String> = ["chat", "chatbot", "chat bot", "chat window", "chat panel", "the chat"]
    static let shortcuts: [String: (String, [String])] = [
        "close window": ("w", ["command"]),
        "new window": ("n", ["command"]), "save": ("s", ["command"]), "copy": ("c", ["command"]), "paste": ("v", ["command"]),
        "cut": ("x", ["command"]), "undo": ("z", ["command"]), "redo": ("z", ["command", "shift"]), "select all": ("a", ["command"]),
        "find": ("f", ["command"]), "refresh": ("r", ["command"]), "reload": ("r", ["command"]), "go back": ("[", ["command"]),
        "go forward": ("]", ["command"]), "screenshot": ("3", ["command", "shift"]),
        "enter": ("return", []), "return": ("return", [])
    ]
    static let browsers = ["safari", "google chrome", "firefox", "arc", "brave browser", "microsoft edge", "opera", "vivaldi"]
    static func isBrowser(_ n: String) -> Bool { return browsers.contains(n.lowercased()) }
    static let sites: [String: String] = [
        "claude": "claude.ai", "chatgpt": "chatgpt.com", "gemini": "gemini.google.com", "perplexity": "perplexity.ai",
        "youtube": "youtube.com", "google": "google.com", "gmail": "mail.google.com", "google drive": "drive.google.com", "drive": "drive.google.com",
        "calendar": "calendar.google.com", "google calendar": "calendar.google.com", "maps": "maps.google.com", "google maps": "maps.google.com",
        "github": "github.com", "stackoverflow": "stackoverflow.com", "stack overflow": "stackoverflow.com",
        "twitter": "x.com", "x": "x.com", "instagram": "instagram.com", "facebook": "facebook.com", "reddit": "reddit.com",
        "linkedin": "linkedin.com", "netflix": "netflix.com", "whatsapp": "web.whatsapp.com", "spotify": "open.spotify.com",
        "wikipedia": "wikipedia.org", "amazon": "amazon.com", "notion": "notion.so", "pinterest": "pinterest.com", "twitch": "twitch.tv"
    ]
    static let playVerbs = ["hit play on ", "press play on ", "start playing ", "start watching ", "put on ", "play ", "watch ", "stream "]

    /// "do <task>" forces action mode: instant if it matches a fast command, otherwise the model executes it right away.
    static func doTask(_ s: String) -> String? {
        let t = s.trimmed
        let low = t.lowercased()
        for p in ["do: ", "do - ", "do "] where low.hasPrefix(p) {
            let rest = String(t.dropFirst(p.count)).trimmed
            let r = rest.lowercased()
            if rest.isEmpty { return nil }
            for q in ["you ", "i ", "we ", "they ", "it ", "he ", "she ", "not ", "u "] where r.hasPrefix(q) { return nil }
            return rest
        }
        return nil
    }
    static func strip(_ s: String) -> String {
        var r = s.trimmed
        var changed = true
        while changed {
            changed = false
            for f in fillers where r.lowercased().hasPrefix(f) { r = String(r.dropFirst(f.count)); changed = true }
        }
        return r
    }
    static func clause(_ s: String) -> (String, String) {
        var best: Range<String.Index>?
        for sp in seps {
            if let r = s.range(of: sp, options: .caseInsensitive), best == nil || r.lowerBound < best!.lowerBound { best = r }
        }
        if let b = best { return (String(s[s.startIndex..<b.lowerBound]), String(s[b.upperBound...])) }
        return (s, "")
    }
    static func unquote(_ s: String) -> String { return s.trimmingCharacters(in: CharacterSet(charactersIn: "\"“”' ")) }
    static func domain(_ n: String) -> String? {
        let l = n.lowercased()
        if l.hasPrefix("http://") || l.hasPrefix("https://") { return n }
        guard !l.contains(" "), let dot = l.lastIndex(of: "."), l.distance(from: dot, to: l.endIndex) >= 3, l.first != "." else { return nil }
        return "https://" + n
    }
    static func site(_ raw: String) -> String? {
        var n = raw.lowercased().trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        if n.hasPrefix("the ") { n.removeFirst(4) }
        for sfx in [" website", " site", " web app", " in the browser"] where n.hasSuffix(sfx) { n.removeLast(sfx.count) }
        return sites[n].map { "https://" + $0 }
    }
    static func playCommand(_ input: String) -> [FAct]? {
        let s = unquote(strip(input))
        let low = s.lowercased()
        guard let verb = playVerbs.first(where: { low.hasPrefix($0) }) else { return nil }
        var title = String(s.dropFirst(verb.count)).trimmed
        var onYT = false
        for sep in [" on ", " in ", " at ", " from "] {
            if let r = title.range(of: sep, options: [.caseInsensitive, .backwards]) {
                let cand = String(title[r.upperBound...]).lowercased().trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
                if cand == "youtube" || cand == "you tube" { onYT = true; title = String(title[..<r.lowerBound]).trimmed; break }
            }
        }
        let mentionsVideo = [" video", " videos", " clip", " clips", "video of ", "videos of ", "video about ", "videos about "].contains(where: { title.lowercased().contains($0) })
        guard onYT || mentionsVideo else { return nil }
        var query = title
        for prefix in ["a video of ", "the video of ", "video of ", "a video about ", "the video about ", "video about ", "a video ", "the video ", "a clip of ", "the clip of ", "clip of "] {
            if query.lowercased().hasPrefix(prefix) { query = String(query.dropFirst(prefix.count)); break }
        }
        for suffix in [" youtube videos", " youtube video", " videos", " video", " clips", " clip"] {
            if query.lowercased().hasSuffix(suffix) { query = String(query.dropLast(suffix.count)); break }
        }
        for article in ["a ", "an ", "the "] where query.lowercased().hasPrefix(article) { query = String(query.dropFirst(article.count)); break }
        query = query.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        guard !query.isEmpty else { return nil }
        return [fact("play_video") { $0.query = query }]
    }
    static func parse(_ input: String, voice: Bool = false) -> [FAct]? {
        if let p = playCommand(input) { return p }
        var rest = strip(input)
        var out: [FAct] = []
        var ctx: String? = nil
        while !rest.isEmpty {
            if !out.isEmpty, let p = playCommand(rest) { out += p; break }
            guard let (a, r) = one(rest, ctx: ctx, voice: voice) else { return nil }
            if a.type == "launch", isBrowser(a.app) { ctx = a.app }
            if a.type == "open_url", !a.app.isEmpty { ctx = a.app }
            out.append(a)
            rest = strip(r)
        }
        return out.isEmpty ? nil : out
    }
    static func one(_ s: String, ctx: String?, voice: Bool) -> (FAct, String)? {
        let low = s.lowercased()
        func after(_ ps: [String]) -> (String, String)? {
            for p in ps where low.hasPrefix(p + " ") { return (p, String(s.dropFirst(p.count + 1))) }
            return nil
        }

        // "in safari open claude" / "on chrome search cats"
        if let (_, t) = after(["in", "on", "using", "inside"]) {
            let words = t.split(separator: " ").map(String.init)
            if words.count >= 1 {
                for n in stride(from: min(words.count, 3), through: 1, by: -1) {
                    let cand = words[0..<n].joined(separator: " ")
                    guard let app = Apps.resolve(cand) else { continue }
                    let remainder = words[n...].joined(separator: " ").trimmed
                    if remainder.isEmpty { return (fact("launch") { $0.app = app.name }, "") }
                    guard let (a, r) = one(strip(remainder), ctx: app.name, voice: voice) else { return nil }
                    return (a, r)
                }
            }
            return nil
        }
        // "type hello there" types exactly that, instantly, into whatever app you were in
        if let (_, t) = after(["type", "dictate"]) {
            var txt = unquote(t)
            if voice, txt.hasSuffix("."), !txt.hasSuffix("..") { txt.removeLast() }
            return (fact("type") { $0.text = txt }, "")
        }
        if let (_, t) = after(["say", "repeat after me"]) { return (fact("say") { $0.text = unquote(t) }, "") }
        // "google cats" opens Google right away; a bare "search …" is left to the brain (it reads results and answers)
        if let (_, t) = after(["google"]) {
            let q = unquote(t)
            return (fact("open_url") { $0.url = "https://www.google.com/search?q=" + enc(q); $0.app = ctx ?? "" }, "")
        }
        if ctx != nil, let (_, t) = after(["search for", "search"]) {
            let q = unquote(t)
            return (fact("open_url") { $0.url = "https://www.google.com/search?q=" + enc(q); $0.app = ctx ?? "" }, "")
        }
        if let (_, t) = after(["press", "hit"]) {
            let (c, r) = clause(t)
            let toks = c.lowercased().split(whereSeparator: { $0 == " " || $0 == "+" }).map(String.init)
            guard let k0 = toks.last else { return nil }
            let k = keyAlias[k0] ?? k0
            guard keyCodes[k] != nil || k.count == 1 else { return nil }
            let mods = toks.dropLast().filter { ["command", "cmd", "shift", "option", "alt", "control", "ctrl"].contains($0) }
            return (fact("key") { $0.key = k; $0.mods = Array(mods) }, r)
        }
        if let (_, t) = after(["scroll"]) {
            let d = t.lowercased()
            if d.hasPrefix("up") { return (fact("scroll") { $0.text = "up" }, "") }
            if d.hasPrefix("down") { return (fact("scroll") { $0.text = "down" }, "") }
        }
        if let (verb, t) = after(["open", "launch", "start", "run", "switch to", "go to", "goto", "visit"]) {
            let (c, r) = clause(t)
            var n = c.trimmed
            if reserved.contains(n.lowercased()) { return nil }
            var target: String? = ctx
            for sep in [" in ", " on ", " using ", " with "] {
                if let rg = n.range(of: sep, options: [.caseInsensitive, .backwards]), let app = Apps.resolve(String(n[rg.upperBound...])) {
                    target = app.name
                    n = String(n[..<rg.lowerBound]).trimmed
                    break
                }
            }
            let name = n
            let preferSite = target != nil || ["go to", "goto", "visit"].contains(verb)
            func asSite() -> (FAct, String)? {
                if let u = domain(name) ?? site(name) { return (fact("open_url") { $0.url = u; $0.app = target ?? "" }, r) }
                return nil
            }
            func asApp() -> (FAct, String)? {
                if target == nil || target == ctx, let app = Apps.resolve(name) { return (fact("launch") { $0.app = app.name }, r) }
                return nil
            }
            if preferSite { return asSite() ?? asApp() }
            return asApp() ?? asSite()
        }
        if let (_, t) = after(["quit", "exit", "close"]) {
            let (c, r) = clause(t)
            if let app = Apps.resolve(c) { return (fact("quit") { $0.app = app.name }, r) }
        }
        let (c, r) = clause(s)
        let k = c.lowercased().trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        if let sc = shortcuts[k] { return (fact("key") { $0.key = sc.0; $0.mods = sc.1 }, r) }
        return nil
    }
}

/// Runs instant actions in order; stops at the first failure.
func runFast(_ acts: [FAct]) -> (Bool, String) {
    var done: [String] = []
    let g = cancelGen
    for (i, a) in acts.enumerated() {
        if g != cancelGen { return (false, "Cancelled") }
        let r = execFastOne(a)
        if !r.0 { return (false, r.1) }
        done.append(r.1)
        if i < acts.count - 1, a.type == "launch" || a.type == "open_url" { usleep(900_000) }
    }
    return (true, done.joined(separator: ", "))
}
func execFastOne(_ a: FAct) -> (Bool, String) {
    switch a.type {
    case "type":
        if !AXIsProcessTrusted() { return (false, axMsg) }
        if !focusExternal() { return (false, "I can't tell which app to type into. Click the app first, then try again.") }
        typeTextFast(a.text)
        return (true, "Typed")
    case "key":
        if !AXIsProcessTrusted() { return (false, axMsg) }
        focusExternal()
        if pressKeyFast(a.key, a.mods) { return (true, "Pressed " + a.key) }
        return (false, "I don't know the key " + a.key)
    case "scroll":
        if !AXIsProcessTrusted() { return (false, axMsg) }
        focusExternal()
        scrollWheelBy(a.text == "up" ? 10 : -10)
        return (true, "Scrolled " + a.text)
    case "launch":
        guard let app = Apps.resolve(a.app) else { return (false, "I couldn't find an app called " + a.app) }
        return Apps.launch(app) ? (true, "Opened " + app.name) : (false, "I couldn't open " + app.name)
    case "quit":
        let n = a.app.lowercased()
        let me = getpid()
        guard let r = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName?.lowercased() == n && $0.processIdentifier != me }) else { return (false, a.app + " isn't running") }
        r.terminate()
        return (true, "Quit " + a.app)
    case "open_url":
        guard let url = URL(string: a.url) else { return (false, "That link looks broken") }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        var appURL: URL? = nil
        if !a.app.isEmpty, let ap = Apps.resolve(a.app) { appURL = ap.url }
        else { appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") }
        if let ap = appURL { NSWorkspace.shared.open([url], withApplicationAt: ap, configuration: cfg, completionHandler: nil) }
        else { NSWorkspace.shared.open(url) }
        return (true, "Opened " + (url.host ?? a.url))
    case "play_video":
        let q = a.query
        let r = safariTool(["action": "open_url", "url": "https://www.youtube.com/results?search_query=" + enc(q), "new_tab": true])
        if let t = r["text"] as? String, t.hasPrefix("Safari error") { return (false, t) }
        let pick = "(function(){var a=document.querySelector('ytd-video-renderer a#video-title')||document.querySelector('a[href*=\"/watch?v=\"]');if(a&&a.href){location.href=a.href;return 'ok'}return 'none'})()"
        var res = safariJS(pick)
        if !res.1 { return (false, res.0) }
        var tries = 0
        while res.0 != "ok" && tries < 8 { tries += 1; Thread.sleep(forTimeInterval: 0.5); res = safariJS(pick) }
        if res.0 != "ok" { return (false, "I opened YouTube but couldn't pick a video") }
        for _ in 0..<20 {
            Thread.sleep(forTimeInterval: 0.3)
            if safariJS("document.readyState").0 == "complete" { break }
        }
        Thread.sleep(forTimeInterval: 0.8)
        if safariJS("(function(){var v=document.querySelector('video');return v?(v.paused?'paused':'playing'):'none'})()").0 == "paused" {
            if AXIsProcessTrusted() { tapKey(40, []) }   // Safari blocks scripted autoplay; a real "k" keypress starts it
        }
        return (true, "Playing " + q)
    case "say":
        DispatchQueue.main.async { appRef.mouth.say(a.text) }
        return (true, "Said it")
    default:
        return (false, "I can't do that one instantly")
    }
}


// MARK: - type mode: live dictation straight into the focused app, no model
let orbyTag: Int64 = 0x4F524259
func postKey(_ code: CGKeyCode, _ flags: CGEventFlags = [], _ text: [UInt16]? = nil) {
    for d in [true, false] {
        let e = CGEvent(keyboardEventSource: evSrc, virtualKey: code, keyDown: d)
        if let t = text { e?.keyboardSetUnicodeString(stringLength: t.count, unicodeString: t) }
        e?.flags = flags
        e?.setIntegerValueField(.eventSourceUserData, value: orbyTag)
        e?.post(tap: .cghidEventTap)
    }
    usleep(1200)
}

final class Dictation {
    private let engine = AVAudioEngine()
    private let rec: SFSpeechRecognizer? = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) ?? SFSpeechRecognizer()
    private let lock = NSLock()
    private var req: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let keys = DispatchQueue(label: "orby.type")
    private var typed = ""            // current segment as it appears on screen
    private var lastSegment = 0       // length of the previous one, for "scratch that"
    private var prevPartial = ""      // previous partial result, to find the words that stopped changing
    private var lastFull = ""         // newest full text of this segment
    private var tail: Character? = nil // last character typed in this session (decides capitalisation)
    private var gen = 0
    private var silence: Timer?
    private var idle: Timer?
    private var monitors: [Any] = []
    private var lastFront: pid_t = 0
    var on = false
    var onStop: (() -> Void)?

    func start() -> Bool {
        guard !on, let r = rec, r.isAvailable else { return false }
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0 else { return false }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in
            guard let s = self else { return }
            s.lock.lock(); let q = s.req; s.lock.unlock()
            q?.append(buf)
        }
        engine.prepare()
        do { try engine.start() } catch { input.removeTap(onBus: 0); return false }
        on = true; typed = ""; lastSegment = 0; prevPartial = ""; lastFull = ""; tail = nil
        // if you click or type yourself, stop editing what is already on screen
        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .leftMouseDown], handler: { [weak self] e in
            if e.cgEvent?.getIntegerValueField(.eventSourceUserData) == orbyTag { return }
            if e.type == .keyDown && (e.keyCode == 63 || e.modifierFlags.contains(.function)) { return }
            self?.newSegment(space: false)
            self?.tail = nil
        }) { monitors.append(m) }
        newTask()
        bumpIdle()
        HUD.show("⌨︎ Type mode on. Press Fn + Space again to stop.")
        return true
    }
    private func bumpIdle() {
        idle?.invalidate()
        idle = Timer.scheduledTimer(withTimeInterval: 180, repeats: false) { [weak self] _ in self?.stop() }
    }
    private func newTask() {
        gen += 1; let mine = gen
        silence?.invalidate()
        task?.cancel()
        prevPartial = ""; lastFull = ""
        let r = SFSpeechAudioBufferRecognitionRequest()
        r.shouldReportPartialResults = true
        if #available(macOS 13.0, *) { r.addsPunctuation = true }
        if rec?.supportsOnDeviceRecognition == true { r.requiresOnDeviceRecognition = true }
        lock.lock(); req = r; lock.unlock()
        task = rec?.recognitionTask(with: r) { [weak self] res, err in
            DispatchQueue.main.async {
                guard let s = self, s.on, mine == s.gen else { return }
                if let res = res { s.hear(res.bestTranscription.formattedString, final: res.isFinal) }
                else if err != nil {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { if s.on && mine == s.gen { s.newSegment(space: true) } }
                }
            }
        }
    }
    func newSegment(space: Bool) {
        guard on else { return }
        if space && !typed.isEmpty && !typed.hasSuffix("\n") { apply(typed + " ") }
        if !typed.isEmpty { lastSegment = typed.count; tail = typed.last; typed = "" }
        newTask()
    }
    /// longest common start of two partial results, cut back to a word boundary: those words have stopped changing
    private func settled(_ a: String, _ b: String) -> String {
        let ac = Array(a), bc = Array(b)
        var i = 0
        while i < ac.count && i < bc.count && ac[i] == bc[i] { i += 1 }
        guard i > 0 else { return "" }
        var cut = i
        while cut > 0 && !bc[cut - 1].isWhitespace { cut -= 1 }
        return String(bc[0..<cut])
    }
    /// the recognizer capitalises the start of every new segment: keep that only after a full stop or a new line
    private func fixCase(_ t: String) -> String {
        guard let f = t.first, f.isUppercase, let last = tail else { return t }
        if ".!?\n".contains(last) { return t }
        let chars = Array(t)
        if chars.count > 1 && chars[1].isUppercase { return t }                       // NASA, I'm
        if chars.count > 1 && (chars[1] == "'" || chars[1] == "’" || chars[1] == " ") && f == "I" { return t }
        return String(f).lowercased() + String(t.dropFirst())
    }
    private func hear(_ raw: String, final: Bool) {
        bumpIdle()
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        if front != lastFront && !typed.isEmpty { lastFront = front; newSegment(space: false); return }
        lastFront = front
        let cmd = raw.lowercased().trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        if cmd == "sos" || cmd == "s o s" { appRef.sos(); return }
        if cmd.hasSuffix("stop typing") || cmd == "cancel" || cmd == "stop type mode" {
            apply(""); typed = ""; stop(); return
        }
        if cmd == "scratch that" {
            apply("")
            let n = lastSegment; lastSegment = 0
            keys.async { for _ in 0..<n { postKey(51) } }
            typed = ""; newTask(); return
        }
        var t = raw
        for (say, out) in [("new paragraph", "\n\n"), ("new line", "\n")] {
            t = t.replacingOccurrences(of: "\\s*\\b\(say)\\b[.,]?\\s*", with: out, options: [.regularExpression, .caseInsensitive])
        }
        t = fixCase(t)
        // the recognizer sometimes restarts its text after a pause: keep what is there
        if typed.count > 12 && t.count < typed.count / 2 && t.commonPrefix(with: typed, options: .caseInsensitive).count < 3 {
            apply(typed + " "); lastSegment = typed.count; tail = typed.last; typed = ""
        }
        let before = prevPartial
        prevPartial = t; lastFull = t
        if final { apply(t) }
        else {
            // only type words that have stopped changing: far fewer corrections on screen
            let target = settled(before, t)
            if !(typed.hasPrefix(target) && target.count <= typed.count) || target.count > typed.count { apply(target) }
        }
        HUD.show("⌨︎ " + t)
        silence?.invalidate()
        if final { newSegment(space: true) }
        else { silence = Timer.scheduledTimer(withTimeInterval: 0.9, repeats: false) { [weak self] _ in
            guard let s = self, s.on else { return }
            s.apply(s.lastFull); s.newSegment(space: true) } }
    }
    /// edit the screen from `typed` to `new` with the fewest backspaces
    private func apply(_ new: String) {
        let old = Array(typed), neu = Array(new)
        var i = 0
        while i < old.count && i < neu.count && old[i] == neu[i] { i += 1 }
        let del = old.count - i
        let add = Array(neu[i...])
        typed = new
        keys.async {
            for _ in 0..<del { postKey(51) }
            for c in add {
                if c == "\n" { postKey(36, .maskShift) } else { postKey(0, [], Array(String(c).utf16)) }
            }
        }
    }
    func stop() {
        guard on else { return }
        on = false; gen += 1
        silence?.invalidate(); idle?.invalidate()
        engine.stop(); engine.inputNode.removeTap(onBus: 0)
        lock.lock(); req = nil; lock.unlock()
        task?.cancel(); task = nil
        for m in monitors { NSEvent.removeMonitor(m) }
        monitors = []
        HUD.show("Type mode off", hide: 1.2)
        onStop?()
    }
}

// MARK: - Fn + Space: toggles type mode from any app (an event tap so macOS itself never sees the keystroke)
final class FnSpace {
    static var tap: CFMachPort?
    static var installed: Bool { return tap != nil }
    @discardableResult
    static func install() -> Bool {
        if tap != nil { return true }
        guard AXIsProcessTrusted() else { return false }
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue) | CGEventMask(1 << CGEventType.keyUp.rawValue)
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
            callback: { _, type, event, _ in
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let t = FnSpace.tap { CGEvent.tapEnable(tap: t, enable: true) }
                    return Unmanaged.passUnretained(event)
                }
                guard type == .keyDown || type == .keyUp else { return Unmanaged.passUnretained(event) }
                if event.getIntegerValueField(.eventSourceUserData) == orbyTag { return Unmanaged.passUnretained(event) }
                guard event.getIntegerValueField(.keyboardEventKeycode) == 49, event.flags.contains(.maskSecondaryFn) else { return Unmanaged.passUnretained(event) }
                if type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                    DispatchQueue.main.async { appRef.fnSpace() }
                }
                return nil
            }, userInfo: nil) else { return false }
        tap = t
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        vlog("Fn+Space hotkey installed")
        return true
    }
}


func smartCommand(_ input: String) -> (() -> (Bool, String))? {
    var s = FastPath.strip(input).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?")))
    s = s.replacingOccurrences(of: "(?i)^(quickly|quick)[, ]+", with: "", options: .regularExpression)

    // "find X in downloads [and open it] [and move it to desktop]"
    if let m = rx("^(find|locate|open|get)( me)?( the| my| a)?( file)?( called| named)? (.+?) (in|from) (the |my )?(downloads|desktop|documents|pictures)( folder)?(.*)$", s).first {
        let verb = m[1].lowercased(), query = m[6], folder = m[9], tail = m[11].lowercased()
        return {
            let hits = findIn(folderPath(folder), query)
            guard var path = hits.first else { return (false, "I couldn't find \(query) in \(folder).") }
            lastFile = path
            var said = ["Found " + (path as NSString).lastPathComponent + (hits.count > 1 ? " (best of \(hits.count) matches)" : "")]
            if matches(tail, "pdf") {
                let r = toPDF(path); if !r.0 { return r }; path = r.1; said.append("made a PDF")
            }
            if let mv = rx("(move|copy)( it| that| the file)?( over)? (to|into|onto) (the |my )?(downloads|desktop|documents|pictures)", tail).first {
                let r = fileOp(mv[1], path, mv[6]); if !r.0 { return r }; path = lastFile; said.append(r.1)
            }
            if verb == "open" || matches(tail, "\\bopen\\b|on (my |the )?screen") {
                let r = fileOp("open", path, ""); if !r.0 { return r }; said.append("opened it")
            } else if said.count == 1 { _ = fileOp("reveal", path, "") }
            return (true, said.joined(separator: ", "))
        }
    }

    // "convert this to a pdf", "move it to desktop", "open this file"
    let thisPat = "(this|that|it|these|the selected|the selection)( file| files| image| photo| document)?"
    let targets = { () -> [String] in
        let sel = finderSelection()
        return !sel.isEmpty ? sel : (lastFile.isEmpty ? [] : [lastFile])
    }
    func each(_ f: @escaping (String) -> (Bool, String)) -> () -> (Bool, String) {
        return {
            let files = targets()
            if files.isEmpty { return (false, "Select a file in Finder first.") }
            let res = files.map { f($0) }
            return (res.allSatisfy { $0.0 }, res.map { $0.1 }.joined(separator: "\n"))
        }
    }
    if matches(s, "^(convert|turn|make|save|export) \(thisPat) (in ?to|to|as) (a )?pdf( file)?$") {
        return each { let r = toPDF($0); return r.0 ? (true, "Saved " + r.1) : r }
    }
    if let m = rx("^(move|copy) \(thisPat) (to|into|onto) (the |my )?(downloads|desktop|documents|pictures)( folder)?$", s).first {
        return each { fileOp(m[1].lowercased(), $0, m[6]) }
    }
    if matches(s, "^(open|show) (this|that|it|the selected)( file| image| photo| document)?( on (my |the )?screen)?$") {
        return each { fileOp("open", $0, "") }
    }
    return nil
}

