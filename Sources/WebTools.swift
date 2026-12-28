import Cocoa
import Vision
import AVFoundation

// MARK: - web
func httpGet(_ urlStr: String, method: String = "GET", body: String? = nil, timeout: Double = 9) -> (String, Int) {
    guard let url = URL(string: urlStr) else { return ("", 0) }
    var req = URLRequest(url: url, timeoutInterval: timeout)
    req.httpMethod = method
    req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
    req.setValue("text/html,application/xhtml+xml,*/*;q=0.8", forHTTPHeaderField: "Accept")
    req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
    if let b = body {
        req.httpBody = b.data(using: .utf8)
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    }
    var out = ""
    var code = 0
    let sem = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: req) { data, resp, _ in
        code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if let d = data {
            let capped = d.prefix(2_500_000)
            out = String(data: capped, encoding: .utf8) ?? String(data: capped, encoding: .isoLatin1) ?? ""
        }
        sem.signal()
    }.resume()
    _ = sem.wait(timeout: .now() + timeout + 2)
    return (out, code)
}

func decodeEntities(_ s: String) -> String {
    var t = s
    let map = ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&#x27;": "'", "&nbsp;": " ", "&apos;": "'", "&ndash;": "–", "&mdash;": "—", "&hellip;": "…", "&rsquo;": "’", "&lsquo;": "‘", "&ldquo;": "“", "&rdquo;": "”"]
    for (k, v) in map { t = t.replacingOccurrences(of: k, with: v) }
    for m in rx("&#(\\d{2,5});", t).reversed() {
        if let n = UInt32(m[1]), let u = Unicode.Scalar(n) {
            t = t.replacingOccurrences(of: m[0], with: String(Character(u)))
        }
    }
    return t
}
func stripTags(_ s: String) -> String {
    let t = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
    return decodeEntities(t).trimmingCharacters(in: .whitespacesAndNewlines)
}
func htmlToText(_ html: String, limit: Int) -> String {
    var s = html
    if let m = rx("<(article|main)[^>]*>(.*?)</\\1>", s).max(by: { $0[2].count < $1[2].count }), m[2].count > 800 { s = m[2] }
    for tag in ["script", "style", "noscript", "svg", "nav", "footer", "aside", "form", "iframe", "select"] {
        s = s.replacingOccurrences(of: "<\(tag)[^>]*>[\\s\\S]*?</\(tag)>", with: " ", options: [.regularExpression, .caseInsensitive])
    }
    s = s.replacingOccurrences(of: "<!--[\\s\\S]*?-->", with: " ", options: .regularExpression)
    s = s.replacingOccurrences(of: "</(p|div|li|h[1-6]|tr|section|article)>|<br\\s*/?>", with: "\n", options: [.regularExpression, .caseInsensitive])
    s = s.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
    s = decodeEntities(s)
    s = s.replacingOccurrences(of: "[ \\t\\u{00A0}]+", with: " ", options: .regularExpression)
    s = s.replacingOccurrences(of: "\\s*\\n\\s*", with: "\n", options: .regularExpression)
    return String(s.trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit))
}
func fetchText(_ url: String, limit: Int) -> String {
    let (h, code) = httpGet(url, timeout: 7)
    if h.isEmpty { return "(could not load, status \(code))" }
    if h.hasPrefix("%PDF") { return "(PDF – not readable here)" }
    var title = ""
    if let m = rx("<title[^>]*>(.*?)</title>", h).first { title = stripTags(m[1]) }
    let body = htmlToText(h, limit: limit)
    return (title.isEmpty ? "" : "Title: " + title + "\n") + body
}

struct SR { var title: String; var url: String; var snippet: String }

