import Cocoa
import WebKit
import AVFoundation
import Speech
import Vision
import PDFKit
import Carbon.HIToolbox

let HOME = NSHomeDirectory()
let DATA = HOME + "/.orby"
var appRef: App!
var settings: [String: Any] = [:]
var memory: [String] = []

// MARK: - small helpers
func jsonString(_ obj: Any) -> String {
    if JSONSerialization.isValidJSONObject(obj),
       let d = try? JSONSerialization.data(withJSONObject: obj, options: []),
       let s = String(data: d, encoding: .utf8) { return s }
    return "null"
}
func clip(_ s: String, _ n: Int) -> String {
    if s.count <= n { return s }
    return String(s.prefix(n * 2 / 3)) + "\n…[truncated]…\n" + String(s.suffix(n / 3))
}
func str(_ a: [String: Any], _ k: String) -> String {
    if let s = a[k] as? String { return s }
    if let v = a[k] { return "\(v)" }
    return ""
}
func num(_ a: [String: Any], _ k: String, _ d: Double) -> Double {
    if let n = a[k] as? NSNumber { return n.doubleValue }
    if let s = a[k] as? String, let v = Double(s) { return v }
    return d
}
func flag(_ a: [String: Any], _ k: String, _ d: Bool) -> Bool {
    if let b = a[k] as? Bool { return b }
    if let s = a[k] as? String { return s.lowercased() == "true" || s == "yes" }
    return d
}
func expand(_ p: String) -> String { return (p as NSString).expandingTildeInPath }

func rx(_ pattern: String, _ s: String) -> [[String]] {
    guard let r = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
    let ns = s as NSString
    return r.matches(in: s, range: NSRange(location: 0, length: ns.length)).map { m in
        (0..<m.numberOfRanges).map { i in
            let rg = m.range(at: i)
            return rg.location == NSNotFound ? "" : ns.substring(with: rg)
        }
    }
}
func matches(_ s: String, _ pattern: String) -> Bool { return !rx(pattern, s).isEmpty }

func enc(_ s: String) -> String {
    var cs = CharacterSet.alphanumerics
    cs.insert(charactersIn: "-._~")
    return s.addingPercentEncoding(withAllowedCharacters: cs) ?? s
}

@discardableResult
func runProc(_ path: String, _ args: [String], input: String? = nil, timeout: Double = 30) -> (out: String, err: String, code: Int32) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:" + (env["PATH"] ?? "")
    p.environment = env
    let o = Pipe(), e = Pipe(), inPipe = Pipe()
    p.standardOutput = o
    p.standardError = e
    if input != nil { p.standardInput = inPipe } else { p.standardInput = FileHandle.nullDevice }
    let sem = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in sem.signal() }
    do { try p.run() } catch { return ("", "could not start: \(error.localizedDescription)", -1) }
    trackProc(p, true)
    defer { trackProc(p, false) }
    if let s = input {
        inPipe.fileHandleForWriting.write(s.data(using: .utf8) ?? Data())
        try? inPipe.fileHandleForWriting.close()
    }
    var od = Data(), ed = Data()
    let g = DispatchGroup()
    g.enter(); DispatchQueue.global().async { od = o.fileHandleForReading.readDataToEndOfFile(); g.leave() }
    g.enter(); DispatchQueue.global().async { ed = e.fileHandleForReading.readDataToEndOfFile(); g.leave() }
    var timedOut = false
    if sem.wait(timeout: .now() + timeout) == .timedOut {
        timedOut = true
        p.terminate()
        _ = sem.wait(timeout: .now() + 2)
    }
    _ = g.wait(timeout: .now() + 3)
    var err = String(data: ed, encoding: .utf8) ?? ""
    if timedOut { err += "\n(timed out after \(Int(timeout))s)" }
    return (String(data: od, encoding: .utf8) ?? "", err, p.terminationStatus)
}
func fmtProc(_ r: (out: String, err: String, code: Int32)) -> String {
    var t = "exit \(r.code)\n" + r.out.trimmingCharacters(in: .whitespacesAndNewlines)
    let e = r.err.trimmingCharacters(in: .whitespacesAndNewlines)
    if !e.isEmpty { t += "\nstderr:\n" + e }
    return clip(t, 7000)
}
func osa(_ lines: [String], args: [String] = [], lang: String = "AppleScript", timeout: Double = 30) -> (String, String, Int32) {
    var argv: [String] = []
    if lang != "AppleScript" { argv += ["-l", lang] }
    for l in lines { argv += ["-e", l] }
    argv += args
    let r = runProc("/usr/bin/osascript", argv, timeout: timeout)
    return (r.out.trimmingCharacters(in: .whitespacesAndNewlines), r.err.trimmingCharacters(in: .whitespacesAndNewlines), r.code)
}

func confirmRisk(_ text: String) -> Bool {
    var ok = false
    DispatchQueue.main.sync {
        let a = NSAlert()
        a.messageText = "Orby wants to do something risky"
        a.informativeText = String(text.prefix(700))
        a.alertStyle = .warning
        a.addButton(withTitle: "Allow")
        a.addButton(withTitle: "Deny")
        NSApp.activate(ignoringOtherApps: true)
        ok = (a.runModal() == .alertFirstButtonReturn)
    }
    return ok
}
func isRisky(_ cmd: String) -> Bool {
    return matches(cmd, "(^|[\\s;&|(`/'\"\\\\])(sudo|rm|rmdir|mv|mkfs|dd|diskutil|shutdown|reboot|halt|killall|pkill|kill|launchctl|chmod|chown|truncate|shred|srm|tee|osascript|defaults)([\\s'\";&|)]|$)")
        || matches(cmd, "\\|\\s*(sudo\\s+)?\\S*(sh|bash|zsh|python3?|perl|ruby|node)\\b")
        || matches(cmd, "\\s-(delete|exec|execdir)\\b")
        || matches(cmd, "(?<![>=\\-])>(?![>&=])(?!\\s*/dev/null)")
}

// MARK: - persistence
func loadStore() {
    if let d = try? Data(contentsOf: URL(fileURLWithPath: DATA + "/settings.json")),
       let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { settings = o }
    if settings["userName"] == nil {
        settings["userName"] = NSFullUserName().components(separatedBy: " ").first ?? "friend"
    }
    if let d = try? Data(contentsOf: URL(fileURLWithPath: DATA + "/memory.json")),
       let o = try? JSONSerialization.jsonObject(with: d) as? [String] { memory = o }
}
func saveSettings() { try? jsonString(settings).write(toFile: DATA + "/settings.json", atomically: true, encoding: .utf8) }
func saveMemory() { try? jsonString(memory).write(toFile: DATA + "/memory.json", atomically: true, encoding: .utf8) }
let logLock = NSLock()
func vlog(_ s: String) {
    logLock.lock(); defer { logLock.unlock() }
    let path = DATA + "/orby.log"
    if let at = try? FileManager.default.attributesOfItem(atPath: path), let sz = at[.size] as? Int, sz > 400_000 { try? FileManager.default.removeItem(atPath: path) }
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)\n"
    if let h = FileHandle(forWritingAtPath: path) { h.seekToEndOfFile(); h.write(line.data(using: .utf8) ?? Data()); h.closeFile() }
    else { try? line.write(toFile: path, atomically: true, encoding: .utf8) }
}


