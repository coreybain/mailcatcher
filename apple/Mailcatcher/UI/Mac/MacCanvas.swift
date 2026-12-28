#if os(macOS)
import SwiftUI
import WebKit

/// How to draw an email. Everything is applied on top of the capture, which
/// never changes.
struct CanvasStyle: Equatable {
    var dark = false
    var images = true
    var zoom = 100
    var privacy = false
    /// Element path to CSS, for Preview Fix.
    var fixes: [String: [String: String]] = [:]
    var marks: [MailMark] = []
    /// Lets someone click, drag or select a part of the email.
    var pick = false
}

struct ContrastReading: Decodable, Equatable, Sendable {
    let ratio: Double
    let need: Double
    let size: Double
    let color: String
    let background: String
    let known: Bool
    let suggested: String
}

/// What doesn't fit, when an email is wider than its view.
enum CutOff: String, Sendable { case price, table, picture, button, part }

struct PickedPart: Decodable, Equatable, Sendable {
    struct Rect: Decodable, Equatable, Sendable { let x, y, width, height: Double }
    let kind: String
    var path: String?
    var selector: String?
    var text: String?
    var html: String?
    var styles: [String: String]?
    var within: [String]?
    let rect: Rect
}

/// Talks to the page behind a `MailCanvas`. Keep one per canvas.
@MainActor @Observable
final class CanvasController {
    /// The email's own height, for a canvas that doesn't scroll itself.
    fileprivate(set) var height: CGFloat = 0
    /// Set when content is wider than the view, to the width it needs.
    fileprivate(set) var needs: CGFloat?
    fileprivate(set) var cut: CutOff?
    /// Counts every finished redraw, so a measurement can follow it.
    fileprivate(set) var drawn = 0
    fileprivate(set) var picked: PickedPart?
    @ObservationIgnored fileprivate(set) weak var webView: WKWebView?

    /// Scrolls the element to the middle, in the page or the scroll view around it.
    func reveal(_ path: String) {
        guard let view = webView as? CanvasView, !view.scrolls else { return call("return mc.reveal(path)", ["path": path]) }
        Task {
            guard let rect = await rect(path), let scroll = view.enclosingScrollView, let page = scroll.documentView else { return }
            let zoom = view.shown, clip = scroll.contentView
            let target = view.convert(CGRect(x: rect.x * zoom, y: rect.y * zoom, width: rect.width * zoom, height: rect.height * zoom), to: page)
            let y = max(0, min(target.midY - clip.bounds.height / 2, page.bounds.height - clip.bounds.height))
            guard abs(y - clip.bounds.minY) > 6 else { return }
            await NSAnimationContext.runAnimationGroup { context in
                context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.32
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.65, 0, 0.35, 1)
                clip.animator().setBoundsOrigin(NSPoint(x: clip.bounds.minX, y: y))
            }
            scroll.reflectScrolledClipView(clip)
        }
    }
    /// Points on screen for each of the email's own pixels.
    var scale: CGFloat { (webView as? CanvasView)?.shown ?? 1 }
    func clearPick() { picked = nil; call("mc.clear()", [:]) }
    /// Moves the choice from the keyboard: up, down, before, after or choose.
    func step(_ how: String) { call("mc.step(how)", ["how": how]) }

    func measure(_ path: String) async -> ContrastReading? { await value("return JSON.stringify(mc.measure(path))", ["path": path]) }
    /// The reading without Preview Fix, in the appearance on screen.
    func original(_ path: String) async -> ContrastReading? { await value("return JSON.stringify(mc.original(path))", ["path": path]) }
    func rect(_ path: String) async -> PickedPart.Rect? { await value("return JSON.stringify(mc.rect(path))", ["path": path]) }

    /// A picture of part of the email as it looks now, in page coordinates.
    func picture(of rect: PickedPart.Rect, margin: Double = 24, scale: Double = 2) async -> Data? {
        struct Offset: Decodable { let x, y: Double }
        guard let webView, let offset: Offset = await value("return JSON.stringify(mc.scroll())", [:]) else { return nil }
        let zoom = (webView as? CanvasView)?.shown ?? 1
        let wanted = CGRect(x: (rect.x - offset.x - margin) * zoom, y: (rect.y - offset.y - margin) * zoom,
                            width: (rect.width + margin * 2) * zoom, height: (rect.height + margin * 2) * zoom)
        let area = wanted.intersection(webView.bounds)
        guard area.width > 4, area.height > 4 else { return nil }
        let config = WKSnapshotConfiguration()
        config.rect = area
        config.snapshotWidth = NSNumber(value: min(1600, area.width * scale))
        guard let image = try? await webView.takeSnapshot(configuration: config), let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
        return bitmap.representation(using: .png, properties: [:])
    }

    private func call(_ code: String, _ arguments: [String: Any]) {
        webView?.callAsyncJavaScript(code, arguments: arguments, in: nil, in: .defaultClient, completionHandler: nil)
    }

    private func value<T: Decodable>(_ code: String, _ arguments: [String: Any]) async -> T? {
        guard let webView, let text = try? await webView.callAsyncJavaScript(code, arguments: arguments, in: nil, contentWorld: .defaultClient) as? String else { return nil }
        return try? JSONDecoder().decode(T.self, from: Data(text.utf8))
    }
}

