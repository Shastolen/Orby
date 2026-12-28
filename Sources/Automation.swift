import Cocoa
import PDFKit
import Vision
import Carbon.HIToolbox

// MARK: - hands: instant keyboard & mouse (CGEvent, no process spawns), app lookup, instant commands
// Ported from Island: these run in milliseconds and never wait on the language model.
let axMsg = "I need Accessibility permission to type and click. Open System Settings > Privacy & Security > Accessibility, switch Orby on, then relaunch Orby."
extension String { var trimmed: String { return trimmingCharacters(in: .whitespacesAndNewlines) } }

let evSrc = CGEventSource(stateID: .combinedSessionState)
let keyCodes: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14,
    "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27,
    "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36, "l": 37, "j": 38, "'": 39,
    "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50,
    "delete": 51, "escape": 53, "left": 123, "right": 124, "down": 125, "up": 126,
    "home": 115, "end": 119, "pageup": 116, "pagedown": 121
]
let keyAlias: [String: String] = ["enter": "return", "esc": "escape", "backspace": "delete", "spacebar": "space"]

func flagsFor(_ mods: [String]) -> CGEventFlags {
    var f: CGEventFlags = []
    for m in mods {
        switch m.lowercased() {
        case "command", "cmd": f.insert(.maskCommand)
        case "shift": f.insert(.maskShift)
        case "option", "opt", "alt": f.insert(.maskAlternate)
        case "control", "ctrl": f.insert(.maskControl)
        default: break
        }
    }
    return f
}
func tapKey(_ code: CGKeyCode, _ flags: CGEventFlags) {
    for d in [true, false] {
        let e = CGEvent(keyboardEventSource: evSrc, virtualKey: code, keyDown: d)
        e?.flags = flags
        e?.post(tap: .cghidEventTap)
    }
}
func typeTextFast(_ s: String) {
    let lines = s.components(separatedBy: "\n")
    for (i, line) in lines.enumerated() {
        let u = Array(line.utf16)
        var j = 0
        while j < u.count {
            let chunk = Array(u[j..<min(j + 20, u.count)])
            for d in [true, false] {
                let e = CGEvent(keyboardEventSource: evSrc, virtualKey: 0, keyDown: d)
                e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                e?.flags = []
                e?.post(tap: .cghidEventTap)
            }
            j += 20
            usleep(1500)
        }
        if i < lines.count - 1 { tapKey(36, []) }
    }
}
func pressKeyFast(_ name: String, _ mods: [String]) -> Bool {
    var k = name.lowercased()
    k = keyAlias[k] ?? k
    guard let code = keyCodes[k] else {
        if k.count == 1 { typeTextFast(k); return true }
        return false
    }
    tapKey(code, flagsFor(mods))
    return true
}
func mouseClickAt(_ p: CGPoint, double: Bool) {
    guard p.x.isFinite, p.y.isFinite else { return }
    CGEvent(mouseEventSource: evSrc, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(18_000)
    for n in 1...(double ? 2 : 1) {
        let down = CGEvent(mouseEventSource: evSrc, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left)
        down?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
        down?.post(tap: .cghidEventTap)
        usleep(12_000)
        let up = CGEvent(mouseEventSource: evSrc, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left)
        up?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
        up?.post(tap: .cghidEventTap)
        if double && n == 1 { usleep(65_000) }
    }
}
func scrollWheelBy(_ dy: Int) {
    CGEvent(scrollWheelEvent2Source: evSrc, units: .line, wheelCount: 1, wheel1: Int32(dy), wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
}

/// Synthetic keystrokes must reach the app the user was working in, never Orby's own panels.
/// Call from a background thread only.
@discardableResult
func focusExternal() -> Bool {
    if Thread.isMainThread { return true }
    var mine = false
    DispatchQueue.main.sync {
        mine = NSApp.isActive || appRef.ballWin.isKeyWindow || appRef.chatWin.isKeyWindow
    }
    if !mine { return true }
    var target: NSRunningApplication?
    DispatchQueue.main.sync { target = appRef.lastExternal }
    guard let t = target, !t.isTerminated else { return false }
    DispatchQueue.main.sync { _ = t.activate(options: [.activateIgnoringOtherApps]) }
    for _ in 0..<20 {
        Thread.sleep(forTimeInterval: 0.025)
        var front = false
        DispatchQueue.main.sync { front = (NSWorkspace.shared.frontmostApplication?.processIdentifier == t.processIdentifier) && !NSApp.isActive }
        if front { break }
    }
    Thread.sleep(forTimeInterval: 0.06)
    return true
}

// MARK: - apps: instant fuzzy lookup
enum Apps {
    static var index: [String: URL] = [:]
    static var staging: [String: URL] = [:]
    static let alias = ["vscode": "visual studio code", "code": "visual studio code", "settings": "system settings",
                        "preferences": "system settings", "system preferences": "system settings", "chrome": "google chrome",
                        "word": "microsoft word", "excel": "microsoft excel", "powerpoint": "microsoft powerpoint", "term": "terminal"]
    static var hintNames: [String] { return Array(index.keys.prefix(150)).map { $0.capitalized } }
    static func build() {
        let home = NSHomeDirectory()
        staging = [:]
        for dir in ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities", home + "/Applications"] { scan(dir, depth: 0) }
        index = staging
    }
    static func scan(_ dir: String, depth: Int) {
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return }
        for i in items {
            let full = dir + "/" + i
            if i.hasSuffix(".app") { staging[String(i.dropLast(4)).lowercased()] = URL(fileURLWithPath: full) }
            else if depth < 1, !i.hasPrefix(".") { scan(full, depth: depth + 1) }
        }
    }
    static func resolve(_ raw: String) -> (name: String, url: URL)? {
        var q = raw.lowercased().trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        if q.hasPrefix("the ") { q.removeFirst(4) }
        for s in [" app", " application"] where q.hasSuffix(s) { q.removeLast(s.count) }
        guard !q.isEmpty else { return nil }
        q = alias[q] ?? q
        func pack(_ k: String) -> (name: String, url: URL)? {
            guard let u = index[k] else { return nil }
            return (String(u.lastPathComponent.dropLast(4)), u)
        }
        if let r = pack(q) { return r }
        if let k = index.keys.filter({ $0.hasPrefix(q) }).min(by: { $0.count < $1.count }) { return pack(k) }
        if q.count >= 3, let k = index.keys.filter({ $0.contains(q) }).min(by: { $0.count < $1.count }) { return pack(k) }
        return nil
    }
    /// Launch and wait (briefly) until the app is frontmost. Background thread only.
    static func launch(_ app: (name: String, url: URL)) -> Bool {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        NSWorkspace.shared.openApplication(at: app.url, configuration: cfg) { _, err in ok = (err == nil); sem.signal() }
        _ = sem.wait(timeout: .now() + 5)
        if !ok { return false }
        let bid = Bundle(url: app.url)?.bundleIdentifier
        for _ in 0..<40 {
            if let b = bid, NSWorkspace.shared.frontmostApplication?.bundleIdentifier == b { break }
            Thread.sleep(forTimeInterval: 0.04)
        }
        Thread.sleep(forTimeInterval: 0.25)
        return true
    }
}


// MARK: - files: selection, search, PDF, move
var lastFile = ""
func finderSelection() -> [String] {
    let r = osa(["tell application \"Finder\"", "set out to \"\"", "repeat with i in (get selection)",
                 "set out to out & POSIX path of (i as alias) & linefeed", "end repeat", "return out", "end tell"])
    return r.2 == 0 ? r.0.components(separatedBy: "\n").filter { !$0.isEmpty } : []
}
func folderPath(_ n: String) -> String {
    let map = ["downloads": "Downloads", "download": "Downloads", "desktop": "Desktop", "documents": "Documents", "pictures": "Pictures"]
    if let m = map[n.lowercased()] { return HOME + "/" + m }
    return expand(n)
}
func findIn(_ folder: String, _ query: String) -> [String] {
    let norm = { (s: String) -> String in s.lowercased().replacingOccurrences(of: "[^a-z0-9]+", with: " ", options: .regularExpression).trimmed }
    let q = norm(query.replacingOccurrences(of: " dot ", with: "."))
    let words = q.split(separator: " ").map(String.init)
    if words.isEmpty { return [] }
    guard let en = FileManager.default.enumerator(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: [.contentModificationDateKey],
                                                  options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
    var hits: [(String, Int, Date)] = []
    var seen = 0
    while let u = en.nextObject() as? URL {
        seen += 1; if seen > 8000 { break }
        if en.level > 3 { en.skipDescendants(); continue }
        let full = norm(u.lastPathComponent), stem = norm(u.deletingPathExtension().lastPathComponent)
        if !words.allSatisfy({ full.contains($0) }) { continue }
        let score = (stem == q || full == q) ? 3 : (stem.hasPrefix(q) ? 2 : 1)
        let d = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
        hits.append((u.path, score, d))
    }
    return hits.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.2 > $1.2 }.map { $0.0 }
}
func freePath(_ p: String) -> String {
    let u = URL(fileURLWithPath: p)
    let ext = u.pathExtension, stem = u.deletingPathExtension().path
    var out = p, n = 2
    while FileManager.default.fileExists(atPath: out) { out = stem + " \(n)" + (ext.isEmpty ? "" : "." + ext); n += 1 }
    return out
}
func toPDF(_ path: String) -> (Bool, String) {
    let u = URL(fileURLWithPath: path)
    let ext = u.pathExtension.lowercased()
    if !FileManager.default.fileExists(atPath: path) { return (false, "No file at " + path) }
    if ext == "pdf" { return (false, "That is already a PDF.") }
    let out = freePath(u.deletingPathExtension().path + ".pdf")
    let done = { () -> (Bool, String) in lastFile = out; return (true, out) }
    if ["png", "jpg", "jpeg", "heic", "gif", "tif", "tiff", "bmp", "webp"].contains(ext) {
        guard let img = NSImage(contentsOf: u), let page = PDFPage(image: img) else { return (false, "I couldn't read that image.") }
        let doc = PDFDocument(); doc.insert(page, at: 0)
        return doc.write(toFile: out) ? done() : (false, "I couldn't save the PDF.")
    }
    let office = ["doc", "docx", "odt", "ppt", "pptx", "odp", "xls", "xlsx", "ods", "csv"]
    let soffice = "/Applications/LibreOffice.app/Contents/MacOS/soffice"
    if office.contains(ext) && FileManager.default.fileExists(atPath: soffice) {
        let tmp = NSTemporaryDirectory() + "orby_pdf_" + UUID().uuidString
        _ = runProc(soffice, ["--headless", "--convert-to", "pdf", "--outdir", tmp, path], timeout: 90)
        let made = tmp + "/" + u.deletingPathExtension().lastPathComponent + ".pdf"
        if (try? FileManager.default.moveItem(atPath: made, toPath: out)) != nil { return done() }
    }
    if ["ppt", "pptx", "odp", "xls", "xlsx", "ods", "pages", "key", "numbers"].contains(ext) {
        return (false, "I can't convert ." + ext + " files by myself. Install LibreOffice (not for Pages, Keynote or Numbers), or export to PDF from the app.")
    }
    var text: NSAttributedString?
    if ["doc", "docx", "odt", "rtf", "rtfd"].contains(ext) {
        text = try? NSAttributedString(url: u, options: [:], documentAttributes: nil)
    } else if ext == "html" || ext == "htm" {
        let r = runProc("/usr/bin/textutil", ["-convert", "txt", "-stdout", path])
        if r.code == 0 { text = NSAttributedString(string: r.out, attributes: [.font: NSFont.systemFont(ofSize: 12)]) }
    } else if let s = try? String(contentsOf: u, encoding: .utf8) {
        text = NSAttributedString(string: s, attributes: [.font: NSFont.userFixedPitchFont(ofSize: 10) ?? NSFont.systemFont(ofSize: 11)])
    }
    guard let body = text, body.length > 0 else { return (false, "I can't turn that kind of file into a PDF.") }
    var box = CGRect(x: 0, y: 0, width: 595, height: 842)
    guard let ctx = CGContext(URL(fileURLWithPath: out) as CFURL, mediaBox: &box, nil) else { return (false, "I couldn't save the PDF there.") }
    let setter = CTFramesetterCreateWithAttributedString(body)
    var at = 0
    while at < body.length {
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: at, length: 0), CGPath(rect: box.insetBy(dx: 54, dy: 54), transform: nil), nil)
        CTFrameDraw(frame, ctx)
        let v = CTFrameGetVisibleStringRange(frame)
        ctx.endPDFPage()
        if v.length == 0 { break }
        at += v.length
    }
    ctx.closePDF()
    return done()
}
func fileOp(_ action: String, _ path: String, _ dest: String) -> (Bool, String) {
    let fm = FileManager.default
    let p = expand(path)
    if !fm.fileExists(atPath: p) { return (false, "No file at " + p) }
    let u = URL(fileURLWithPath: p)
    do {
        switch action {
        case "open": lastFile = p; return NSWorkspace.shared.open(u) ? (true, "Opened " + u.lastPathComponent) : (false, "Could not open " + u.lastPathComponent)
        case "reveal": lastFile = p; NSWorkspace.shared.activateFileViewerSelecting([u]); return (true, "Showing " + u.lastPathComponent)
        case "trash": try fm.trashItem(at: u, resultingItemURL: nil); return (true, "Moved \(u.lastPathComponent) to Trash")
        case "move", "copy", "rename":
            if dest.isEmpty { return (false, "Where to?") }
            var to = action == "rename" ? u.deletingLastPathComponent().path + "/" + (dest as NSString).lastPathComponent : folderPath(dest)
            var isDir: ObjCBool = false
            if action != "rename" && fm.fileExists(atPath: to, isDirectory: &isDir) && isDir.boolValue { to += "/" + u.lastPathComponent }
            to = freePath(to)
            if action == "copy" { try fm.copyItem(atPath: p, toPath: to) } else { try fm.moveItem(atPath: p, toPath: to) }
            lastFile = to
            return (true, (action == "copy" ? "Copied to " : action == "move" ? "Moved to " : "Renamed to ") + to)
        default: return (false, "Unknown file action.")
        }
    } catch { return (false, error.localizedDescription) }
}