// MARK: - ears
// One audio engine that NEVER stops while listening; only the recognition request is swapped.
// Self-healing: route changes (AirPods), sleep/wake, recognizer timeouts and stuck mutes all recover.
final class Ears {
    let engine = AVAudioEngine()
    var rec: SFSpeechRecognizer? = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) ?? SFSpeechRecognizer()
    let lock = NSLock()
    var _req: SFSpeechAudioBufferRecognitionRequest?
    var task: SFSpeechRecognitionTask?
    var enabled = false
    var paused = false
    var pausedSince = Date()
    var tapInstalled = false
    var useOnDevice = true
    var errStreak = 0
    var gen = 0
    var last = ""
    var taskStart = Date()
    var timer: Timer?
    var lastLevelT = Date()
    var silence = 1.0
    var isSpeaking: (() -> Bool)?
    var onFinal: ((String) -> Void)?
    var onPartial: ((String) -> Void)?
    var onLevel: ((Double) -> Void)?

    init() {
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            vlog("audio route changed")
            self?.restart()
        }
    }
    var req: SFSpeechAudioBufferRecognitionRequest? {
        get { lock.lock(); defer { lock.unlock() }; return _req }
        set { lock.lock(); _req = newValue; lock.unlock() }
    }

    func authorize(_ done: @escaping (Bool) -> Void) {
        SFSpeechRecognizer.requestAuthorization { st in
            AVCaptureDevice.requestAccess(for: .audio) { ok in
                DispatchQueue.main.async { done(st == .authorized && ok) }
            }
        }
    }

    func startEngine() {
        if engine.isRunning { return }
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0 else { vlog("no audio input format yet"); return }
        if tapInstalled { input.removeTap(onBus: 0); tapInstalled = false }
        input.installTap(onBus: 0, bufferSize: 2048, format: fmt) { [weak self] buf, _ in
            guard let self = self, !self.paused else { return }
            self.req?.append(buf)
            if Date().timeIntervalSince(self.lastLevelT) > 0.1, let ch = buf.floatChannelData?[0] {
                self.lastLevelT = Date()
                let n = Int(buf.frameLength)
                var sum: Float = 0
                for i in 0..<n { sum += ch[i] * ch[i] }
                let rms = Double(sqrt(sum / Float(max(n, 1))))
                DispatchQueue.main.async { self.onLevel?(rms) }
            }
        }
        tapInstalled = true
        engine.prepare()
        do { try engine.start() } catch { vlog("engine start failed: \(error)") }
    }
    func stopEngine() {
        if engine.isRunning { engine.stop() }
        if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
    }
    func restart() {
        guard enabled else { return }
        endTask()
        stopEngine()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let s = self, s.enabled else { return }
            s.startEngine()
            if !s.paused { s.newTask() }
        }
    }
    func endTask() {
        gen += 1
        timer?.invalidate(); timer = nil
        task?.cancel(); task = nil
        let r = req
        req = nil
        r?.endAudio()
        last = ""
    }
    func newTask() {
        endTask()
        guard enabled, !paused, engine.isRunning, let rec = rec, rec.isAvailable else { return }
        let r = SFSpeechAudioBufferRecognitionRequest()
        r.shouldReportPartialResults = true
        r.contextualStrings = ["Orby", "Sara", "Sha", "Yellow", "Safari", "Ollama"]
        if rec.supportsOnDeviceRecognition && useOnDevice { r.requiresOnDeviceRecognition = true }
        req = r
        taskStart = Date()
        let myGen = gen
        task = rec.recognitionTask(with: r) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self = self, myGen == self.gen else { return }
                if let res = result {
                    self.errStreak = 0
                    self.last = res.bestTranscription.formattedString
                    self.onPartial?(self.last)
                    self.timer?.invalidate()
                    if res.isFinal { self.flush() }
                    else { self.timer = Timer.scheduledTimer(withTimeInterval: self.silence, repeats: false) { [weak self] _ in self?.flush() } }
                } else if error != nil {
                    if Date().timeIntervalSince(self.taskStart) < 3 { self.errStreak += 1 } else { self.errStreak = 0 }
                    if self.errStreak == 3 { self.useOnDevice = false; vlog("on-device recognition failing; using server") }
                    if self.errStreak == 8 { self.useOnDevice = true }
                    let g = self.gen
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                        if let s = self, s.gen == g, s.enabled, !s.paused { s.newTask() }
                    }
                }
            }
        }
    }
    func flush() {
        let t = last.trimmingCharacters(in: .whitespacesAndNewlines)
        endTask()
        if !t.isEmpty { onFinal?(t) }
        DispatchQueue.main.async { [weak self] in
            guard let s = self, s.enabled, !s.paused, s.task == nil else { return }
            s.newTask()
        }
    }
    func pause() {
        if !paused { pausedSince = Date() }
        paused = true
        endTask()
    }
    func resumeLater() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let s = self else { return }
            if s.isSpeaking?() == true { return }
            s.paused = false
            if s.enabled { s.startEngine(); s.newTask() }
        }
    }
    /// called every 2s: revives anything that died
    func health() {
        guard enabled else { return }
        if paused {
            if isSpeaking?() != true && Date().timeIntervalSince(pausedSince) > 3 { paused = false } else { return }
        }
        if !engine.isRunning { startEngine() }
        if engine.isRunning && task == nil { newTask() }
        if task != nil && last.isEmpty && Date().timeIntervalSince(taskStart) > 50 { newTask() }
    }
    func setEnabled(_ on: Bool) {
        enabled = on
        if on { paused = false; startEngine(); newTask() }
        else { endTask(); stopEngine() }
    }
}

