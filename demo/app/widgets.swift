import Compression
import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

// MARK: - Widget Model & Store

struct HTMLWidget: Identifiable, Codable, Hashable {
    var id: String
    var name: String
    var author: String?
    var folder: String
    var isBuiltin: Bool
    var enabled: Bool
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var addedAt: Date

    var layoutSummary: String {
        let px = Int((x * 100).rounded())
        let py = Int((y * 100).rounded())
        let pw = Int((width * 100).rounded())
        let ph = Int((height * 100).rounded())
        return "x \(px)% · y \(py)% · \(pw)% × \(ph)%"
    }
}

@MainActor
final class WidgetStore: ObservableObject {
    static let shared = WidgetStore()

    @Published private(set) var widgets: [HTMLWidget] = []

    private let widgetsDir: URL
    private let manifestURL: URL

    var enabledWidgets: [HTMLWidget] {
        widgets.filter { $0.enabled }
    }

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        widgetsDir = docs.appendingPathComponent("Widgets", isDirectory: true)
        manifestURL = widgetsDir.appendingPathComponent("widgets.json")
        try? FileManager.default.createDirectory(at: widgetsDir, withIntermediateDirectories: true)
        load()
        seedBuiltinsIfNeeded()
    }

    // MARK: File access

    func fileURL(for widget: HTMLWidget) -> URL {
        widgetsDir.appendingPathComponent(widget.folder, isDirectory: true)
            .appendingPathComponent("index.html")
    }

    func html(for widget: HTMLWidget) -> String? {
        try? String(contentsOf: fileURL(for: widget), encoding: .utf8)
    }

    // MARK: Persistence

    private func load() {
        guard let data = try? Data(contentsOf: manifestURL),
              let decoded = try? JSONDecoder().decode([HTMLWidget].self, from: data)
        else {
            widgets = []
            return
        }
        widgets = decoded
    }

    private func save() {
        if let data = try? JSONEncoder().encode(widgets) {
            try? data.write(to: manifestURL, options: .atomic)
        }
    }

    private func seedBuiltinsIfNeeded() {
        let templates: [(String, String, String, Double, Double, Double, Double)] = [
            ("builtin.clock", "Minimal Clock", WidgetTemplates.clock, 0.10, 0.075, 0.80, 0.22),
            ("builtin.analog", "Analog Clock", WidgetTemplates.analog, 0.31, 0.08, 0.38, 0.22),
            ("builtin.day", "Day Progress", WidgetTemplates.dayProgress, 0.12, 0.30, 0.76, 0.09),
        ]
        var changed = false
        for (id, name, html, x, y, w, h) in templates {
            let folder = id
            let dir = widgetsDir.appendingPathComponent(folder, isDirectory: true)
            let file = dir.appendingPathComponent("index.html")
            if !FileManager.default.fileExists(atPath: file.path) {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try? html.write(to: file, atomically: true, encoding: .utf8)
            }
            if !widgets.contains(where: { $0.id == id }) {
                widgets.append(HTMLWidget(
                    id: id, name: name, author: "Built-in", folder: folder,
                    isBuiltin: true, enabled: false, x: x, y: y,
                    width: w, height: h, addedAt: Date()
                ))
                changed = true
            }
        }
        if changed { save() }
    }

    // MARK: Mutations

    func updateWidget(id: String, _ mutate: (inout HTMLWidget) -> Void) {
        guard let index = widgets.firstIndex(where: { $0.id == id }) else { return }
        var updated = widgets
        mutate(&updated[index])
        widgets = updated
        save()
    }

    func setEnabled(_ id: String, _ enabled: Bool) {
        updateWidget(id: id) { $0.enabled = enabled }
    }

    func updateLayout(id: String, x: Double? = nil, y: Double? = nil,
                      width: Double? = nil, height: Double? = nil) {
        updateWidget(id: id) { widget in
            if let x { widget.x = min(max(x, 0), 0.95) }
            if let y { widget.y = min(max(y, 0), 0.95) }
            if let width { widget.width = min(max(width, 0.05), 1.0) }
            if let height { widget.height = min(max(height, 0.03), 1.0) }
        }
    }

    func delete(_ widget: HTMLWidget) {
        guard !widget.isBuiltin else { return }
        let dir = widgetsDir.appendingPathComponent(widget.folder, isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        widgets.removeAll { $0.id == widget.id }
        save()
    }

    func importHTMLFile(from sourceURL: URL) throws -> HTMLWidget {
        guard let data = try? Data(contentsOf: sourceURL),
              let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
        else {
            throw NSError(domain: "DriftWidgets", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Could not read the selected HTML file."
            ])
        }
        let inlined = HTMLInliner.inlineHTML(html, basePath: sourceURL.lastPathComponent, files: [:])
        let name = sourceURL.deletingPathExtension().lastPathComponent
        return try storeImportedWidget(html: inlined, name: name, author: nil)
    }

    func importZipFile(from sourceURL: URL) throws -> HTMLWidget {
        let data = try Data(contentsOf: sourceURL)
        let files = try MiniZip.unzip(data)
        let htmlPaths = files.keys.filter { $0.lowercased().hasSuffix(".html") || $0.lowercased().hasSuffix(".htm") }
        guard !htmlPaths.isEmpty else {
            throw NSError(domain: "DriftWidgets", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "This ZIP does not contain an HTML widget."
            ])
        }
        let mainPath = htmlPaths.sorted { lhs, rhs in
            let lIndex = lhs.lowercased().hasSuffix("index.html") ? 0 : 1
            let rIndex = rhs.lowercased().hasSuffix("index.html") ? 0 : 1
            if lIndex != rIndex { return lIndex < rIndex }
            let lDepth = lhs.split(separator: "/").count
            let rDepth = rhs.split(separator: "/").count
            if lDepth != rDepth { return lDepth < rDepth }
            return lhs.count < rhs.count
        }[0]
        guard let mainData = files[mainPath],
              let html = String(data: mainData, encoding: .utf8) ?? String(data: mainData, encoding: .isoLatin1)
        else {
            throw NSError(domain: "DriftWidgets", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "The widget HTML could not be decoded."
            ])
        }
        let inlined = HTMLInliner.inlineHTML(html, basePath: mainPath, files: files)
        var name = sourceURL.deletingPathExtension().lastPathComponent
        if name.isEmpty { name = "Imported Widget" }
        return try storeImportedWidget(html: inlined, name: name, author: "Imported")
    }

    private func storeImportedWidget(html: String, name: String, author: String?) throws -> HTMLWidget {
        let id = UUID().uuidString
        let folder = "widget-\(id.prefix(8))"
        let dir = widgetsDir.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try html.write(to: dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        let widget = HTMLWidget(
            id: id,
            name: String(name.prefix(60)),
            author: author,
            folder: folder,
            isBuiltin: false,
            enabled: true,
            x: 0.08, y: 0.08, width: 0.84, height: 0.26,
            addedAt: Date()
        )
        widgets.insert(widget, at: 0)
        save()
        return widget
    }

    // MARK: Combined overlay HTML (one WKWebView, all selected widgets as CSS-positioned iframes)

    func combinedHTML(for selected: [HTMLWidget]) -> String {
        var frames: [String] = []
        for widget in selected {
            guard let html = html(for: widget), !html.isEmpty else { continue }
            let escaped = html
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "\"", with: "&quot;")
            let left = widget.x * 100
            let top = widget.y * 100
            let width = widget.width * 100
            let height = widget.height * 100
            frames.append("""
            <iframe allowtransparency="true" style="position:absolute;left:\(left)%;top:\(top)%;width:\(width)%;height:\(height)%;border:0;background:transparent;overflow:hidden;pointer-events:none;" srcdoc="\(escaped)"></iframe>
            """)
        }
        guard !frames.isEmpty else { return "" }
        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no">
        <style>
        html,body{margin:0;padding:0;width:100%;height:100%;background:transparent!important;background-color:transparent!important;color-scheme:dark;overflow:hidden;-webkit-user-select:none;user-select:none;}
        iframe{border:0;background:transparent!important;background-color:transparent!important;}
        </style>
        </head>
        <body>
        \(frames.joined(separator: "\n"))
        </body>
        </html>
        """
    }
}

// MARK: - Built-in widget templates

private enum WidgetTemplates {
    static let clock = #"""
    <!doctype html>
    <html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <style>
    html,body{margin:0;height:100%;background:transparent;overflow:hidden;font-family:-apple-system,BlinkMacSystemFont,sans-serif;color:#fff;}
    .wrap{height:100%;display:flex;flex-direction:column;align-items:center;justify-content:center;text-shadow:0 2px 14px rgba(0,0,0,.42);}
    .time{font-size:min(20vw,84px);font-weight:600;letter-spacing:-2.5px;line-height:1;}
    .date{font-size:min(4vw,16px);font-weight:500;letter-spacing:.2px;opacity:.88;margin-top:7px;}
    </style></head>
    <body><div class="wrap"><div class="time" id="t"></div><div class="date" id="d"></div></div>
    <script>
    function tick(){var n=new Date();document.getElementById('t').textContent=n.toLocaleTimeString([], {hour:'2-digit',minute:'2-digit'});document.getElementById('d').textContent=n.toLocaleDateString([], {weekday:'long',month:'long',day:'numeric'});}
    tick();setInterval(tick,1000);
    </script></body></html>
    """#

    static let analog = #"""
    <!doctype html>
    <html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <style>
    html,body{margin:0;height:100%;background:transparent;overflow:hidden;display:flex;align-items:center;justify-content:center;}
    svg{width:100%;height:100%;filter:drop-shadow(0 3px 10px rgba(0,0,0,.4));}
    .face{fill:rgba(255,255,255,.10);stroke:rgba(255,255,255,.55);stroke-width:2;}
    .hand{stroke:#fff;stroke-linecap:round;}
    .tick{stroke:rgba(255,255,255,.55);stroke-width:1.5;}
    </style></head>
    <body>
    <svg viewBox="0 0 200 200">
      <circle class="face" cx="100" cy="100" r="88"/>
      <g id="ticks"></g>
      <line class="hand" id="h" x1="100" y1="100" x2="100" y2="56" stroke-width="7"/>
      <line class="hand" id="m" x1="100" y1="100" x2="100" y2="34" stroke-width="5"/>
      <line class="hand" id="s" x1="100" y1="108" x2="100" y2="28" stroke-width="2" stroke="#ff453a"/>
      <circle cx="100" cy="100" r="5" fill="#fff"/>
    </svg>
    <script>
    (function(){
      var g=document.getElementById('ticks');
      for(var i=0;i<12;i++){
        var a=i*Math.PI/6, r1=i%3===0?76:82, r2=88;
        var l=document.createElementNS('http://www.w3.org/2000/svg','line');
        l.setAttribute('class','tick');
        l.setAttribute('x1',100+Math.sin(a)*r1);l.setAttribute('y1',100-Math.cos(a)*r1);
        l.setAttribute('x2',100+Math.sin(a)*r2);l.setAttribute('y2',100-Math.cos(a)*r2);
        g.appendChild(l);
      }
      function tick(){
        var n=new Date(), ms=n.getMilliseconds();
        var sec=(n.getSeconds()+ms/1000)*6, min=(n.getMinutes()+n.getSeconds()/60)*6, hr=(n.getHours()%12+n.getMinutes()/60)*30;
        document.getElementById('s').setAttribute('transform','rotate('+sec+' 100 100)');
        document.getElementById('m').setAttribute('transform','rotate('+min+' 100 100)');
        document.getElementById('h').setAttribute('transform','rotate('+hr+' 100 100)');
        requestAnimationFrame(tick);
      }
      tick();
    })();
    </script></body></html>
    """#

    static let dayProgress = #"""
    <!doctype html>
    <html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <style>
    html,body{margin:0;height:100%;background:transparent;overflow:hidden;font-family:-apple-system,BlinkMacSystemFont,sans-serif;color:#fff;}
    .wrap{height:100%;display:flex;flex-direction:column;justify-content:center;padding:0 4px;box-sizing:border-box;text-shadow:0 1px 8px rgba(0,0,0,.45);}
    .row{display:flex;justify-content:space-between;font-size:min(3.2vw,13px);font-weight:600;opacity:.9;margin-bottom:7px;}
    .track{height:min(2.4vw,9px);border-radius:99px;background:rgba(255,255,255,.18);overflow:hidden;backdrop-filter:blur(12px);}
    .fill{height:100%;width:0%;border-radius:99px;background:linear-gradient(90deg,#5ac8fa,#ffffff);transition:width .6s ease;}
    </style></head>
    <body><div class="wrap"><div class="row"><span id="l">Day</span><span id="p">0%</span></div><div class="track"><div class="fill" id="f"></div></div></div>
    <script>
    function tick(){var n=new Date();var mins=n.getHours()*60+n.getMinutes();var pct=Math.max(0,Math.min(100,mins/1440*100));document.getElementById('f').style.width=pct+'%';document.getElementById('p').textContent=Math.round(pct)+'%';}
    tick();setInterval(tick,30000);
    </script></body></html>
    """#
}

// MARK: - Minimal ZIP reader (store/deflate)

private enum MiniZipError: Error {
    case invalidArchive
}

private enum MiniZip {
    private static func u16(_ b: [UInt8], _ o: Int) -> Int? {
        guard o >= 0, o + 2 <= b.count else { return nil }
        return Int(b[o]) | (Int(b[o + 1]) << 8)
    }

    private static func u32(_ b: [UInt8], _ o: Int) -> Int? {
        guard o >= 0, o + 4 <= b.count else { return nil }
        return Int(b[o]) | (Int(b[o + 1]) << 8) | (Int(b[o + 2]) << 16) | (Int(b[o + 3]) << 24)
    }

    static func unzip(_ data: Data) throws -> [String: Data] {
        let b = [UInt8](data)
        guard b.count >= 22 else { throw MiniZipError.invalidArchive }
        var eocd = -1
        let minPos = max(0, b.count - 22 - 65535)
        var i = b.count - 22
        while i >= minPos {
            if b[i] == 0x50, b[i + 1] == 0x4b, b[i + 2] == 0x05, b[i + 3] == 0x06 {
                eocd = i
                break
            }
            i -= 1
        }
        guard eocd >= 0,
              let entries = u16(b, eocd + 10),
              let cdOffset = u32(b, eocd + 16)
        else { throw MiniZipError.invalidArchive }

        var files: [String: Data] = [:]
        var p = cdOffset
        for _ in 0..<entries {
            guard p + 46 <= b.count,
                  b[p] == 0x50, b[p + 1] == 0x4b, b[p + 2] == 0x01, b[p + 3] == 0x02,
                  let method = u16(b, p + 10),
                  let compSize = u32(b, p + 20),
                  let uncompSize = u32(b, p + 24),
                  let nameLen = u16(b, p + 28),
                  let extraLen = u16(b, p + 30),
                  let commentLen = u16(b, p + 32),
                  let localOffset = u32(b, p + 42),
                  p + 46 + nameLen <= b.count
            else { throw MiniZipError.invalidArchive }
            let name = String(decoding: b[(p + 46)..<(p + 46 + nameLen)], as: UTF8.self)
            p += 46 + nameLen + extraLen + commentLen
            if name.hasSuffix("/") { continue }
            guard localOffset + 30 <= b.count,
                  b[localOffset] == 0x50, b[localOffset + 1] == 0x4b,
                  b[localOffset + 2] == 0x03, b[localOffset + 3] == 0x04,
                  let lName = u16(b, localOffset + 26),
                  let lExtra = u16(b, localOffset + 28)
            else { continue }
            let start = localOffset + 30 + lName + lExtra
            guard start >= 0, start + compSize <= b.count else { continue }
            let compressed = Data(b[start..<(start + compSize)])
            let output: Data?
            if method == 0 {
                output = compressed
            } else if method == 8 {
                output = inflateRaw(compressed, expected: uncompSize)
            } else {
                output = nil
            }
            if let output { files[name] = output }
        }
        return files
    }

    private static func inflateRaw(_ data: Data, expected: Int) -> Data? {
        if data.isEmpty { return Data() }
        let capacity = max(expected, 1)
        var out = [UInt8](repeating: 0, count: capacity)
        let decoded: Int = data.withUnsafeBytes { srcRaw in
            out.withUnsafeMutableBytes { dstRaw in
                guard let src = srcRaw.bindMemory(to: UInt8.self).baseAddress,
                      let dst = dstRaw.bindMemory(to: UInt8.self).baseAddress
                else { return 0 }
                return compression_decode_buffer(dst, capacity, src, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard decoded > 0 else { return expected == 0 ? Data() : nil }
        return Data(out.prefix(decoded))
    }
}

// MARK: - HTML asset inliner

private enum HTMLInliner {
    static func inlineHTML(_ html: String, basePath: String, files: [String: Data]) -> String {
        let baseDir = directory(of: basePath)
        var result = html

        // Inline local stylesheets first so their CSS url(...) assets can be resolved.
        result = replace(pattern: "(?is)<link\\b[^>]*>", in: result) { full, _ in
            guard let href = attribute("href", in: full) else { return full }
            let lower = full.lowercased()
            let hrefLower = href.lowercased()
            guard lower.contains("stylesheet") || hrefLower.hasSuffix(".css") else { return full }
            guard let data = lookup(href, baseDir: baseDir, files: files),
                  let css = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
            else { return full }
            let cssDir = directory(of: resolve(href, baseDir: baseDir))
            let inlined = inlineCSS(css, baseDir: cssDir, files: files)
            let media = attribute("media", in: full).map { " media=\"\($0)\"" } ?? ""
            return "<style\(media)>\(inlined)</style>"
        }

        result = replace(pattern: "(?is)<script\\b([^>]*?)\\bsrc\\s*=\\s*[\"']([^\"']+)[\"']([^>]*)>\\s*</script>", in: result) { full, groups in
            let src = groups.count > 1 ? groups[1] : ""
            guard let data = lookup(src, baseDir: baseDir, files: files),
                  let js = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
            else { return full }
            let before = groups.count > 0 ? groups[0] : ""
            let after = groups.count > 2 ? groups[2] : ""
            let type = attribute("type", in: "<script \(before) \(after)>").map { " type=\"\($0)\"" } ?? ""
            return "<script\(type)>\(js)</script>"
        }

        result = replace(pattern: "(?is)<img\\b[^>]*>", in: result) { full, _ in
            guard let src = attribute("src", in: full) else { return full }
            guard let data = lookup(src, baseDir: baseDir, files: files) else { return full }
            let uri = "data:\(mimeType(for: src));base64,\(data.base64EncodedString())"
            return replace(pattern: "(?i)\\bsrc\\s*=\\s*([\"']).*?\\1", in: full) { _, _ in
                "src=\"\(uri)\""
            }
        }

        return result
    }

    private static func inlineCSS(_ css: String, baseDir: String, files: [String: Data]) -> String {
        replace(pattern: "(?i)url\\(\\s*(['\"]?)([^'\"\\)]+)\\1\\s*\\)", in: css) { full, groups in
            let raw = groups.count > 1 ? groups[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let lower = raw.lowercased()
            if raw.isEmpty || lower.hasPrefix("data:") || lower.hasPrefix("http://") ||
                lower.hasPrefix("https://") || lower.hasPrefix("//") || lower.hasPrefix("#") {
                return full
            }
            guard let data = lookup(raw, baseDir: baseDir, files: files) else { return full }
            return "url(\"data:\(mimeType(for: raw));base64,\(data.base64EncodedString())\")"
        }
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        let pattern = "(?i)\\b\(name)\\s*=\\s*([\"'])(.*?)\\1"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: tag, range: NSRange(location: 0, length: (tag as NSString).length)),
              match.numberOfRanges > 2,
              let range = Range(match.range(at: 2), in: tag)
        else { return nil }
        return String(tag[range])
    }

    private static func replace(pattern: String, in text: String,
                                transform: (String, [String]) -> String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var result = text
        for match in matches.reversed() {
            let full = ns.substring(with: match.range)
            var groups: [String] = []
            if match.numberOfRanges > 1 {
                for idx in 1..<match.numberOfRanges {
                    let r = match.range(at: idx)
                    groups.append(r.location == NSNotFound ? "" : ns.substring(with: r))
                }
            }
            let replacement = transform(full, groups)
            if let swiftRange = Range(match.range, in: result) {
                result.replaceSubrange(swiftRange, with: replacement)
            }
        }
        return result
    }

    private static func directory(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    private static func resolve(_ raw: String, baseDir: String) -> String {
        var value = raw
        if let cut = value.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            value = String(value[..<cut])
        }
        value = value.removingPercentEncoding ?? value
        while value.hasPrefix("./") { value.removeFirst(2) }
        if value.hasPrefix("/") {
            value.removeFirst()
            return normalize(value)
        }
        let combined = baseDir.isEmpty ? value : baseDir + "/" + value
        return normalize(combined)
    }

    private static func normalize(_ path: String) -> String {
        var parts: [String] = []
        for part in path.split(separator: "/") {
            if part == "." { continue }
            if part == ".." {
                if !parts.isEmpty { parts.removeLast() }
            } else {
                parts.append(String(part))
            }
        }
        return parts.joined(separator: "/")
    }

    private static func lookup(_ raw: String, baseDir: String, files: [String: Data]) -> Data? {
        let path = resolve(raw, baseDir: baseDir)
        if let exact = files[path] { return exact }
        let lower = path.lowercased()
        return files.first { $0.key.lowercased() == lower }?.value
    }

    private static func mimeType(for path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "svg": return "image/svg+xml"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "css": return "text/css"
        case "js": return "application/javascript"
        case "json": return "application/json"
        case "mp4": return "video/mp4"
        case "webm": return "video/webm"
        default: return "application/octet-stream"
        }
    }
}

// MARK: - Preview WKWebView

struct WidgetPreviewWebView: UIViewRepresentable {
    let html: String

    final class Coordinator {
        var lastHTML = ""
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        let view = WKWebView(frame: .zero, configuration: config)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.scrollView.isScrollEnabled = false
        view.scrollView.bounces = false
        view.isUserInteractionEnabled = false
        if #available(iOS 15.0, *) {
            view.underPageBackgroundColor = .clear
        }
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        guard context.coordinator.lastHTML != html else { return }
        context.coordinator.lastHTML = html
        view.loadHTMLString(html, baseURL: nil)
    }
}

// MARK: - Applying wallpaper + widgets together

@MainActor
enum BackdropApplier {
    static func apply(wallpaper: LocalWallpaper,
                      includeWidgets: Bool,
                      hideDockPill: Bool = UserDefaults.standard.bool(forKey: "drift_hide_dock_pill"),
                      widgetsAboveIcons: Bool = UserDefaults.standard.bool(forKey: "drift_widgets_above_icons"),
                      onPhase: @escaping (DemoPhase) -> Void) {
        FrameCatalogueService.shared.clearMemoryCaches()
        var widgetPath = ""
        if includeWidgets {
            let html = WidgetStore.shared.combinedHTML(for: WidgetStore.shared.enabledWidgets)
            if !html.isEmpty {
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("drift-widget-overlay.html")
                if (try? html.write(to: url, atomically: true, encoding: .utf8)) != nil {
                    widgetPath = url.path
                }
            }
        }
        RemoteCallRunSetup(wallpaper.playbackURL.path, widgetPath, hideDockPill, widgetsAboveIcons) { phase in
            onPhase(phase)
        }
    }
}

// MARK: - Widgets Tab

private enum WidgetApplyPhase: Int {
    case idle = 0
    case kaslr = 1
    case exploit = 2
    case find = 3
    case remote = 4
    case done = 5
    case failed = 6
    case remote2 = 7
    case remote3 = 8
    case findBridge = 9
    case findAttach = 10
    case findVerify = 11
    case findSession = 12

    var isRunning: Bool {
        switch self {
        case .kaslr, .exploit, .find, .findBridge, .findAttach,
             .findVerify, .findSession, .remote, .remote2, .remote3:
            return true
        case .idle, .done, .failed: return false
        }
    }

    var statusText: String {
        switch self {
        case .idle: return ""
        case .kaslr: return "Defeating kASLR…"
        case .exploit: return "Running kernel exploit…"
        case .find: return "Locating SpringBoard…"
        case .findBridge: return "Preparing kernel bridge…"
        case .findAttach: return "Attaching to SpringBoard…"
        case .findVerify: return "Verifying SpringBoard access…"
        case .findSession: return "Opening fast transfer session…"
        case .remote: return "Transferring setup (1/3)…"
        case .remote2: return "Saving in SpringBoard (2/3)…"
        case .remote3: return "Installing overlay (3/3)…"
        case .done: return "Home Screen setup applied"
        case .failed: return "Failed — reboot and try again"
        }
    }
}

struct WidgetsTabView: View {
    @ObservedObject var store: WidgetStore
    @ObservedObject var library: WallpaperLibraryStore
    let onShowLogs: () -> Void

    @State private var editingWidget: HTMLWidget?
    @State private var showingFileImporter = false
    @State private var isImporting = false
    @State private var errorMessage: String?
    @State private var applyPhase: WidgetApplyPhase = .idle
    @AppStorage("drift_hide_dock_pill") private var hideDockPill = false
    @AppStorage("drift_widgets_above_icons") private var widgetsAboveIcons = false

    private var previewWallpaper: LocalWallpaper? {
        if let active = library.wallpapers.first(where: { $0.id == library.activeWallpaperID }) {
            return active
        }
        return library.wallpapers.first(where: { $0.source == .bundled }) ?? library.wallpapers.first
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    previewSection
                    optionsSection
                    if applyPhase == .failed {
                        failedSection
                    } else {
                        applyButtonSection
                    }
                    selectedSection
                    librarySection
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 30)
            }
            .background(Color(uiColor: .systemBackground))
            .navigationTitle("Widgets")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(action: onShowLogs) {
                        Image(systemName: "doc.text")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Logs")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button {
                            showingFileImporter = true
                        } label: {
                            Label("Import HTML or XenHTML ZIP", systemImage: "square.and.arrow.down")
                        }
                    } label: {
                        Image(systemName: "plus")
                            .fontWeight(.semibold)
                    }
                    .disabled(isImporting)
                }
            }
            .overlay {
                if isImporting {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Importing widget…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
            .sheet(isPresented: $showingFileImporter) {
                WidgetDocumentPicker(
                    onPick: { url in
                        showingFileImporter = false
                        importWidgetURL(url)
                    },
                    onCancel: {
                        showingFileImporter = false
                    }
                )
                .ignoresSafeArea()
            }
            .alert("Widget Error", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .sheet(item: $editingWidget) { widget in
                WidgetLayoutEditorSheet(store: store, widgetID: widget.id, wallpaper: previewWallpaper)
            }
            .onAppear {
                library.reload()
            }
        }
    }

    private var previewSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Live Preview")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let wallpaper = previewWallpaper {
                    Text(wallpaper.name)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            HStack {
                Spacer()
                ZStack {
                    Color.black
                    if applyPhase.isRunning {
                        VStack(spacing: 10) {
                            ProgressView()
                                .tint(.white)
                            Text(applyPhase.statusText)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.85))
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 12)
                        }
                    } else {
                        if let wallpaper = previewWallpaper {
                            LoopingVideoView(url: wallpaper.playbackURL, isPlaying: true)
                        }
                        if !store.enabledWidgets.isEmpty {
                            WidgetPreviewWebView(html: store.combinedHTML(for: store.enabledWidgets))
                        } else {
                            VStack(spacing: 8) {
                                Image(systemName: "square.on.square.dashed")
                                    .font(.title2)
                                Text("Enable a widget below")
                                    .font(.caption)
                            }
                            .foregroundStyle(.white.opacity(0.55))
                        }
                    }
                }
                .frame(width: 210, height: 374)
                .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8)
                )
                Spacer()
            }
        }
    }

    @ViewBuilder
    private var applyButtonSection: some View {
        if applyPhase.isRunning {
            HStack(spacing: 12) {
                ProgressView()
                Text(applyPhase.statusText)
                    .font(.subheadline.weight(.medium))
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        } else {
            Button {
                applyBackdrop()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill")
                    Text(applyButtonTitle)
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(previewWallpaper == nil ? Color.white.opacity(0.25) : Color.white, in: Capsule())
                .foregroundStyle(previewWallpaper == nil ? Color.white.opacity(0.6) : Color.black)
            }
            .disabled(previewWallpaper == nil)

            if applyPhase == .done {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(applyPhase.statusText)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
    }

    private var optionsSection: some View {
        VStack(spacing: 0) {
            Toggle(isOn: $hideDockPill) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Hide Dock Pill")
                        .font(.subheadline.weight(.medium))
                    Text("Hides the dock glass backdrop on Home Screen")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)

            Divider().padding(.leading, 14)

            Toggle(isOn: $widgetsAboveIcons) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Widgets Above Icons")
                        .font(.subheadline.weight(.medium))
                    Text(widgetsAboveIcons
                         ? "Renders widget overlay in front of app icons"
                         : "Renders between video wallpaper and app icons")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
        }
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var applyButtonTitle: String {
        let count = store.enabledWidgets.count
        if count == 0 {
            return hideDockPill ? "Apply Wallpaper (Hide Dock Pill)" : "Apply Home Screen Setup"
        }
        return "Apply Wallpaper + \(count) Widget\(count == 1 ? "" : "s")"
    }

    private var failedSection: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(applyPhase.statusText)
                    .font(.subheadline.weight(.medium))
                Spacer()
            }
            HStack(spacing: 10) {
                Button {
                    onShowLogs()
                } label: {
                    Text("View Log")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color(uiColor: .secondarySystemBackground), in: Capsule())
                }
                Button {
                    applyPhase = .idle
                } label: {
                    Text("Dismiss")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color.white, in: Capsule())
                        .foregroundStyle(.black)
                }
            }
        }
        .padding(14)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var selectedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Selected")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(store.enabledWidgets.count) active")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            if store.enabledWidgets.isEmpty {
                Text("No widgets enabled yet. Toggle widgets in the library below, then tap a widget to move or resize it.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(store.enabledWidgets.enumerated()), id: \.element.id) { index, widget in
                        widgetRow(widget)
                        if index < store.enabledWidgets.count - 1 {
                            Divider().padding(.leading, 52)
                        }
                    }
                }
                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
    }

    private var librarySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Widget Library")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(store.widgets.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            VStack(spacing: 0) {
                ForEach(Array(store.widgets.enumerated()), id: \.element.id) { index, widget in
                    widgetRow(widget)
                    if index < store.widgets.count - 1 {
                        Divider().padding(.leading, 52)
                    }
                }
            }
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            Text("Widgets run inside one transparent WKWebView overlay. Clocks, dates, Canvas/SVG/CSS/WebGL, and CORS-enabled web APIs work. Native XenInfo bridges (battery, music, badges, device sensors) are not available without code injection.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.top, 2)
        }
    }

    private func widgetRow(_ widget: HTMLWidget) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.accentColor.opacity(0.16))
                Image(systemName: widget.isBuiltin ? "clock" : "chevron.left.forwardslash.chevron.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 38, height: 38)

            VStack(alignment: .leading, spacing: 2) {
                Text(widget.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("\(widget.author ?? "Local") · \(widget.layoutSummary)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                editingWidget = widget
            }

            Spacer(minLength: 8)

            Toggle("", isOn: Binding(
                get: { store.widgets.first(where: { $0.id == widget.id })?.enabled ?? false },
                set: { store.setEnabled(widget.id, $0) }
            ))
            .labelsHidden()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .contextMenu {
            Button {
                editingWidget = widget
            } label: {
                Label("Edit Layout", systemImage: "slider.horizontal.3")
            }
            Button {
                store.setEnabled(widget.id, !widget.enabled)
            } label: {
                Label(widget.enabled ? "Disable" : "Enable", systemImage: widget.enabled ? "minus.circle" : "plus.circle")
            }
            if !widget.isBuiltin {
                Button(role: .destructive) {
                    store.delete(widget)
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
    }

    private func importWidgetURL(_ url: URL) {
        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            do {
                let scoped = url.startAccessingSecurityScopedResource()
                defer {
                    if scoped { url.stopAccessingSecurityScopedResource() }
                    let tmpPath = FileManager.default.temporaryDirectory.standardizedFileURL.path
                    if url.standardizedFileURL.path.hasPrefix(tmpPath) {
                        try? FileManager.default.removeItem(at: url)
                    }
                }
                let imported: HTMLWidget
                if url.pathExtension.lowercased() == "zip" {
                    imported = try store.importZipFile(from: url)
                } else {
                    imported = try store.importHTMLFile(from: url)
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
                editingWidget = imported
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func applyBackdrop() {
        guard !applyPhase.isRunning, let wallpaper = previewWallpaper else { return }
        applyPhase = .kaslr
        UIApplication.shared.isIdleTimerDisabled = true

        BackdropApplier.apply(
            wallpaper: wallpaper,
            includeWidgets: !store.enabledWidgets.isEmpty,
            hideDockPill: hideDockPill,
            widgetsAboveIcons: widgetsAboveIcons
        ) { newPhase in
            DispatchQueue.main.async {
                guard let mapped = WidgetApplyPhase(rawValue: Int(newPhase.rawValue)) else { return }
                applyPhase = mapped
                if mapped == .failed {
                    UIApplication.shared.isIdleTimerDisabled = false
                } else if mapped == .done {
                    library.activeWallpaperID = wallpaper.id
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                        UIApplication.shared.perform(NSSelectorFromString("suspend"))
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                            exit(0)
                        }
                    }
                }
            }
        }
    }
}

private struct WidgetDocumentPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let types: [UTType] = [.html, .zip, .data, .item]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        let onCancel: () -> Void

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first {
                onPick(url)
            } else {
                onCancel()
            }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}

// MARK: - Widget Layout Editor

private struct WidgetLayoutEditorSheet: View {
    @ObservedObject var store: WidgetStore
    let widgetID: String
    let wallpaper: LocalWallpaper?

    @Environment(\.dismiss) private var dismiss
    @State private var nameDraft = ""
    @State private var nameInitialized = false
    @State private var dragStartOrigin: CGPoint?

    private let previewWidth: CGFloat = 210
    private let previewHeight: CGFloat = 374

    private var widget: HTMLWidget? {
        store.widgets.first(where: { $0.id == widgetID })
    }

    private var previewHTML: String {
        guard let widget else { return "" }
        return store.combinedHTML(for: [widget])
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    ZStack {
                        Color.black
                        if let wallpaper {
                            LoopingVideoView(url: wallpaper.playbackURL, isPlaying: true)
                        }
                        if !previewHTML.isEmpty {
                            WidgetPreviewWebView(html: previewHTML)
                        }
                    }
                    .frame(width: previewWidth, height: previewHeight)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 2)
                            .onChanged { value in
                                guard let widget else { return }
                                if dragStartOrigin == nil {
                                    dragStartOrigin = CGPoint(x: widget.x, y: widget.y)
                                }
                                if let start = dragStartOrigin {
                                    let nx = start.x + Double(value.translation.width / previewWidth)
                                    let ny = start.y + Double(value.translation.height / previewHeight)
                                    store.updateLayout(id: widgetID, x: nx, y: ny)
                                }
                            }
                            .onEnded { _ in
                                dragStartOrigin = nil
                            }
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 26, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8)
                    )
                    Text("Drag preview to move widget")
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    if let widget {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                Text("Name")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                            TextField("Widget name", text: $nameDraft)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit {
                                    store.updateWidget(id: widgetID) { $0.name = String(nameDraft.prefix(60)) }
                                }

                            presetRow(widget)
                            layoutSlider("Horizontal", value: binding(widget, \.x), range: 0...0.95, format: "%")
                            layoutSlider("Vertical", value: binding(widget, \.y), range: 0...0.95, format: "%")
                            layoutSlider("Width", value: binding(widget, \.width), range: 0.05...1.0, format: "%")
                            layoutSlider("Height", value: binding(widget, \.height), range: 0.03...1.0, format: "%")
                        }
                        .padding(16)
                        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                }
                .padding(16)
            }
            .background(Color(uiColor: .systemBackground))
            .navigationTitle("Edit Widget")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    if let widget, !widget.isBuiltin {
                        Button(role: .destructive) {
                            store.delete(widget)
                            dismiss()
                        } label: {
                            Image(systemName: "trash")
                        }
                    }
                }
            }
            .onAppear {
                if !nameInitialized, let widget {
                    nameDraft = widget.name
                    nameInitialized = true
                }
            }
            .onChange(of: nameDraft) { newValue in
                let trimmed = String(newValue.prefix(60))
                store.updateWidget(id: widgetID) { if !trimmed.isEmpty { $0.name = trimmed } }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func binding(_ widget: HTMLWidget, _ keyPath: WritableKeyPath<HTMLWidget, Double>) -> Binding<Double> {
        Binding(
            get: { (store.widgets.first(where: { $0.id == widgetID }) ?? widget)[keyPath: keyPath] },
            set: { newValue in
                store.updateWidget(id: widgetID) { $0[keyPath: keyPath] = newValue }
            }
        )
    }

    private func layoutSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, format: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.caption.weight(.medium))
                Spacer()
                Text("\(Int((value.wrappedValue * 100).rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
                .tint(.white)
        }
    }

    private func presetRow(_ widget: HTMLWidget) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Presets")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    presetButton("Top", x: 0.10, y: 0.075, w: 0.80, h: 0.22)
                    presetButton("Upper", x: 0.20, y: 0.18, w: 0.60, h: 0.16)
                    presetButton("Center", x: 0.15, y: 0.38, w: 0.70, h: 0.24)
                    presetButton("Bottom", x: 0.12, y: 0.72, w: 0.76, h: 0.18)
                    presetButton("Full", x: 0.0, y: 0.0, w: 1.0, h: 1.0)
                }
            }
        }
    }

    private func presetButton(_ title: String, x: Double, y: Double, w: Double, h: Double) -> some View {
        Button(title) {
            store.updateLayout(id: widgetID, x: x, y: y, width: w, height: h)
        }
        .font(.caption.weight(.semibold))
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.white.opacity(0.12), in: Capsule())
        .foregroundStyle(.white)
    }
}