func normKey(_ u: String) -> String {
    var k = u.lowercased()
    for p in ["https://", "http://", "www."] { if k.hasPrefix(p) { k = String(k.dropFirst(p.count)) } }
    while k.hasSuffix("/") { k.removeLast() }
    return k
}
func searchDDG(_ q: String, _ rc: String) -> [SR] {
    var body = "q=\(enc(q))&b=&kl=wt-wt"
    if !rc.isEmpty { body += "&df=\(rc)" }
    let (html, _) = httpGet("https://html.duckduckgo.com/html/", method: "POST", body: body)
    var out = [SR]()
    for b in html.components(separatedBy: "class=\"result__a\"").dropFirst() {
        guard let hm = rx("^[^>]*href=\"([^\"]+)\"[^>]*>(.*?)</a>", b).first else { continue }
        var u = decodeEntities(hm[1])
        if let r = u.range(of: "uddg=") {
            var rest = String(u[r.upperBound...])
            if let amp = rest.firstIndex(of: "&") { rest = String(rest[..<amp]) }
            u = rest.removingPercentEncoding ?? rest
        } else if u.hasPrefix("//") { u = "https:" + u }
        if u.contains("duckduckgo.com/y.js") || !u.hasPrefix("http") { continue }
        var sn = ""
        if let sm = rx("class=\"result__snippet\"[^>]*>(.*?)</a>", b).first { sn = stripTags(sm[1]) }
        out.append(SR(title: stripTags(hm[2]), url: u, snippet: sn))
    }
    return out
}
func unwrapBing(_ u: String) -> String {
    if u.contains("bing.com/ck/a"), let m = rx("[?&]u=a1([^&]+)", u).first {
        var b = m[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        if let d = Data(base64Encoded: b), let s = String(data: d, encoding: .utf8) { return s }
    }
    return u
}
func searchBing(_ q: String, _ recency: String) -> [SR] {
    var url = "https://www.bing.com/search?q=\(enc(q))&setlang=en-US&cc=US"
    let f = ["day": "ez1", "week": "ez2", "month": "ez3"][recency] ?? ""
    if !f.isEmpty { url += "&filters=" + enc("ex1:\"\(f)\"") }
    let (html, _) = httpGet(url)
    var out = [SR]()
    for b in html.components(separatedBy: "<li class=\"b_algo\"").dropFirst() {
        guard let hm = rx("<h2[^>]*>\\s*<a[^>]*href=\"([^\"]+)\"[^>]*>(.*?)</a>", b).first else { continue }
        let u = unwrapBing(decodeEntities(hm[1]))
        var sn = ""
        if let sm = rx("<p[^>]*>(.*?)</p>", b).first { sn = stripTags(sm[1]) }
        if u.hasPrefix("http") { out.append(SR(title: stripTags(hm[2]), url: u, snippet: sn)) }
    }
    return out
}
func searchMojeek(_ q: String) -> [SR] {
    let (html, _) = httpGet("https://www.mojeek.com/search?q=\(enc(q))")
    let t = rx("<a class=\"title\" href=\"([^\"]+)\"[^>]*>(.*?)</a>", html)
    let s = rx("<p class=\"s\">(.*?)</p>", html)
    var out = [SR]()
    for (i, m) in t.enumerated() {
        out.append(SR(title: stripTags(m[2]), url: decodeEntities(m[1]), snippet: i < s.count ? stripTags(s[i][1]) : ""))
    }
    return out
}
func webSearch(_ q: String, count: Int, readPages: Int, recency: String) -> String {
    var ddg = [SR](), bing = [SR](), moj = [SR]()
    let rc = ["day": "d", "week": "w", "month": "m", "year": "y"][recency] ?? ""
    let g = DispatchGroup()
    g.enter(); DispatchQueue.global().async { ddg = searchDDG(q, rc); g.leave() }
    g.enter(); DispatchQueue.global().async { bing = searchBing(q, recency); g.leave() }
    g.enter(); DispatchQueue.global().async { moj = searchMojeek(q); g.leave() }
    _ = g.wait(timeout: .now() + 10)
    var merged = [SR]()
    var seen = Set<String>()
    let lists = [ddg, bing, moj]
    var i = 0
    while merged.count < count && i < 20 {
        for l in lists where i < l.count {
            let r = l[i]
            let k = normKey(r.url)
            if !seen.contains(k) && merged.count < count { seen.insert(k); merged.append(r) }
        }
        i += 1
    }
    if merged.isEmpty { return "No results. Search engines may be unreachable – check the internet connection." }
    var pages = [Int: String]()
    let lock = NSLock()
    let pg = DispatchGroup()
    for (idx, r) in merged.prefix(readPages).enumerated() {
        pg.enter()
        DispatchQueue.global().async {
            let t = fetchText(r.url, limit: 3000)
            lock.lock(); pages[idx] = t; lock.unlock()
            pg.leave()
        }
    }
    _ = pg.wait(timeout: .now() + 9)
    var out = "WEB SEARCH: \(q)  (engines hit: ddg \(ddg.count), bing \(bing.count), mojeek \(moj.count))\n\n"
    for (idx, r) in merged.enumerated() {
        out += "[\(idx + 1)] \(r.title)\n    \(r.url)\n"
        if !r.snippet.isEmpty { out += "    \(r.snippet)\n" }
    }
    if !pages.isEmpty { out += "\nPAGE CONTENT\n" }
    for idx in pages.keys.sorted() {
        out += "\n--- [\(idx + 1)] \(merged[idx].url)\n\(pages[idx] ?? "")\n"
    }
    return clip(out, 10000)
}

// MARK: - eyes: screen, OCR, camera
func ocr(_ path: String) -> String {
    guard let img = NSImage(contentsOfFile: path),
          let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return "" }
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.usesLanguageCorrection = true
    let h = VNImageRequestHandler(cgImage: cg, options: [:])
    try? h.perform([req])
    let obs = (req.results as? [VNRecognizedTextObservation]) ?? []
    return obs.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
}
func captureScreen() -> (String, String)? {
    let path = NSTemporaryDirectory() + "orby_screen.jpg"
    try? FileManager.default.removeItem(atPath: path)
    runProc("/usr/sbin/screencapture", ["-x", "-m", "-t", "jpg", path], timeout: 10)
    guard FileManager.default.fileExists(atPath: path) else { return nil }
    runProc("/usr/bin/sips", ["-Z", "1400", path], timeout: 10)
    guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
    return (path, d.base64EncodedString())
}