// MARK: - mouth
final class Mouth: NSObject, AVSpeechSynthesizerDelegate {
    let synth = AVSpeechSynthesizer()
    var voice: AVSpeechSynthesisVoice?
    var gender = "f"
    var rateMul = 1.0
    var pending = 0
    var onEvent: ((String, Int) -> Void)?
    // Only real people-sounding system voices. Novelty voices (Fred, Albert, Bad News...) are never listed.
    static let fNames = ["Zoe", "Joelle", "Noelle", "Shelley", "Sandy", "Flo", "Nicky", "Ava", "Allison", "Samantha", "Stephanie", "Serena", "Tessa", "Karen", "Fiona", "Kate", "Moira", "Susan", "Veena", "Isha"]
    static let yNames = ["Allison", "Samantha", "Aaron", "Evan", "Nathan", "Tom", "Alex", "Ava", "Nicky", "Zoe", "Daniel", "Oliver", "Arthur", "Gordon", "Lee", "Rishi", "Joelle", "Noelle", "Shelley", "Sandy", "Flo", "Stephanie", "Serena", "Tessa", "Karen", "Fiona", "Kate", "Moira", "Susan", "Veena", "Isha"]
    var pitchSet = 0.0
    static let mNames = ["Evan", "Nathan", "Tom", "Aaron", "Daniel", "Oliver", "Arthur", "Alex", "Gordon", "Lee", "Rishi"]
    override init() {
        super.init()
        synth.delegate = self
        configure(gender: "f", id: "", rate: 1.0)
    }
    static func listFor(_ g: String) -> [String] {
        if g == "m" { return mNames }
        if g == "y" { return yNames }
        return fNames
    }
    static func voices(_ g: String) -> [AVSpeechSynthesisVoice] {
        let list = listFor(g)
        return AVSpeechSynthesisVoice.speechVoices().filter { (v: AVSpeechSynthesisVoice) -> Bool in
            if !v.language.hasPrefix("en") { return false }
            for n in list where v.name == n || v.name.hasPrefix(n + " ") { return true }
            return false
        }
    }
    static func rank(_ v: AVSpeechSynthesisVoice, _ g: String) -> Int {
        var s = 0
        if v.quality == .premium { s += 85 } else if v.quality == .enhanced { s += 50 }
        let list = listFor(g)
        let top = g == "f" ? 70 : 30
        let step = g == "f" ? 4 : 1
        for (i, n) in list.enumerated() where v.name == n || v.name.hasPrefix(n + " ") { s += max(0, top - i * step); break }
        if v.name == "Alex" { s += 35 }
        if v.language == "en-US" { s += 4 } else if v.language == "en-GB" { s += 3 }
        return s
    }
    static func bestVoice(_ g: String) -> AVSpeechSynthesisVoice? {
        let vs = voices(g)
        if let v = vs.max(by: { rank($0, g) < rank($1, g) }) { return v }
        return AVSpeechSynthesisVoice(language: "en-US")
    }
    static func voiceInfo() -> [String: Any] {
        func conv(_ g: String) -> [[String: Any]] {
            let sorted = voices(g).sorted(by: { rank($0, g) > rank($1, g) })
            return sorted.map { (v: AVSpeechSynthesisVoice) -> [String: Any] in
                let q: String = v.quality == .premium ? "premium" : (v.quality == .enhanced ? "enhanced" : "standard")
                return ["id": v.identifier, "name": v.name, "lang": v.language, "q": q]
            }
        }
        return ["f": conv("f"), "m": conv("m"), "y": conv("y")]
    }
    func configure(gender g: String, id: String, rate: Double, pitch: Double = 0) {
        gender = (g == "m" || g == "y") ? g : "f"
        rateMul = max(0.7, min(1.4, rate))
        pitchSet = (pitch >= 0.5 && pitch <= 1.8) ? pitch : 0
        if !id.isEmpty, let v = AVSpeechSynthesisVoice(identifier: id) { voice = v }
        else { voice = Mouth.bestVoice(gender) }
    }
    func profile() -> (pitch: Double, rate: Double) {
        if gender == "m" { return (0.96, 0.97) }
        if gender == "y" { return (1.0, 1.02) }
        return (1.2, 1.07)
    }
    func say(_ text: String, style: String = "") {
        let u = AVSpeechUtterance(string: text)
        u.voice = voice
        let base = profile()
        var p = pitchSet > 0 ? pitchSet : base.pitch
        var r = base.rate * rateMul
        var pre = 0.0
        var post = 0.05
        if style == "up" { p += 0.05; r *= 1.07 }
        else if style == "down" { p -= 0.06; r *= 0.9; post = 0.12 }
        else if style == "dry" { p -= 0.03; r *= 0.93; pre = 0.12; post = 0.1 }
        else if style == "ask" { p += 0.06 }
        p += Double.random(in: -0.015...0.015)
        r *= Double.random(in: 0.98...1.02)
        u.pitchMultiplier = Float(max(0.6, min(1.8, p)))
        u.rate = Float(max(0.25, min(0.75, Double(AVSpeechUtteranceDefaultSpeechRate) * r)))
        u.preUtteranceDelay = pre
        u.postUtteranceDelay = post
        pending += 1
        synth.speak(u)
    }
    func stop() { pending = 0; synth.stopSpeaking(at: .immediate) }
    func speechSynthesizer(_ s: AVSpeechSynthesizer, didStart u: AVSpeechUtterance) { onEvent?("start", 0) }
    func speechSynthesizer(_ s: AVSpeechSynthesizer, willSpeakRangeOfSpeechString r: NSRange, utterance u: AVSpeechUtterance) { onEvent?("mouth", r.length) }
    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) { pending = max(0, pending - 1); if pending == 0 { onEvent?("done", 0) } }
    func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) { pending = max(0, pending - 1); if pending == 0 { onEvent?("done", 0) } }
}


// MARK: - cancel: kill anything still running
var cancelGen = 0
let procLock = NSLock()
var liveProcs: [Process] = []
func trackProc(_ p: Process, _ on: Bool) {
    procLock.lock(); defer { procLock.unlock() }
    if on { liveProcs.append(p) } else { liveProcs.removeAll { $0 === p } }
}
func killProcs() {
    cancelGen += 1
    procLock.lock(); let ps = liveProcs; procLock.unlock()
    for p in ps where p.isRunning { p.terminate() }
}
func isSOS(_ s: String) -> Bool { return s.lowercased().filter { $0.isLetter } == "sos" }

// MARK: - live transcript pill under the notch
final class HUD {
    static var win: NSPanel?
    static var label: NSTextField!
    static var gen = 0
    static func show(_ text: String, hide: Double = 0) {
        DispatchQueue.main.async {
            gen += 1; let mine = gen
            if win == nil {
                label = NSTextField(wrappingLabelWithString: "")
                let w = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                w.isOpaque = false; w.backgroundColor = .clear; w.level = .statusBar; w.ignoresMouseEvents = true
                w.hidesOnDeactivate = false; w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
                let v = NSView(); v.wantsLayer = true
                v.layer?.backgroundColor = NSColor(calibratedWhite: 0.05, alpha: 0.92).cgColor; v.layer?.cornerRadius = 16
                label.textColor = .white; label.font = .systemFont(ofSize: 14, weight: .medium); label.alignment = .center
                v.addSubview(label); w.contentView = v; win = w
            }
            guard let w = win else { return }
            let s = appRef.screenForBall(); let (_, _, h) = appRef.notchInfo(s)
            label.stringValue = text.count > 220 ? "…" + String(text.suffix(220)) : text
            let fit = label.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: 520, height: 400))
            let width = min(552, max(200, fit.width + 32)), height = fit.height + 18
            w.setFrame(NSRect(x: s.frame.midX - width / 2, y: s.frame.maxY - h - 52 - height, width: width, height: height), display: true)
            label.frame = NSRect(x: 16, y: 9, width: width - 32, height: fit.height)
            w.orderFrontRegardless()
            if hide > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + hide) { if gen == mine { w.orderOut(nil) } } }
        }
    }
    static func hide() { DispatchQueue.main.async { gen += 1; win?.orderOut(nil) } }
}