// MARK: - instant file and Safari tab commands (no model)
struct Tab { let w: Int; let t: Int; let name: String; let url: String }
func safariTabs() -> [Tab] {
    if NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Safari").isEmpty { return [] }
    let r = osa(["tell application \"Safari\"", "set out to \"\"", "repeat with w from 1 to count of windows", "try",
                 "repeat with t from 1 to count of tabs of window w", "set x to tab t of window w",
                 "set out to out & w & tab & t & tab & (name of x) & tab & (URL of x) & linefeed", "end repeat", "end try", "end repeat",
                 "return out", "end tell"])
    return r.0.components(separatedBy: "\n").compactMap { line -> Tab? in
        let f = line.components(separatedBy: "\t")
        guard f.count >= 4, let w = Int(f[0]), let t = Int(f[1]) else { return nil }
        return Tab(w: w, t: t, name: f[2], url: f[3])
    }
}
func tabList(_ tabs: [Tab]) -> String {
    if tabs.isEmpty { return "No Safari tabs are open." }
    return tabs.prefix(30).map { "\($0.w).\($0.t)  \(clip($0.name, 50))  (\(URL(string: $0.url)?.host ?? ""))" }.joined(separator: "\n")
}
func findTabs(_ q: String) -> [Tab] {
    let words = q.lowercased().split(separator: " ").map(String.init)
    if words.isEmpty { return [] }
    return safariTabs().filter { tab in
        let hay = (tab.name + " " + tab.url).lowercased()
        return words.allSatisfy { hay.contains($0) }
    }
}
func selectTab(_ tab: Tab) -> Bool {
    return osa(["tell application \"Safari\"", "activate", "set current tab of window \(tab.w) to tab \(tab.t) of window \(tab.w)",
                "set index of window \(tab.w) to 1", "end tell"]).2 == 0
}
func closeTab(_ tab: Tab) -> Bool {
    return osa(["tell application \"Safari\" to close tab \(tab.t) of window \(tab.w)"]).2 == 0
}


