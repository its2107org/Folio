import Foundation
import WebKit
import UniformTypeIdentifiers

/// Serves a book's files (folio-book://<id>/<path>) and Folio's own fonts (folio-app://fonts/<file>) to the reader.
final class BookSchemeHandler: NSObject, WKURLSchemeHandler {
    static let shared = BookSchemeHandler()
    private let queue = DispatchQueue(label: "folio.scheme", qos: .userInitiated, attributes: .concurrent)
    private var lenient: [String: Set<String>] = [:]
    private let lock = NSLock()
    /// Requests WebKit has called off (chapter changed, book closed). Answering one of those crashes the app,
    /// so they're remembered here and skipped. Only touched on the main thread.
    private var stopped = Set<ObjectIdentifier>()

    func setLenient(_ files: [String]?, for id: String) {
        lock.lock(); lenient[id] = Set((files ?? []).map { $0.lowercased() }); lock.unlock()
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        let id = ObjectIdentifier(task)
        stopped.remove(id)
        queue.async {
            let (data, mime) = self.load(url)
            DispatchQueue.main.async {
                if self.stopped.remove(id) != nil { return }
                guard let data else {
                    task.didFailWithError(URLError(.fileDoesNotExist))
                    return
                }
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                               headerFields: ["Content-Type": mime, "Content-Length": "\(data.count)",
                                                              "Access-Control-Allow-Origin": "*", "Cache-Control": "max-age=86400"])!
                task.didReceive(response)
                task.didReceive(data)
                task.didFinish()
            }
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        stopped.insert(ObjectIdentifier(task))
    }

    private func load(_ url: URL) -> (Data?, String) {
        let path = (url.path.removingPercentEncoding ?? url.path).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if url.scheme == "folio-app" {
            let name = (path as NSString).lastPathComponent
            let file = Bundle.main.url(forResource: name, withExtension: nil)
            return (file.flatMap { try? Data(contentsOf: $0) }, mime(for: name, lenient: false))
        }
        guard let id = url.host else { return (nil, "") }
        let base = Store.contentDir(id).standardizedFileURL
        let file = base.appendingPathComponent(path).standardizedFileURL
        guard file.path.hasPrefix(base.path) else { return (nil, "") }
        lock.lock(); let isLenient = lenient[id]?.contains(path.lowercased()) ?? false; lock.unlock()
        var data = try? Data(contentsOf: file, options: .mappedIfSafe)
        if data == nil {
            // Forgive letter-case differences in links.
            let dir = file.deletingLastPathComponent()
            if let match = (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?.first(where: { $0.lowercased() == file.lastPathComponent.lowercased() }) {
                data = try? Data(contentsOf: dir.appendingPathComponent(match))
            }
        }
        return (data, mime(for: path, lenient: isLenient))
    }

    private func mime(for path: String, lenient: Bool) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "xhtml", "xht", "xml": return lenient ? "text/html; charset=utf-8" : "application/xhtml+xml; charset=utf-8"
        case "html", "htm": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        default: return UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        }
    }
}

enum BookWeb {
    static let world = WKContentWorld.defaultClient

    static let script: String = {
        guard let url = Bundle.main.url(forResource: "folio-reader", withExtension: "js"),
              let s = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return s
    }()

    /// One shared setup, so every chapter view starts quickly.
    static func makeConfiguration(handler: WKScriptMessageHandler) -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(BookSchemeHandler.shared, forURLScheme: "folio-book")
        config.setURLSchemeHandler(BookSchemeHandler.shared, forURLScheme: "folio-app")
        config.defaultWebpagePreferences.allowsContentJavaScript = false // books can't run their own code
        config.preferences.isTextInteractionEnabled = true
        config.dataDetectorTypes = []
        config.suppressesIncrementalRendering = true
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.ignoresViewportScaleLimits = false
        let controller = WKUserContentController()
        controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: world))
        // The viewport must match the screen exactly for pages to line up.
        let viewport = """
        (function(){var m=document.querySelector('meta[name=viewport]');if(!m){m=document.createElement('meta');m.name='viewport';(document.head||document.documentElement).appendChild(m);}m.content='width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no, shrink-to-fit=no';})();
        """
        controller.addUserScript(WKUserScript(source: viewport, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world))
        controller.add(handler, contentWorld: world, name: "folio")
        config.userContentController = controller
        return config
    }

    static func url(bookID: String, href: String) -> URL? {
        let path = href.components(separatedBy: "#")[0]
        let encoded = path.split(separator: "/").map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#"))) ?? String($0) }.joined(separator: "/")
        return URL(string: "folio-book://\(bookID.lowercased())/\(encoded)")
    }
}

/// Weak wrapper so script handlers don't keep views alive.
final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    override init() { super.init() }
    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(c, didReceive: message)
    }
}