// MARK: - push-to-talk: hold Space (when Orby is in front) or Fn (anywhere); release to send
final class PTT {
    private let engine = AVAudioEngine()
    private let recognizer: SFSpeechRecognizer? = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) ?? SFSpeechRecognizer()
    private let lock = NSLock()
    private var _req: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var latest = ""
    private var finishCb: (() -> Void)?
    private var stopping = false
    private var fails = 0
    private var useOnDevice = true
    private var lastLevel = Date()
    var busy = false
    var onPartial: ((String) -> Void)?
    var onLevel: ((Double) -> Void)?

    private func setReq(_ r: SFSpeechAudioBufferRecognitionRequest?) { lock.lock(); _req = r; lock.unlock() }
    private func getReq() -> SFSpeechAudioBufferRecognitionRequest? { lock.lock(); defer { lock.unlock() }; return _req }

    func start(hints: [String]) -> Bool {
        guard !busy, let rec = recognizer, rec.isAvailable else { return false }
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0 else { return false }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.contextualStrings = hints
        if rec.supportsOnDeviceRecognition && useOnDevice { req.requiresOnDeviceRecognition = true }
        lock.lock(); latest = ""; finishCb = nil; stopping = false; lock.unlock()
        setReq(req)
        busy = true
        task = rec.recognitionTask(with: req) { [weak self] res, err in
            guard let self = self else { return }
            if let res = res {
                let t = res.bestTranscription.formattedString
                self.lock.lock(); self.latest = t; self.lock.unlock()
                self.fails = 0
                self.onPartial?(t)
                if res.isFinal { self.fire() }
            }
            if err != nil {
                self.lock.lock(); let was = self.stopping; let empty = self.latest.isEmpty; self.lock.unlock()
                if !was && empty { self.fails += 1; if self.fails >= 2 { self.useOnDevice = false } }
                self.fire()
            }
        }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in
            guard let self = self else { return }
            self.getReq()?.append(buf)
            if Date().timeIntervalSince(self.lastLevel) > 0.08, let ch = buf.floatChannelData?[0] {
                self.lastLevel = Date()
                let n = Int(buf.frameLength)
                var sum: Float = 0
                for i in 0..<n { sum += ch[i] * ch[i] }
                let rms = Double(sqrt(sum / Float(max(n, 1))))
                DispatchQueue.main.async { self.onLevel?(rms) }
            }
        }
        engine.prepare()
        do { try engine.start() }
        catch {
            vlog("push-to-talk engine failed: \(error)")
            input.removeTap(onBus: 0)
            task?.cancel(); task = nil; setReq(nil); busy = false
            return false
        }
        return true
    }
    private func fire() {
        lock.lock(); let f = finishCb; finishCb = nil; lock.unlock()
        f?()
    }
    /// Keeps recording for a beat after release so the last syllable isn't clipped, then waits briefly for the final text.
    func stop(_ done: @escaping (String) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
            guard let self = self else { return }
            self.lock.lock(); self.stopping = true; self.lock.unlock()
            self.engine.stop()
            self.engine.inputNode.removeTap(onBus: 0)
            self.getReq()?.endAudio()
            let once = NSLock()
            var fired = false
            let go: () -> Void = {
                once.lock(); defer { once.unlock() }
                if fired { return }
                fired = true
                DispatchQueue.main.async { self.finishUp(done) }
            }
            self.lock.lock(); self.finishCb = go; self.lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { go() }
        }
    }
    private func finishUp(_ done: (String) -> Void) {
        task?.cancel(); task = nil
        setReq(nil)
        lock.lock(); let t = latest; lock.unlock()
        busy = false
        done(t)
    }
}


// MARK: - windows
final class FloatWin: NSPanel {
    override var canBecomeKey: Bool { return true }
    override var canBecomeMain: Bool { return false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { return frameRect }
}
final class WV: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { return true }
}