// MARK: - tools
let jsElements = #"""
(function(){var q='a[href],button,input,select,textarea,[role=button],[role=link],[role=tab],[role=menuitem],[role=checkbox],[onclick],summary';var els=[].slice.call(document.querySelectorAll(q));var out=[];var n=0;els.forEach(function(e){if(n>=100)return;var r=e.getBoundingClientRect();if(r.width<2||r.height<2)return;var cs=getComputedStyle(e);if(cs.visibility==='hidden'||cs.display==='none')return;if(r.bottom<-40||r.top>innerHeight*2.5)return;n++;e.setAttribute('data-vid',n);var label=(e.innerText||e.value||e.placeholder||e.getAttribute('aria-label')||e.title||e.alt||'').trim().replace(/\s+/g,' ').slice(0,70);out.push(n+' | '+e.tagName.toLowerCase()+(e.type?':'+e.type:'')+' | '+label+(e.href?' | '+e.href.slice(0,90):''))});return out.length?out.join('\n'):'no interactive elements found'})()
"""#
let jsClick = #"""
(function(p){function vis(e){var r=e.getBoundingClientRect();return r.width>1&&r.height>1}var el=null;if(p.id){el=document.querySelector('[data-vid="'+p.id+'"]')}if(!el&&p.selector){try{el=document.querySelector(p.selector)}catch(e){}}if(!el&&p.text){var t=String(p.text).toLowerCase();var c=[].slice.call(document.querySelectorAll('a,button,input[type=submit],input[type=button],[role=button],[role=link],[role=tab],summary,label,li,span,div,h1,h2,h3'));c=c.filter(function(e){return vis(e)&&((e.innerText||e.value||e.getAttribute('aria-label')||'').toLowerCase().indexOf(t)>=0)});c.sort(function(a,b){return (a.innerText||'').length-(b.innerText||'').length});el=c[0]}if(!el)return 'NOT FOUND – call elements again';el.scrollIntoView({block:'center'});var r=el.getBoundingClientRect();['mouseover','mousedown','mouseup','click'].forEach(function(n){el.dispatchEvent(new MouseEvent(n,{bubbles:true,cancelable:true,view:window,clientX:r.left+r.width/2,clientY:r.top+r.height/2}))});if(el.focus)el.focus();return 'clicked '+el.tagName.toLowerCase()+': '+(el.innerText||el.value||el.getAttribute('aria-label')||'').trim().slice(0,60)})(__P__)
"""#
let jsType = #"""
(function(p){var el=null;if(p.id)el=document.querySelector('[data-vid="'+p.id+'"]');if(!el&&p.selector){try{el=document.querySelector(p.selector)}catch(e){}}if(!el){var ae=document.activeElement;el=(ae&&ae!==document.body)?ae:document.querySelector('input[type=search],input[type=text],input:not([type]),textarea,[contenteditable=true]')}if(!el)return 'NO INPUT FOUND';el.scrollIntoView({block:'center'});el.focus();var txt=String(p.text||'');if(el.isContentEditable){document.execCommand('selectAll');document.execCommand('insertText',false,txt)}else{var proto=el.tagName==='TEXTAREA'?HTMLTextAreaElement.prototype:HTMLInputElement.prototype;var d=Object.getOwnPropertyDescriptor(proto,'value');var nv=p.append?((el.value||'')+txt):txt;if(d&&d.set)d.set.call(el,nv);else el.value=nv;el.dispatchEvent(new Event('input',{bubbles:true}));el.dispatchEvent(new Event('change',{bubbles:true}))}if(p.submit){['keydown','keypress','keyup'].forEach(function(n){el.dispatchEvent(new KeyboardEvent(n,{key:'Enter',code:'Enter',keyCode:13,which:13,bubbles:true}))});var f=el.form;if(f){if(f.requestSubmit)f.requestSubmit();else f.submit()}}return 'typed into '+el.tagName.toLowerCase()+(p.submit?' and submitted':'')})(__P__)
"""#

func safariErr(_ e: String) -> String {
    if e.contains("Allow JavaScript from Apple Events") || e.contains("JavaScript") {
        return "Safari is blocking JavaScript control. One-time fix: in Safari open Settings > Advanced and tick 'Show features for web developers', then menu Develop > Developer Settings > tick 'Allow JavaScript from Apple Events'."
    }
    if e.contains("-1743") || e.lowercased().contains("not authorized") {
        return "macOS blocked Orby from controlling Safari. Allow it in System Settings > Privacy & Security > Automation."
    }
    return e
}
func safariJS(_ js: String, target: String = "current tab of front window") -> (String, Bool) {
    let r = osa(["on run argv", "tell application \"Safari\"", "return do JavaScript (item 1 of argv) in \(target)", "end tell", "end run"], args: [js], timeout: 25)
    if r.2 != 0 { return (safariErr(r.1), false) }
    return (r.0, true)
}
func safariTool(_ a: [String: Any]) -> [String: Any] {
    let act = str(a, "action")
    let q = str(a, "text")
    if act == "tabs" { return ["text": "Open tabs (window.tab):\n" + tabList(safariTabs())] }
    if (act == "switch_tab" || act == "close_tab") && !q.isEmpty {
        guard let t = findTabs(q).first else { return ["text": "Cannot find a tab matching \(q). Open tabs:\n" + tabList(safariTabs())] }
        let ok = act == "switch_tab" ? selectTab(t) : closeTab(t)
        return ["text": ok ? (act == "switch_tab" ? "Switched to " : "Closed ") + t.name + "\nOpen tabs:\n" + tabList(safariTabs()) : "Cannot control Safari tabs."]
    }
    var r = safariRaw(a)
    if ["open_url", "search", "click", "type", "back", "forward", "switch_tab", "scroll", "reload"].contains(act), let t = r["text"] as? String, !t.hasPrefix("Safari error"), !t.contains("blocking JavaScript") {
        Thread.sleep(forTimeInterval: 0.6)
        let els = safariJS(jsElements)
        if els.1 { r["text"] = t + "\n\nNow on screen:\n" + clip(els.0, 2500) }
    }
    return r
}
func safariRaw(_ a: [String: Any]) -> [String: Any] {
    let act = str(a, "action")
    func ok(_ t: String) -> [String: Any] { return ["text": t] }
    switch act {
    case "open_url":
        var u = str(a, "url").trimmingCharacters(in: .whitespaces)
        if u.isEmpty { return ok("open_url needs a url") }
        if !u.contains("://") { u = (u.contains(".") && !u.contains(" ")) ? "https://" + u : "https://duckduckgo.com/?q=" + enc(u) }
        let nt = ((a["new_tab"] as? Bool) ?? true) ? "yes" : "no"
        let r = osa(["on run argv", "set u to item 1 of argv", "set nt to item 2 of argv", "tell application \"Safari\"", "activate",
                     "if (count of windows) = 0 then", "make new document with properties {URL:u}", "else if nt is \"yes\" then",
                     "tell front window to set current tab to (make new tab with properties {URL:u})", "else",
                     "set URL of current tab of front window to u", "end if", "end tell", "end run"], args: [u, nt])
        if r.2 != 0 { return ok("Safari error: " + safariErr(r.1)) }
        Thread.sleep(forTimeInterval: 0.25)
        for _ in 0..<40 {
            let (st, good) = safariJS("document.readyState")
            if !good || st == "complete" { break }
            Thread.sleep(forTimeInterval: 0.15)
        }
        let (t, good) = safariJS("document.title + ' | ' + location.href")
        return ok(good ? "Opened: " + t : "Opened \(u) in Safari. " + t)
    case "tabs":
        let r = osa(["tell application \"Safari\"", "if (count of windows) = 0 then return \"No Safari windows open.\"", "set out to \"\"",
                     "repeat with w from 1 to count of windows", "repeat with t from 1 to count of tabs of window w", "set nm to \"\"", "set ur to \"\"",
                     "try", "set nm to name of tab t of window w", "end try", "try", "set ur to URL of tab t of window w", "end try",
                     "set out to out & w & \".\" & t & \"  \" & nm & \"  |  \" & ur & linefeed", "end repeat", "end repeat", "return out", "end tell"])
        return ok(r.2 == 0 ? r.0 : "Safari error: " + safariErr(r.1))
    case "switch_tab":
        let w = Int(num(a, "window", 1)), t = Int(num(a, "tab", 1))
        let r = osa(["on run argv", "tell application \"Safari\"", "activate", "set w to (item 1 of argv) as integer", "set t to (item 2 of argv) as integer",
                     "set index of window w to 1", "set current tab of window 1 to tab t of window 1", "end tell", "end run"], args: ["\(w)", "\(t)"])
        return ok(r.2 == 0 ? "Switched to window \(w) tab \(t)" : "Safari error: " + safariErr(r.1))
    case "close_tab":
        let r = osa(["tell application \"Safari\" to close current tab of front window"])
        return ok(r.2 == 0 ? "Closed tab" : "Safari error: " + safariErr(r.1))
    case "page_text":
        let lim = Int(num(a, "max_chars", 7000))
        let (t, good) = safariJS("(function(){var t=(document.body&&document.body.innerText)||'';return document.title+'\\n'+location.href+'\\n\\n'+t.replace(/\\n{3,}/g,'\\n\\n').slice(0,\(lim))})()")
        return ok(good ? clip(t, lim + 400) : t)
    case "elements":
        let (t, _) = safariJS(jsElements)
        return ok(t)
    case "click":
        let p: [String: Any] = ["id": str(a, "id"), "selector": str(a, "selector"), "text": str(a, "text")]
        let (t, _) = safariJS(jsClick.replacingOccurrences(of: "__P__", with: jsonString(p)))
        Thread.sleep(forTimeInterval: 0.4)
        return ok(t)
    case "type":
        let p: [String: Any] = ["id": str(a, "id"), "selector": str(a, "selector"), "text": str(a, "text"), "submit": flag(a, "submit", false), "append": flag(a, "append", false)]
        let (t, _) = safariJS(jsType.replacingOccurrences(of: "__P__", with: jsonString(p)))
        Thread.sleep(forTimeInterval: 0.4)
        return ok(t)
    case "scroll":
        let d = str(a, "direction").lowercased()
        var js = "window.scrollBy({top:innerHeight*0.8,behavior:'smooth'});'scrolled down'"
        if d == "up" { js = "window.scrollBy({top:-innerHeight*0.8,behavior:'smooth'});'scrolled up'" }
        if d == "top" { js = "window.scrollTo({top:0,behavior:'smooth'});'at top'" }
        if d == "bottom" { js = "window.scrollTo({top:document.body.scrollHeight,behavior:'smooth'});'at bottom'" }
        let (t, _) = safariJS(js)
        return ok(t)
    case "search":
        let q = str(a, "text").isEmpty ? str(a, "url") : str(a, "text")
        if q.isEmpty { return ok("search needs text") }
        let eng = str(a, "engine").lowercased()
        var u = "https://www.google.com/search?q=" + enc(q)
        if eng.contains("youtube") { u = "https://www.youtube.com/results?search_query=" + enc(q) }
        else if eng.contains("duck") { u = "https://duckduckgo.com/?q=" + enc(q) }
        else if eng.contains("map") { u = "https://www.google.com/maps/search/" + enc(q) }
        else if eng.contains("amazon") { u = "https://www.amazon.in/s?k=" + enc(q) }
        else if eng.contains("wiki") { u = "https://en.wikipedia.org/w/index.php?search=" + enc(q) }
        return safariRaw(["action": "open_url", "url": u, "new_tab": (a["new_tab"] as? Bool) ?? true])
    case "media":
        let cmdw = str(a, "text").lowercased()
        let what = cmdw.isEmpty ? (str(a, "value").isEmpty ? "toggle" : str(a, "value").lowercased()) : cmdw
        let js = "(function(w){var v=document.querySelector('video')||document.querySelector('audio');if(!v)return 'no video or audio on this page';" +
            "try{if(w=='play'){v.play()}else if(w=='pause'){v.pause()}else if(w=='mute'){v.muted=true}else if(w=='unmute'){v.muted=false}" +
            "else if(w=='fullscreen'){(v.webkitEnterFullscreen||v.requestFullscreen||function(){}).call(v)}" +
            "else if(/^(forward|skip)/.test(w)){v.currentTime+=10}else if(/^(back|rewind)/.test(w)){v.currentTime-=10}" +
            "else if(/^seek/.test(w)){var m=w.match(/(\\d+)/);if(m)v.currentTime=+m[1]}else{v.paused?v.play():v.pause()}}catch(e){return 'blocked: '+e}" +
            "return (v.paused?'paused':'playing')+' at '+Math.round(v.currentTime)+'s of '+Math.round(v.duration||0)+'s'+(v.muted?' (muted)':'')})(" + jsonString(what) + ")"
        var (t, good) = safariJS(js)
        Thread.sleep(forTimeInterval: 0.4)
        // Safari blocks scripted autoplay; a real "k" keypress starts YouTube-style players
        if good && (what == "play" || what == "toggle") && AXIsProcessTrusted() {
            let st = safariJS("(function(){var v=document.querySelector('video');return v?(v.paused?'paused':'playing'):'none'})()").0
            if st == "paused" { tapKey(40, []); Thread.sleep(forTimeInterval: 0.5); t = "playing (started with the k key)" }
        }
        return ok(good ? t : "Safari error: " + t)
    case "back": return ok(safariJS("history.back();'went back'").0)
    case "forward": return ok(safariJS("history.forward();'went forward'").0)
    case "reload": return ok(safariJS("location.reload();'reloaded'").0)
    case "run_js":
        let code = str(a, "code")
        let wrapped = "(function(){try{var r=eval(\(jsonString(code)));return (typeof r==='object')?JSON.stringify(r):String(r)}catch(e){return 'ERROR '+e}})()"
        return ok(clip(safariJS(wrapped).0, 6000))
    default:
        return ok("Unknown safari action '\(act)'. Actions: open_url, search, media, tabs, switch_tab, close_tab, page_text, elements, click, type, scroll, back, forward, reload, run_js.")
    }
}

func orbyChatCovers(_ x: Double, _ y: Double, _ sh: Double) -> Bool {
    var hit = false
    DispatchQueue.main.sync {
        if let w = appRef.chatWin, w.isVisible {
            let f = w.frame
            if x >= Double(f.minX) && x <= Double(f.maxX) && y >= sh - Double(f.maxY) && y <= sh - Double(f.minY) { hit = true }
        }
    }
    return hit
}
func screenMatches(_ q: String) -> [(text: String, x: Double, y: Double, score: Int)] {
    let path = NSTemporaryDirectory() + "orby_find.png"
    try? FileManager.default.removeItem(atPath: path)
    runProc("/usr/sbin/screencapture", ["-x", "-m", "-t", "png", path], timeout: 10)
    guard let img = NSImage(contentsOfFile: path),
          let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil),
          let scr = NSScreen.screens.first else { return [] }
    let sw = Double(scr.frame.width)
    let sh = Double(scr.frame.height)
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.usesLanguageCorrection = false
    let handler = VNImageRequestHandler(cgImage: cg, options: [:])
    try? handler.perform([req])
    let obs = (req.results as? [VNRecognizedTextObservation]) ?? []
    let ql = q.lowercased()
    var out: [(text: String, x: Double, y: Double, score: Int)] = []
    for o in obs {
        guard let c = o.topCandidates(1).first else { continue }
        let s = c.string
        guard let r = s.range(of: q, options: .caseInsensitive) else { continue }
        let box = (try? c.boundingBox(for: r))?.boundingBox ?? o.boundingBox
        let cx = Double(box.midX) * sw
        let cy = (1.0 - Double(box.midY)) * sh
        if orbyChatCovers(cx, cy, sh) { continue }
        var score = 50 - min(40, abs(s.count - q.count))
        if s.lowercased() == ql { score = 100 }
        out.append((text: s, x: cx, y: cy, score: score))
    }
    out.sort { $0.score > $1.score }
    return out
}

func execTool(_ name: String, _ a: [String: Any]) -> [String: Any] {
    switch name {
    case "run_shell":
        let cmd = str(a, "command")
        if cmd.isEmpty { return ["text": "No command given."] }
        if isRisky(cmd) && !confirmRisk("Run this command?\n\n" + cmd) { return ["text": "The user denied permission to run that command."] }
        return ["text": fmtProc(runProc("/bin/zsh", ["-lc", cmd], timeout: num(a, "timeout", 30)))]
    case "run_python":
        let code = str(a, "code")
        if matches(code, "rmtree|remove|unlink|rmdir|rename|replace\\(|shutil|subprocess|os\\.system|popen|write|open\\([^)]*['\"][wax]|rm -|sudo") && !confirmRisk("Run this Python?\n\n" + code) { return ["text": "The user denied permission."] }
        let f = NSTemporaryDirectory() + "orby_\(UUID().uuidString).py"
        try? code.write(toFile: f, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: f) }
        return ["text": fmtProc(runProc("/usr/bin/env", ["python3", f], timeout: num(a, "timeout", 60)))]
    case "applescript":
        let script = str(a, "script")
        let lang = str(a, "language").lowercased().hasPrefix("j") ? "JavaScript" : "AppleScript"
        if matches(script, "\\b(delete|shut down|restart|log out|empty trash|sudo|rm |do shell script|move|duplicate|send)\\b") && !confirmRisk("Run this script?\n\n" + script) { return ["text": "The user denied permission."] }
        let r = osa(script.components(separatedBy: "\n"), lang: lang, timeout: num(a, "timeout", 40))
        return ["text": r.2 == 0 ? (r.0.isEmpty ? "(done)" : clip(r.0, 6000)) : "AppleScript error: " + r.1]
    case "open":
        let t = str(a, "target")
        if t.isEmpty { return ["text": "Nothing to open."] }
        let pathLike = t.contains("://") || t.hasPrefix("/") || t.hasPrefix("~") || t.hasPrefix(".")
        var r = pathLike ? runProc("/usr/bin/open", [expand(t)]) : runProc("/usr/bin/open", ["-a", t])
        if r.code != 0 && !pathLike { r = runProc("/usr/bin/open", [t]) }
        return ["text": r.code == 0 ? "Opened \(t)" : "Could not open \(t): " + r.err]
    case "read_file":
        let p = expand(str(a, "path"))
        let maxc = Int(num(a, "max_chars", 12000))
        if !FileManager.default.fileExists(atPath: p) { return ["text": "Cannot read \(p): no such file."] }
        let ext = (p as NSString).pathExtension.lowercased()
        if ext == "pdf" {
            guard let doc = PDFDocument(url: URL(fileURLWithPath: p)) else { return ["text": "Could not open that PDF."] }
            let n = doc.pageCount
            let sp = max(1, Int(num(a, "start_page", 1)))
            let ep = min(n, Int(num(a, "end_page", Double(sp + 9))))
            var txt = ""
            if sp <= ep {
                for i in (sp - 1)..<ep {
                    let pg = doc.page(at: i)?.string ?? ""
                    txt += "--- page \(i + 1) ---\n" + pg + "\n"
                }
            }
            if txt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return ["text": "That PDF has \(n) pages but no selectable text (it may be scanned). Try look_at_image on it."] }
            return ["text": "PDF, \(n) pages. Showing pages \(sp) to \(ep).\n" + clip(txt, maxc)]
        }
        if ["docx", "doc", "rtf", "rtfd", "odt", "html", "htm", "webarchive"].contains(ext) {
            let r = runProc("/usr/bin/textutil", ["-convert", "txt", "-stdout", p], timeout: 25)
            if r.code == 0 { return ["text": clip(r.out, maxc)] }
            return ["text": "Could not convert that document: " + r.err]
        }
        guard let d = FileManager.default.contents(atPath: p) else { return ["text": "Cannot read \(p)"] }
        guard let s = String(data: d, encoding: .utf8) else { return ["text": "\(p) is a binary file (\(d.count) bytes). For images use look_at_image."] }
        let sl = Int(num(a, "start_line", 0))
        let el = Int(num(a, "end_line", 0))
        if sl > 0 || el > 0 {
            let lines = s.components(separatedBy: "\n")
            let from = max(1, sl)
            let to = min(lines.count, el > 0 ? el : lines.count)
            if from > to { return ["text": "The file has \(lines.count) lines."] }
            var out = ""
            for i in (from - 1)..<to { out += String(i + 1) + ": " + lines[i] + "\n" }
            return ["text": clip(out, maxc)]
        }
        return ["text": clip(s, maxc)]
    case "write_file":
        let p = expand(str(a, "path"))
        let content = str(a, "content")
        let append = flag(a, "append", false)
        if FileManager.default.fileExists(atPath: p) && !append && !p.hasPrefix("/tmp") && !confirmRisk("Overwrite this file?\n\n" + p) { return ["text": "The user denied overwriting \(p)."] }
        do {
            try FileManager.default.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            if append, let h = FileHandle(forWritingAtPath: p) {
                h.seekToEndOfFile(); h.write(content.data(using: .utf8) ?? Data()); h.closeFile()
            } else { try content.write(toFile: p, atomically: true, encoding: .utf8) }
            return ["text": "Wrote \(content.count) characters to \(p)"]
        } catch { return ["text": "Write failed: \(error.localizedDescription)"] }
    case "finder_selection":
        let f = finderSelection()
        return ["text": f.isEmpty ? "Nothing is selected in Finder." : "Selected in Finder:\n" + f.joined(separator: "\n")]
    case "to_pdf":
        let p = str(a, "path").isEmpty ? (finderSelection().first ?? lastFile) : expand(str(a, "path"))
        let r = toPDF(p)
        return ["text": r.0 ? "Saved PDF: " + r.1 : "Cannot convert: " + r.1]
    case "file_op":
        let act = str(a, "action"), p = str(a, "path")
        if act == "trash" && !confirmRisk("Move to Trash?\n\n" + p) { return ["text": "The user denied that."] }
        let r = fileOp(act, p, str(a, "destination"))
        return ["text": r.0 ? r.1 : "Cannot: " + r.1]
    case "list_dir":
        let p = expand(str(a, "path").isEmpty ? "~" : str(a, "path"))
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: p) else { return ["text": "Cannot list \(p)"] }
        var lines = [String]()
        for i in items.sorted().prefix(250) {
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: p + "/" + i, isDirectory: &isDir)
            lines.append(i + (isDir.boolValue ? "/" : ""))
        }
        return ["text": lines.joined(separator: "\n") + (items.count > 250 ? "\n…and \(items.count - 250) more" : "")]
    case "web_search":
        let q = str(a, "query")
        if q.isEmpty { return ["text": "No query."] }
        return ["text": webSearch(q, count: Int(num(a, "results", 8)), readPages: Int(num(a, "read_pages", 3)), recency: str(a, "recency"))]
    case "fetch_url":
        var u = str(a, "url")
        if !u.contains("://") { u = "https://" + u }
        return ["text": clip("URL: \(u)\n" + fetchText(u, limit: Int(num(a, "max_chars", 9000))), Int(num(a, "max_chars", 9000)) + 300)]
    case "look_at_screen", "read_screen_text":
        guard let (path, b64) = captureScreen() else {
            return ["text": "Could not capture the screen. Allow Orby in System Settings > Privacy & Security > Screen & System Audio Recording, then relaunch Orby."]
        }
        var note = ""
        if !CGPreflightScreenCaptureAccess() { note = "\n(Note: Screen Recording permission may be missing; the capture might only show the wallpaper.)" }
        let text = ocr(path)
        if name == "read_screen_text" { return ["text": "On-screen text:\n" + clip(text, 8000) + note] }
        return ["text": "Screenshot captured.\nOn-screen text (OCR):\n" + clip(text, 3500) + note, "image": b64]
    case "look_at_user":
        let sem = DispatchSemaphore(value: 0)
        var img: String?
        var err: String?
        appRef.cam.grab { i, e in img = i; err = e; sem.signal() }
        _ = sem.wait(timeout: .now() + 12)
        if let i = img { return ["text": "Camera photo captured.", "image": i] }
        return ["text": err ?? "Camera failed."]
    case "safari":
        return safariTool(a)
    case "clipboard":
        if str(a, "action") == "set" {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(str(a, "text"), forType: .string)
            return ["text": "Clipboard set."]
        }
        return ["text": NSPasteboard.general.string(forType: .string) ?? "(clipboard is empty)"]
    case "type_text":
        let t = str(a, "text")
        if t.isEmpty { return ["text": "Nothing to type."] }
        if !AXIsProcessTrusted() { return ["text": axMsg] }
        if !focusExternal() { return ["text": "I can't tell which app to type into. Click the app or text field first, then ask again."] }
        if t.count > 500 {
            let old = NSPasteboard.general.string(forType: .string)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(t, forType: .string)
            tapKey(9, .maskCommand)
            Thread.sleep(forTimeInterval: 0.4)
            if let o = old { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(o, forType: .string) }
            return ["text": "Typed (pasted) \(t.count) characters."]
        }
        typeTextFast(t)
        return ["text": "Typed \(t.count) characters."]
    case "press_key":
        let key = str(a, "key")
        let rawMods: [String] = (a["modifiers"] as? [String]) ?? str(a, "modifiers").lowercased().components(separatedBy: CharacterSet(charactersIn: ", +"))
        let mods = rawMods.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if !AXIsProcessTrusted() { return ["text": axMsg] }
        focusExternal()
        return ["text": pressKeyFast(key, mods) ? "Pressed \(key)." : "Key press failed: I don't know the key '\(key)'."]
    case "_osa":
        let lang = str(a, "language").lowercased().hasPrefix("j") ? "JavaScript" : "AppleScript"
        let argv = (a["argv"] as? [String]) ?? []
        let r = osa(str(a, "script").components(separatedBy: "\n"), args: argv, lang: lang, timeout: num(a, "timeout", 40))
        return ["text": r.2 == 0 ? (r.0.isEmpty ? "(done)" : clip(r.0, 8000)) : "AppleScript error: " + r.1]
    case "_confirm":
        return ["text": confirmRisk(str(a, "text")) ? "yes" : "no"]
    case "look_at_image":
        let p = expand(str(a, "path"))
        if !FileManager.default.fileExists(atPath: p) { return ["text": "No file at \(p)."] }
        let tmp = NSTemporaryDirectory() + "orby_img.jpg"
        try? FileManager.default.removeItem(atPath: tmp)
        runProc("/usr/bin/sips", ["-s", "format", "jpeg", "-Z", "1400", p, "--out", tmp], timeout: 25)
        guard let d = FileManager.default.contents(atPath: tmp) else { return ["text": "Could not open that as an image."] }
        let found = ocr(tmp)
        let note = found.isEmpty ? "No readable text found in it." : "Text found in it (OCR):\n" + clip(found, 3000)
        return ["text": "Image loaded. " + note, "image": d.base64EncodedString()]
    case "find_on_screen", "click_text":
        let q = str(a, "text")
        if q.isEmpty { return ["text": "Tell me which text to look for."] }
        let ms = screenMatches(q)
        if ms.isEmpty { return ["text": "I can't see \"\(q)\" on the screen right now. Try read_screen_text to see what is visible."] }
        if name == "find_on_screen" {
            var lines: [String] = []
            for (i, m) in ms.prefix(8).enumerated() { lines.append("\(i + 1). \"\(clip(m.text, 60))\" at x=\(Int(m.x)), y=\(Int(m.y))") }
            return ["text": lines.joined(separator: "\n")]
        }
        if !AXIsProcessTrusted() { return ["text": axMsg] }
        let idx = max(1, Int(num(a, "index", 1)))
        let m = ms[min(idx, ms.count) - 1]
        focusExternal()
        mouseClickAt(CGPoint(x: m.x, y: m.y), double: flag(a, "double", false))
        return ["text": "Clicked \"\(clip(m.text, 60))\" at \(Int(m.x)),\(Int(m.y)). Use read_screen_text to confirm what happened."]
    case "click_at":
        let x = num(a, "x", 0), y = num(a, "y", 0)
        if !AXIsProcessTrusted() { return ["text": axMsg] }
        focusExternal()
        mouseClickAt(CGPoint(x: x, y: y), double: flag(a, "double", false))
        return ["text": "Clicked at \(Int(x)),\(Int(y))."]
    case "remember":
        let f = str(a, "fact").trimmingCharacters(in: .whitespacesAndNewlines)
        if f.isEmpty { return ["text": "Nothing to remember."] }
        memory.append(f); saveMemory()
        return ["text": "Remembered.", "memory": memory]
    case "forget":
        let k = str(a, "match").lowercased()
        memory.removeAll { $0.lowercased().contains(k) }
        saveMemory()
        return ["text": "Forgotten.", "memory": memory]
    default:
        return ["text": "Unknown tool \(name)."]
    }
}