/// A web view that can sit still inside a scroll view, at a scale.
final class CanvasView: WKWebView {
    var scrolls = true
    var passive = false
    var layoutWidth: CGFloat? { didSet { if layoutWidth != oldValue { fit() } } }
    /// Points on screen for each of the email's own pixels.
    private(set) var shown: CGFloat = 1
    /// What the page needs to draw at that scale. Page zoom would do it too, but
    /// WebKit never draws text under 9 points then, which changes the layout.
    var layout: [String: Any] { ["layout": shown < 1 ? layoutWidth ?? 0 : 0, "scale": shown] }

    override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); fit() }
    override func scrollWheel(with event: NSEvent) { if scrolls { super.scrollWheel(with: event) } else { nextResponder?.scrollWheel(with: event) } }
    override func hitTest(_ point: NSPoint) -> NSView? { passive ? nil : super.hitTest(point) }

    private func fit() {
        guard bounds.width > 1 else { return }
        let scale = layoutWidth.map { min(1, bounds.width / $0) } ?? 1
        shown = scale > 0.999 ? 1 : scale
        callAsyncJavaScript("window.mc?.fit(next)", arguments: ["next": layout], in: nil, in: .defaultClient, completionHandler: nil)
    }
}

struct MailCanvas: NSViewRepresentable {
    let html: String
    var styles: MailStyles?
    var style = CanvasStyle()
    let controller: CanvasController
    /// The width to lay the email out at. A narrower view draws it smaller.
    var layout: CGFloat?
    /// Off when a scroll view around the canvas moves it. Give it `height`.
    var scrolls = true
    /// For a canvas drawn over another one, which keeps the pointer.
    var passive = false

    func makeCoordinator() -> Coordinator { Coordinator(controller) }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.preferences.inactiveSchedulingPolicy = .none
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.userContentController.add(context.coordinator, contentWorld: .defaultClient, name: "canvas")
        config.userContentController.addUserScript(WKUserScript(source: CanvasScript.source, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        let view = CanvasView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.allowsLinkPreview = false
        view.setValue(false, forKey: "drawsBackground")
        controller.webView = view
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.controller = controller
        controller.webView = view
        coordinator.style = style
        if let view = view as? CanvasView {
            view.layoutWidth = layout
            view.passive = passive
            if view.scrolls != scrolls { view.scrolls = scrolls; coordinator.applied = nil }
        }
        if coordinator.html != html || coordinator.styles != styles {
            if coordinator.html != nil, !scrolls { view.enclosingScrollView?.contentView.setBoundsOrigin(.zero) }
            coordinator.html = html
            coordinator.styles = styles
            coordinator.load(in: view)
        } else { coordinator.apply(to: view) }
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "canvas", contentWorld: .defaultClient)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var controller: CanvasController
        var html: String?
        var styles: MailStyles?
        var style = CanvasStyle()
        var applied: CanvasStyle?

        init(_ controller: CanvasController) { self.controller = controller }

        /// Stays invisible until the style is on, so Privacy Mode never shows
        /// a frame of the email and dark mode never flashes white.
        func load(in view: WKWebView) {
            applied = nil
            view.alphaValue = 0
            if let html { view.loadHTMLString(PreviewDocument.wrap(html, styles), baseURL: nil) }
        }

        func apply(to view: WKWebView) {
            guard !view.isLoading, applied != style else { return }
            applied = style
            let marks = style.marks.map { mark -> [String: Any] in
                ["path": mark.path, "label": style.privacy && !mark.safe && !mark.contrast ? "" : mark.label, "color": String(format: "#%06x", mark.color),
                 "place": mark.place == .inside ? "inside" : mark.place == .beside ? "beside" : mark.place == .pin ? "pin" : "above", "contrast": mark.contrast]
            }
            let next: [String: Any] = ["dark": style.dark, "images": style.images, "zoom": style.zoom, "privacy": style.privacy,
                                       "fixes": style.fixes, "marks": marks, "pick": style.pick, "still": (view as? CanvasView)?.scrolls == false].merging((view as? CanvasView)?.layout ?? [:]) { $1 }
            view.callAsyncJavaScript("mc.apply(next)", arguments: ["next": next], in: nil, in: .defaultClient) { [weak self, weak view] _ in
                guard let self, let view, !view.isLoading else { return }
                view.alphaValue = 1
                controller.drawn += 1
            }
            if !style.pick { controller.picked = nil }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { applied = nil; apply(to: webView) }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard action.navigationType == .other, action.targetFrame?.isMainFrame == true,
                  action.request.url?.absoluteString == "about:blank" else { return .cancel }
            return .allow
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            load(in: webView)
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any], let value = body["value"] as? [String: Any] else { return }
            switch body["kind"] as? String {
            case "size":
                let height = CGFloat((value["height"] as? NSNumber)?.doubleValue ?? 0), needs = CGFloat((value["needs"] as? NSNumber)?.doubleValue ?? 0)
                if controller.height != height { controller.height = height }
                if controller.needs != (needs > 0 ? needs : nil) { controller.needs = needs > 0 ? needs : nil }
                let cut = needs > 0 ? CutOff(rawValue: value["cut"] as? String ?? "") ?? .part : nil
                if controller.cut != cut { controller.cut = cut }
            case "picked":
                if let data = try? JSONSerialization.data(withJSONObject: value) { controller.picked = try? JSONDecoder().decode(PickedPart.self, from: data) }
            default: break
            }
        }
    }
}
#endif