final class CamGrabber: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    let q = DispatchQueue(label: "orby.cam")
    var latest: Data?
    var frames = 0
    var busy = false
    func grab(_ completion: @escaping (String?, String?) -> Void) {
        if busy { completion(nil, "Camera is busy"); return }
        busy = true
        AVCaptureDevice.requestAccess(for: .video) { granted in
            guard granted else {
                self.busy = false
                completion(nil, "Camera permission denied. Enable Orby in System Settings > Privacy & Security > Camera.")
                return
            }
            guard let dev = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: dev) else {
                self.busy = false
                completion(nil, "No camera found.")
                return
            }
            self.session.beginConfiguration()
            self.session.sessionPreset = .medium
            if self.session.canAddInput(input) { self.session.addInput(input) }
            let out = AVCaptureVideoDataOutput()
            out.setSampleBufferDelegate(self, queue: self.q)
            if self.session.canAddOutput(out) { self.session.addOutput(out) }
            self.session.commitConfiguration()
            self.latest = nil
            self.frames = 0
            self.session.startRunning()
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.6) {
                self.session.stopRunning()
                for i in self.session.inputs { self.session.removeInput(i) }
                for o in self.session.outputs { self.session.removeOutput(o) }
                self.busy = false
                if let d = self.latest { completion(d.base64EncodedString(), nil) } else { completion(nil, "No camera frame captured.") }
            }
        }
    }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        frames += 1
        if frames < 10 { return }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let rep = NSBitmapImageRep(ciImage: CIImage(cvPixelBuffer: pb))
        if let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.7]) { latest = jpg }
    }
}


// MARK: - what counts as a browser task
enum WebIntent {
    static func isWeb(_ text: String) -> Bool {
        let s = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if matches(s, "^(type|press|write|dictate|copy|paste)\\b") { return false }
        if matches(s, "\\b(safari|browser|web ?site|web ?page|webpage|tabs?|url|bookmarks?|address bar|link)\\b") { return true }
        if matches(s, "\\b[a-z0-9-]{2,}\\.(com|org|net|io|ai|dev|app|co|in|edu|gov|tv|me|so|xyz|ly|gg)\\b") { return true }
        let sites = "youtube|google|gmail|chatgpt|claude|gemini|perplexity|reddit|github|stack ?overflow|twitter|instagram|facebook|linkedin|netflix|amazon|flipkart|wikipedia|twitch|notion|pinterest|google maps|google drive|google docs"
        if matches(s, "\\b(" + sites + ")\\b") && matches(s, "^(open|go|visit|browse|search|find|look|play|watch|stream|show|pull|check|log|sign|click|scroll|fill|read|summari[sz]e|close|switch|get|pause|resume|skip|like|subscribe|add)") { return true }
        return false
    }
}
