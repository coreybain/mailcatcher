#if os(macOS)
import SwiftUI
import WebKit

/// Small pictures of emails. They are drawn one after another off screen,
/// without scripts or network, and only ever kept in memory.
@MainActor @Observable
final class FleetThumbnails {
    static let shared = FleetThumbnails()
    static let size = CGSize(width: 560, height: 640)
    private(set) var pictures: [String: NSImage] = [:]
    @ObservationIgnored private var order = [String]()
    @ObservationIgnored private var waiting: [(key: String, load: () async throws -> Message, scale: CGFloat, privacy: Bool)] = []
    @ObservationIgnored private var working = false
    @ObservationIgnored private var web: FleetThumbnailWeb?

    static func key(_ source: String, _ scale: CGFloat, _ privacy: Bool) -> String { "\(scale)\n\(privacy ? "hidden\n" : "")\(source)" }

    func request(_ source: String, scale: CGFloat, privacy: Bool, load: @escaping () async throws -> Message) {
        let key = Self.key(source, scale, privacy)
        guard pictures[key] == nil, !waiting.contains(where: { $0.key == key }) else { return }
        waiting.append((key, load, scale, privacy))
        if !working { working = true; Task { await work() } }
    }

    /// Forgets another fleet's mail.
    func clear() { pictures = [:]; order = []; waiting = [] }

    private func work() async {
        let web = web ?? FleetThumbnailWeb()
        self.web = web
        while !waiting.isEmpty {
            let job = waiting.removeFirst()
            guard let message = try? await job.load() else { continue }
            guard let picture = await web.draw(message, scale: job.scale, privacy: job.privacy) else { continue }
            pictures[job.key] = picture
            order.append(job.key)
            if order.count > 140 { pictures[order.removeFirst()] = nil }
        }
        working = false
        self.web = nil
    }
}

/// One small web view with the same limits as the reader's canvas.
@MainActor
private final class FleetThumbnailWeb: NSObject, WKNavigationDelegate {
    private let view: WKWebView
    private var done: CheckedContinuation<Bool, Never>?

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        view = WKWebView(frame: CGRect(origin: .zero, size: FleetThumbnails.size), configuration: config)
        super.init()
        view.navigationDelegate = self
    }

    func draw(_ message: Message, scale: CGFloat, privacy: Bool) async -> NSImage? {
        let text = message.text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        let html = message.html.isEmpty ? "<pre style=\"white-space:pre-wrap;font:14px/21px ui-monospace,Menlo;padding:22px 26px\">\(text)</pre>" : message.html
        let loaded = await withCheckedContinuation { next in
            done = next
            view.loadHTMLString(PreviewDocument.wrap(html, message.styles), baseURL: nil)
        }
        guard loaded else { return nil }
        if privacy {
            // Blocks where the words were. A picture that failed to hide them
            // is never shown.
            let hide = """
            const walk = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT), list = [];
            while (walk.nextNode()) if (walk.currentNode.data.trim()) list.push(walk.currentNode);
            for (const t of list) { const w = document.createElement("mc-w"); t.replaceWith(w); w.append(t); }
            const css = document.createElement("style");
            // In a layer, so no rule of the email's own can win.
            css.textContent = "@layer mc{mc-w{color:transparent!important;background:rgba(120,125,135,.42)!important;border-radius:3px} img{filter:grayscale(1) brightness(.4) contrast(.05) brightness(1.7)!important}}";
            document.head.append(css); return true;
            """
            guard (try? await view.callAsyncJavaScript(hide, contentWorld: .defaultClient)) as? Bool == true else { return nil }
        }
        let config = WKSnapshotConfiguration()
        config.afterScreenUpdates = true
        guard let page = try? await view.takeSnapshot(configuration: config) else { return nil }
        return Self.shrink(page, to: CGSize(width: FleetThumbnails.size.width * scale, height: FleetThumbnails.size.height * scale))
    }

    /// Made once at its final size, so a page of cards has nothing to resize.
    private static func shrink(_ page: NSImage, to size: CGSize) -> NSImage? {
        let pixels = max(2, NSScreen.main?.backingScaleFactor ?? 2)
        guard let source = page.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let context = CGContext(data: nil, width: Int(size.width * pixels), height: Int(size.height * pixels), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
        return context.makeImage().map { NSImage(cgImage: $0, size: size) }
    }

    private func finish(_ loaded: Bool) { done?.resume(returning: loaded); done = nil }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(true) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(false) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(false) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(false) }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        action.navigationType == .other && action.targetFrame?.isMainFrame == true && action.request.url?.absoluteString == "about:blank" ? .allow : .cancel
    }
}
#endif