final class App: NSObject, NSApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    var ballWin: FloatWin!
    var chatWin: FloatWin!
    var ball: WKWebView!
    var chat: WKWebView!
    var mode = "stage"
    var statusItem: NSStatusItem!
    let ears = Ears()
    let mouth = Mouth()
    let cam = CamGrabber()
    var pageFor: [ObjectIdentifier: String] = [:]
    var ballRect = NSRect.zero
    var lastHover = false
    let ptt = PTT()
    var pttDown = false
    var pttSrc = ""
    var pttAt = Date()
    var fnDown = false
    var micAuth = false
    var lastExternal: NSRunningApplication?
    var character = "sara"
    var spotWins: [NSWindow] = []
    var spotWV: WKWebView?
    var spotOn = false
    var spotObs: NSObjectProtocol?
    var spotActivity: NSObjectProtocol?
    var spotMouse: Any?
    var spotLastWake = Date.distantPast
    let dictation = Dictation()
    var lastTap = Date.distantPast
    var fnAt = Date()
    var lastFnSpace = Date.distantPast
    var permWin: NSWindow?
    var permWV: WKWebView?
    var permTimer: Timer?
    var permRunning = false

    func cancelAll() {
        killProcs()
        mouth.stop()
        dictation.stop()
        if spotOn { spotHide() }
        if pttDown { pttDown = false; ptt.stop { _ in } }
        callBrain("stopAll", [])
        HUD.show("Cancelled", hide: 1.2)
    }
    /// quit Orby and shut Ollama down, immediately
    func sos() {
        killProcs(); mouth.stop(); dictation.stop(); HUD.hide()
        ballWin.orderOut(nil); chatWin.orderOut(nil)
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.electron.ollama").forEach { $0.forceTerminate() }
        let sh = "B=$(command -v brew || echo /opt/homebrew/bin/brew); [ -x \"$B\" ] && \"$B\" services stop ollama; launchctl bootout gui/$(id -u)/homebrew.mxcl.ollama; pkill -x Ollama; pkill -x ollama; pkill -f 'ollama (serve|runner)'"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", sh]
        try? p.run()
        exit(0)
    }
    func toggleDictation() {
        if dictation.on { dictation.stop(); return }
        if !AXIsProcessTrusted() { HUD.show(axMsg, hide: 6); showPerms(); return }
        mouth.stop()
        ears.pause()
        dictation.onStop = { [weak self] in if self?.ears.enabled == true { self?.ears.resumeLater() } }
        var tries = 0
        func go() {
            if ptt.busy && tries < 20 { tries += 1; DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { go() }; return }
            if !dictation.start() { HUD.show("I couldn't start type mode. Open Permissions in the Orby menu and allow Microphone and Speech Recognition.", hide: 5) }
        }
        go()
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        try? FileManager.default.createDirectory(atPath: DATA, withIntermediateDirectories: true)
        loadStore()
        let ch0 = (settings["character"] as? String) ?? "sara"
        character = ["sara", "sha", "yellow"].contains(ch0) ? ch0 : "sara"
        if (settings["voiceV3"] as? Bool) != true { settings["voiceF"] = ""; settings["voiceV3"] = true; saveSettings() }   // v3: Sara re-picks a younger voice
        applyVoiceSettings()
        if settings["pttV"] == nil { settings["pttV"] = true; settings["mic"] = false; saveSettings() }   // v2: hold-to-talk replaces always-listening
        DispatchQueue.global(qos: .utility).async { Apps.build() }
        NSApp.applicationIconImage = makeIcon()
        buildMenu()
        ball = makeWV("ball")
        chat = makeWV("chat")
        chat.navigationDelegate = self
        ball.navigationDelegate = self
        ballWin = makeWin(NSSize(width: 480, height: 480)); ballWin.contentView = ball
        chatWin = makeWin(NSSize(width: 440, height: 620)); chatWin.contentView = chat
        setMode("stage", animate: false)

        ears.onFinal = { [weak self] t in
            if isSOS(t) { self?.sos(); return }
            if ["cancel", "stop", "abort"].contains(t.lowercased().trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))) { self?.cancelAll(); return }
            self?.callJS(self!.ball, "Orby.heard", ["text": t, "partial": false]) }
        ears.onPartial = { [weak self] t in self?.callJS(self!.ball, "Orby.heard", ["text": t, "partial": true]) }
        ears.onLevel = { [weak self] v in self?.callJS(self!.ball, "Orby.level", ["v": v]) }
        mouth.onEvent = { [weak self] type, len in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if type == "start" { self.ears.pause() }
                if type == "done" && !self.pttDown && !self.dictation.on { self.ears.resumeLater() }
                self.callJS(self.ball, "Orby.speakEvent", ["type": type, "len": len])
            }
        }

        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            if let s = self, s.pttDown, s.pttSrc == "space" { s.pttEnd("space") }
            self?.setMode("idle", animate: true)
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.setMode("stage", animate: true) }

        Timer.scheduledTimer(withTimeInterval: 1.0 / 20.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let m = NSEvent.mouseLocation
            let f = self.ballWin.frame
            var cx = f.midX, cy = f.midY
            var hit = false
            if self.mode == "idle" {
                let r = self.ballRect
                let sx = f.minX + r.minX, sy = f.maxY - r.maxY
                cx = sx + r.width / 2; cy = sy + r.height / 2
                hit = r.width > 0 && NSRect(x: sx - 8, y: sy - 8, width: r.width + 16, height: r.height + 16).contains(m)
                self.ballWin.ignoresMouseEvents = !hit
            } else {
                self.ballWin.ignoresMouseEvents = false
                hit = hypot(m.x - cx, m.y - cy) < f.width * 0.42
            }
            if hit != self.lastHover { self.lastHover = hit; self.callJS(self.ball, "Orby.hover", ["on": hit]) }
            let scale: CGFloat = self.mode == "idle" ? 260 : 450
            let dx = max(-1, min(1, Double((m.x - cx) / scale)))
            let dy = max(-1, min(1, Double((cy - m.y) / scale)))
            self.callJS(self.ball, "Orby.gaze", ["x": dx, "y": dy])
        }

        ears.isSpeaking = { [weak self] in self?.mouth.synth.isSpeaking ?? false }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            if let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, a.processIdentifier != getpid() { self?.lastExternal = a }
        }
        Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let s = self, !s.pttDown, !s.dictation.on else { return }
            s.ears.health()
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            vlog("system woke")
            self?.ears.restart()
        }
        setupStatusItem()
        setupHotkey()
        setupPTT()
        // every permission is requested once, here, so nothing interrupts you later
        if (settings["permsV"] as? Int) != 2 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.showPerms() }
        }
        FnSpace.install()
        Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            if !FnSpace.installed { FnSpace.install() }
            self?.refreshMicAuth()
        }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    func applyVoiceSettings() {
        let g = character == "sha" ? "m" : (character == "yellow" ? "y" : "f")
        let vid = (settings[g == "m" ? "voiceM" : (g == "y" ? "voiceY" : "voiceF")] as? String) ?? ""
        let rate = (settings["rate"] as? NSNumber)?.doubleValue ?? 1.0
        let pch = (settings[g == "m" ? "pitchM" : (g == "y" ? "pitchY" : "pitchF")] as? NSNumber)?.doubleValue ?? 0
        mouth.configure(gender: g, id: vid, rate: rate, pitch: pch)
    }
    func accentColor(_ ch: String) -> NSColor {
        if ch == "sha" { return NSColor(calibratedRed: 0.42, green: 0.55, blue: 1.0, alpha: 1) }
        if ch == "yellow" { return NSColor(calibratedRed: 1.0, green: 0.82, blue: 0.12, alpha: 1) }
        return NSColor(calibratedRed: 1.0, green: 0.55, blue: 0.25, alpha: 1)
    }
    func applyBranding(_ ch: String) {
        character = ch
        let col: NSColor = accentColor(ch)
        statusItem?.button?.attributedTitle = NSAttributedString(string: "●", attributes: [.foregroundColor: col, .font: NSFont.systemFont(ofSize: 15)])
        NSApp.applicationIconImage = makeIcon()
    }

    // views
    func makeWV(_ file: String) -> WKWebView {
        let conf = WKWebViewConfiguration()
        conf.userContentController.add(self, name: "native")
        let wv = WV(frame: .zero, configuration: conf)
        wv.setValue(false, forKey: "drawsBackground")
        wv.autoresizingMask = [.width, .height]
        pageFor[ObjectIdentifier(wv)] = file
        loadPage(wv, file)
        return wv
    }
    func makeWin(_ size: NSSize) -> FloatWin {
        let w = FloatWin(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.level = .statusBar
        w.isFloatingPanel = true
        w.hidesOnDeactivate = false
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        return w
    }
    func screenForBall() -> NSScreen {
        return NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main ?? NSScreen.screens[0]
    }
    func notchInfo(_ s: NSScreen) -> (Bool, CGFloat, CGFloat) {
        let h = s.safeAreaInsets.top
        if h > 0, let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea {
            return (true, s.frame.width - l.width - r.width, h)
        }
        return (false, 0, 30)
    }
    func setMode(_ m: String, animate: Bool) {
        mode = m
        let s = screenForBall()
        let (hasNotch, nw, h) = notchInfo(s)
        var f: NSRect
        if m == "stage" {
            let side = min(520, s.visibleFrame.height * 0.72)
            f = NSRect(x: s.frame.midX - side / 2, y: s.visibleFrame.midY - side / 2, width: side, height: side)
        } else {
            let w = max(nw + 300, 320)
            let hh = h + 46
            f = NSRect(x: s.frame.midX - w / 2, y: s.frame.maxY - hh, width: w, height: hh)
        }
        ballWin.setFrame(f, display: true, animate: animate)
        ballWin.orderFrontRegardless()
        callJS(ball, "Orby.setMode", ["mode": m, "notchW": Double(nw), "h": Double(h), "hasNotch": hasNotch])
    }
    func toggleChat() { if chatWin.isVisible { hideChat() } else { showChat() } }
    func showChat() {
        let s = screenForBall()
        let (_, _, h) = notchInfo(s)
        let w: CGFloat = 440
        let hh = min(640, s.visibleFrame.height - 60)
        chatWin.setFrame(NSRect(x: s.frame.midX - w / 2, y: s.frame.maxY - h - 10 - hh, width: w, height: hh), display: true)
        chatWin.alphaValue = 0
        chatWin.orderFrontRegardless()
        chatWin.makeKey()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            self.chatWin.animator().alphaValue = 1
        }
        callJS(chat, "Chat.shown", [:])
    }
    func hideChat() { chatWin.orderOut(nil) }

    // js bridge
    func callJS(_ wv: WKWebView, _ fn: String, _ arg: Any) {
        let s = jsonString(arg)
        DispatchQueue.main.async { wv.evaluateJavaScript("\(fn)(\(s))", completionHandler: nil) }
    }
    func callBrain(_ fn: String, _ args: [Any]) {
        let s = jsonString(args)
        DispatchQueue.main.async { self.ball.evaluateJavaScript("Orby.\(fn).apply(null,\(s))", completionHandler: nil) }
    }
    func userContentController(_ uc: WKUserContentController, didReceive message: WKScriptMessage) {
        if let sv = spotWV, message.webView === sv, let sb = message.body as? [String: Any] { spotMsg(sb); return }
        if let pv = permWV, message.webView === pv, let pb = message.body as? [String: Any] { permMsg(pb); return }
        guard let b = message.body as? [String: Any], let cmd = b["cmd"] as? String else { return }
        let fromChat = (message.webView === chat)
        switch cmd {
        case "ready":
            if fromChat { callBrain("pushState", []) }
            else {
                let s = screenForBall(); let (hn, nw, h) = notchInfo(s)
                callJS(ball, "Orby.boot", ["settings": settings, "memory": memory, "mode": mode, "home": HOME, "notchW": Double(nw), "h": Double(h), "hasNotch": hn, "voices": Mouth.voiceInfo()])
            }
        case "tool":
            let id = (b["id"] as? Int) ?? 0
            let name = (b["name"] as? String) ?? ""
            let args = (b["args"] as? [String: Any]) ?? [:]
            DispatchQueue.global(qos: .userInitiated).async {
                let r = execTool(name, args)
                self.callJS(self.ball, "Orby.toolDone", ["id": id, "res": r])
            }
        case "speak": if let t = b["text"] as? String { mouth.say(t, style: (b["style"] as? String) ?? "") }
        case "stopSpeak": mouth.stop()
        case "voice":
            let g = (b["gender"] as? String) ?? "f"
            let vid = (b["id"] as? String) ?? ""
            let rate = (b["rate"] as? NSNumber)?.doubleValue ?? 1.0
            let pch = (b["pitch"] as? NSNumber)?.doubleValue ?? 0
            mouth.configure(gender: g, id: vid, rate: rate, pitch: pch)
            applyBranding(g == "m" ? "sha" : (g == "y" ? "yellow" : "sara"))
        case "listen":
            let on = (b["on"] as? Bool) ?? false
            if on {
                ears.authorize { ok in
                    if ok { self.ears.setEnabled(true) }
                    else { self.callJS(self.ball, "Orby.listenDenied", [:]) }
                }
            } else { ears.setEnabled(false) }
        case "ui": if let e = b["event"] { callJS(chat, "Chat.event", e) }
        case "chatToggle": toggleChat()
        case "chatShow": showChat()
        case "chatHide": hideChat()
        case "stage": NSApp.activate(ignoringOtherApps: true)
        case "spotScreen": spotShow()
        case "idle": setMode("idle", animate: true)
        case "brain":
            let fn = (b["fn"] as? String) ?? ""
            let bargs = (b["args"] as? [Any]) ?? []
            if fn == "ask", let t = bargs.first as? String {
                route(t, (bargs.count > 1 ? bargs[1] as? String : nil) ?? "chat")
            } else if ["setSetting", "stopAll", "clear", "pushState", "testVoice"].contains(fn) { callBrain(fn, bargs) }
        case "route":
            if let t = b["text"] as? String { route(t, (b["source"] as? String) ?? "voice") }
        case "saveSettings":
            if let s = b["settings"] as? [String: Any] { for (k, v) in s { settings[k] = v }; saveSettings() }
        case "ballRect":
            ballRect = NSRect(x: (b["x"] as? NSNumber)?.doubleValue ?? 0, y: (b["y"] as? NSNumber)?.doubleValue ?? 0, width: (b["w"] as? NSNumber)?.doubleValue ?? 0, height: (b["h"] as? NSNumber)?.doubleValue ?? 0)
        case "log": vlog("js: " + ((b["text"] as? String) ?? ""))
        case "quit": NSApp.terminate(nil)
        default: break
        }
    }
    func webView(_ wv: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if action.navigationType == .linkActivated, let u = action.request.url {
            NSWorkspace.shared.open(u)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func loadPage(_ wv: WKWebView, _ file: String) {
        if let path = Bundle.main.path(forResource: file, ofType: "html"),
           let html = try? String(contentsOfFile: path, encoding: .utf8) {
            wv.loadHTMLString(html, baseURL: URL(string: "http://localhost")!)
        }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        vlog("web content process died; reloading")
        if let f = pageFor[ObjectIdentifier(webView)] { loadPage(webView, f) }
    }
    // chrome
    func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu(); appItem.submenu = appMenu
        let prefs = NSMenuItem(title: "Settings…", action: #selector(menuSettings), keyEquivalent: ",")
        prefs.target = self
        appMenu.addItem(prefs)
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Quit Orby", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let editItem = NSMenuItem(); main.addItem(editItem)
        let edit = NSMenu(title: "Edit"); editItem.submenu = edit
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        NSApp.mainMenu = main
    }
    func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.attributedTitle = NSAttributedString(string: "●", attributes: [.foregroundColor: accentColor(character), .font: NSFont.systemFont(ofSize: 15)])
        let menu = NSMenu()
        let items: [(String, Selector)] = [("Spotify night sky", #selector(menuSpot)), ("Permissions…", #selector(menuPerms)), ("Type mode  (Fn + Space)", #selector(menuType)), ("Open chat   (⌥Space)", #selector(menuChat)), ("Settings…", #selector(menuSettings)), ("Switch persona  (Sara · Sha · Yellow)", #selector(menuSwitch)), ("Bring them to the stage", #selector(menuStage)), ("Quit Orby", #selector(menuQuit))]
        for (t, s) in items {
            let i = NSMenuItem(title: t, action: s, keyEquivalent: "")
            i.target = self
            menu.addItem(i)
        }
        let hint = NSMenuItem(title: "Hold Fn to talk  ·  Fn + Space to type", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        menu.insertItem(hint, at: 0)
        menu.insertItem(NSMenuItem.separator(), at: 1)
        statusItem.menu = menu
    }
    @objc func menuChat() { toggleChat() }
    @objc func menuSettings() { showChat(); callJS(chat, "Chat.openSettings", [:]) }
    @objc func menuSwitch() {
        let order = ["sara", "sha", "yellow"]
        let i = order.firstIndex(of: character) ?? 0
        callBrain("setSetting", ["character", order[(i + 1) % order.count]])
    }
    @objc func menuStage() { NSApp.activate(ignoringOtherApps: true) }
    @objc func menuSpot() { spotShow() }
    @objc func menuPerms() { showPerms() }
    @objc func menuType() { fnSpace() }
    @objc func menuQuit() { NSApp.terminate(nil) }
    func setupHotkey() {
        var ref: EventHotKeyRef?
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ -> OSStatus in
            DispatchQueue.main.async { appRef.toggleChat() }
            return noErr
        }, 1, &spec, nil, nil)
        RegisterEventHotKey(UInt32(kVK_Space), UInt32(optionKey), EventHotKeyID(signature: OSType(0x56525459), id: 1), GetApplicationEventTarget(), 0, &ref)
    }
    // MARK: push-to-talk + instant routing (Island-style)
    func setupPTT() {
        // Hold Space while Orby is in front. Typing in the chat box and modified Space (⌥Space) are left alone.
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] e in
            guard let s = self, e.keyCode == 49 else { return e }
            if s.spotOn { return e }
            if e.modifierFlags.contains(.function) {       // Fn + Space: type mode (the global tap normally catches this first)
                if e.type == .keyDown && !e.isARepeat { s.fnSpace() }
                return nil
            }
            let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
            if e.type == .keyDown {
                if !mods.isEmpty || s.chatWin.isKeyWindow || NSApp.modalWindow != nil { return e }
                if e.isARepeat { return s.pttDown ? nil : e }
                s.pttBegin("space")
                return s.pttDown ? nil : e
            }
            if s.pttDown && s.pttSrc == "space" { s.pttEnd("space"); return nil }
            return e
        }
        // Fn + Space from any app, when the event tap is not available yet
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard e.keyCode == 49, e.modifierFlags.contains(.function), !e.isARepeat, !FnSpace.installed else { return }
            DispatchQueue.main.async { self?.fnSpace() }
        }
        // Hold Fn from any app.
        NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] e in
            guard let s = self else { return }
            let kc = e.keyCode, fn = e.modifierFlags.contains(.function)
            DispatchQueue.main.async { s.handleFn(kc, fn) }
        }
        NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] e in
            guard let s = self else { return e }
            s.handleFn(e.keyCode, e.modifierFlags.contains(.function))
            return e
        }
        refreshMicAuth()      // permissions are asked once, up front, by the setup window; nothing pops up here
    }
    func refreshMicAuth() {
        micAuth = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized && SFSpeechRecognizer.authorizationStatus() == .authorized
    }
    func fnSpace() {
        if spotOn { return }
        if Date().timeIntervalSince(lastFnSpace) < 0.35 { return }
        lastFnSpace = Date()
        if dictation.on { dictation.stop(); return }
        lastTap = Date()                       // a push-to-talk that is already running is thrown away
        if pttDown { pttEnd("fn") }
        toggleDictation()
    }
    func handleFn(_ kc: UInt16, _ fn: Bool) {
        guard kc == 63 else { return }
        if spotOn { if fn { spotHide() }; return }
        if fn && !fnDown {
            fnDown = true; fnAt = Date()
            pttBegin("fn")
        }
        else if !fn && fnDown {
            fnDown = false
            pttEnd("fn")
        }
    }
    func pttBegin(_ src: String) {
        guard !pttDown, !ptt.busy, !dictation.on else { return }
        guard micAuth else {
            ears.authorize { [weak self] ok in
                guard let s = self else { return }
                s.micAuth = ok
                if !ok { s.callJS(s.ball, "Orby.listenDenied", [:]) }
            }
            return
        }
        mouth.stop()
        if ears.enabled { ears.pause() }
        ptt.onPartial = { [weak self] t in
            guard let s = self else { return }
            s.callJS(s.ball, "Orby.pttPartial", ["text": t])
            DispatchQueue.main.async { if s.pttDown { HUD.show(t) } }
        }
        ptt.onLevel = { [weak self] v in
            guard let s = self else { return }
            s.callJS(s.ball, "Orby.level", ["v": v])
        }
        if !ptt.start(hints: ["Orby", "Sara", "Sha", "Yellow", "Safari", "Ollama"] + Apps.hintNames) {
            if ears.enabled { ears.resumeLater() }
            return
        }
        pttDown = true
        pttSrc = src
        pttAt = Date()
        callJS(ball, "Orby.pttStart", [:])
        HUD.show("Listening…")
        let started = pttAt
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
            guard let s = self, s.pttDown, s.pttAt == started else { return }
            s.pttEnd(s.pttSrc)
        }
    }
    func pttEnd(_ src: String) {
        guard pttDown, pttSrc == src else { return }
        pttDown = false
        let held = Date().timeIntervalSince(pttAt)
        ptt.stop { [weak self] text in
            guard let s = self else { return }
            if s.dictation.on || s.lastTap > s.pttAt { if !s.dictation.on { HUD.hide(); if s.ears.enabled { s.ears.resumeLater() } }; s.callJS(s.ball, "Orby.pttCancel", [:]); return }
            if s.ears.enabled { s.ears.resumeLater() }
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty || (held < 0.25 && t.count < 3) {
                HUD.hide()
                s.callJS(s.ball, "Orby.pttCancel", [:])
                return
            }
            vlog("heard (ptt): " + t)
            HUD.show(t, hide: 2.5)
            s.route(t, "voice")
        }
    }
    /// Every request (hold-to-talk, hands-free voice, chat box) enters here. Instant commands run in Swift immediately;
    /// everything else goes to the brain. "do …" forces action mode.
    func route(_ raw: String, _ source: String) {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return }
        if isSOS(t) { sos(); return }
        let low = t.lowercased().trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        if ["stop", "cancel", "never mind", "nevermind", "stop it", "abort", "quiet", "shut up", "enough"].contains(low) {
            cancelAll()
            return
        }
        if matches(low, "^(switch|change|swap|go|talk|bring|let me talk|put|get|call|be|become|i want|i'd like|i would like)\\b.*\\b(sara|sha|yellow|the ball|the yellow ball)\\b") && !matches(low, "\\b(app|tab|page|file|folder|tune|song)\\b") {
            callBrain("ask", [t, source, ["act": false]])
            return
        }
        var cmd = t
        var forced = false
        if let rest = FastPath.doTask(t) { cmd = rest; forced = true }
        // anything about Safari, a website or a tab is done by the model, step by step, looking at the page
        if WebIntent.isWeb(cmd) {
            callBrain("ask", [cmd, source, ["act": true, "browse": true]])
            return
        }
        let voice = (source == "voice")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let s = self else { return }
            if let run = smartCommand(cmd) {
                s.callJS(s.ball, "Orby.fastStart", ["text": t, "source": source])
                let g = cancelGen
                let r = run()
                if g != cancelGen { return }
                HUD.show(r.1, hide: r.1.contains("\n") ? 8 : 3.5)
                s.callJS(s.ball, "Orby.fastDone", ["text": t, "ok": r.0, "msg": r.1, "source": source])
            } else if let acts = FastPath.parse(cmd, voice: voice) {
                s.callJS(s.ball, "Orby.fastStart", ["text": t, "source": source])
                let r = runFast(acts)
                vlog("fast: \(t) -> ok=\(r.0) \(r.1)")
                s.callJS(s.ball, "Orby.fastDone", ["text": t, "ok": r.0, "msg": r.1, "source": source])
            } else {
                s.callBrain("ask", [cmd, source, ["act": forced]])
            }
        }
    }
    func makeIcon() -> NSImage {
        if character == "yellow" { return makeYellowIcon() }
        let ren = (character == "sha")
        let img = NSImage(size: NSSize(width: 512, height: 512))
        img.lockFocus()
        let ink = NSColor(calibratedRed: 0.16, green: 0.07, blue: 0.05, alpha: 1)
        let hairTop = ren ? NSColor(calibratedRed: 0.28, green: 0.35, blue: 0.62, alpha: 1) : NSColor(calibratedRed: 0.93, green: 0.51, blue: 0.24, alpha: 1)
        let hairBot = ren ? NSColor(calibratedRed: 0.10, green: 0.12, blue: 0.27, alpha: 1) : NSColor(calibratedRed: 0.62, green: 0.26, blue: 0.11, alpha: 1)
        let irisC = ren ? NSColor(calibratedRed: 0.93, green: 0.65, blue: 0.14, alpha: 1) : NSColor(calibratedRed: 0.12, green: 0.68, blue: 0.52, alpha: 1)
        let skin = NSColor(calibratedRed: 1.0, green: 0.89, blue: 0.80, alpha: 1)
        let disc = NSBezierPath(ovalIn: NSRect(x: 30, y: 30, width: 452, height: 452))
        NSGradient(colors: [hairTop, hairBot])?.draw(in: disc, angle: -90)
        ink.setStroke()
        disc.lineWidth = 16
        disc.stroke()
        let face = NSBezierPath(ovalIn: NSRect(x: 78, y: 66, width: 356, height: 296))
        skin.setFill()
        face.fill()
        face.lineWidth = 12
        face.stroke()
        let eyes: [CGFloat] = [172, 340]
        for ex in eyes {
            let sc = NSBezierPath(ovalIn: NSRect(x: ex - 44, y: 118, width: 88, height: 116))
            NSColor.white.setFill()
            sc.fill()
            let ir = NSBezierPath(ovalIn: NSRect(x: ex - 33, y: 124, width: 66, height: 96))
            irisC.setFill()
            ir.fill()
            let pu = NSBezierPath(ovalIn: NSRect(x: ex - 17, y: 142, width: 34, height: 50))
            ink.setFill()
            pu.fill()
            let hl = NSBezierPath(ovalIn: NSRect(x: ex - 24, y: 178, width: 26, height: 30))
            NSColor.white.setFill()
            hl.fill()
            ink.setStroke()
            sc.lineWidth = 9
            sc.stroke()
        }
        let fringe = NSBezierPath()
        fringe.move(to: NSPoint(x: 70, y: 300))
        fringe.curve(to: NSPoint(x: 256, y: 456), controlPoint1: NSPoint(x: 62, y: 410), controlPoint2: NSPoint(x: 150, y: 460))
        fringe.curve(to: NSPoint(x: 442, y: 300), controlPoint1: NSPoint(x: 362, y: 460), controlPoint2: NSPoint(x: 450, y: 410))
        fringe.line(to: NSPoint(x: 404, y: 258))
        fringe.line(to: NSPoint(x: 356, y: 312))
        fringe.line(to: NSPoint(x: 312, y: 262))
        fringe.line(to: NSPoint(x: 256, y: 314))
        fringe.line(to: NSPoint(x: 204, y: 262))
        fringe.line(to: NSPoint(x: 158, y: 312))
        fringe.line(to: NSPoint(x: 110, y: 258))
        fringe.close()
        NSGradient(colors: [hairTop, hairBot])?.draw(in: fringe, angle: -90)
        ink.setStroke()
        fringe.lineWidth = 12
        fringe.lineJoinStyle = .round
        fringe.stroke()
        let smile = NSBezierPath()
        smile.move(to: NSPoint(x: 232, y: 96))
        smile.curve(to: NSPoint(x: 282, y: 100), controlPoint1: NSPoint(x: 248, y: 78), controlPoint2: NSPoint(x: 266, y: 78))
        smile.lineWidth = 9
        smile.lineCapStyle = .round
        smile.stroke()
        img.unlockFocus()
        return img
    }
    func makeYellowIcon() -> NSImage {
        let img = NSImage(size: NSSize(width: 512, height: 512))
        img.lockFocus()
        let path = NSBezierPath(ovalIn: NSRect(x: 36, y: 36, width: 440, height: 440))
        NSGradient(colors: [NSColor(calibratedRed: 1, green: 0.84, blue: 0.14, alpha: 1), NSColor(calibratedRed: 0.93, green: 0.62, blue: 0.0, alpha: 1)])?.draw(in: path, angle: -60)
        NSColor(calibratedRed: 0.1, green: 0.07, blue: 0.03, alpha: 1).setStroke()
        path.lineWidth = 16
        path.stroke()
        NSColor(calibratedRed: 0.1, green: 0.07, blue: 0.03, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: 150, y: 270, width: 64, height: 84)).fill()
        NSBezierPath(ovalIn: NSRect(x: 290, y: 300, width: 76, height: 96)).fill()
        let smile = NSBezierPath()
        smile.move(to: NSPoint(x: 160, y: 190))
        smile.curve(to: NSPoint(x: 350, y: 205), controlPoint1: NSPoint(x: 220, y: 120), controlPoint2: NSPoint(x: 310, y: 130))
        smile.lineWidth = 18
        smile.lineCapStyle = .round
        smile.stroke()
        img.unlockFocus()
        return img
    }
}

let application = NSApplication.shared
let delegate = App()
appRef = delegate
application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()


