#if os(macOS)
import SwiftUI
import WebKit

struct MacScrollingPreview: View {
    let message: Message
    @Binding var collapsed: Bool
    let scrollToTop: Bool
    let inspect: () -> Void
    @State private var height: CGFloat = 0
    @State private var offset: CGFloat = 0

    var body: some View {
        ZStack(alignment: .top) {
            if height > 0 {
                let reader = MacReaderScroll(height: height, offset: $offset, scrollToTop: scrollToTop)
                RenderedMail(html: message.html, reader: reader)
            }
            MacReaderSubject(message: message, inspect: inspect)
                .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { height = $0 }
                .offset(y: -offset)
                .accessibilityHidden(collapsed)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .clipped()
        .overlay(alignment: .top) { Divider() }
        .onChange(of: height > 0 && offset >= height - MacReaderSubject.bottomPadding) { _, hidden in collapsed = hidden }
    }
}

// macOS WKWebView has no public scroll view. Keep the subject in SwiftUI and
// reserve its measured height above the email in WebKit's own scrolling page.
// Only the visible part of that inset needs to send scroll updates to SwiftUI.
struct MacReaderScroll {
    let height: CGFloat
    @Binding var offset: CGFloat
    let scrollToTop: Bool

    @MainActor
    func install(in configuration: WKWebViewConfiguration, handler: WKScriptMessageHandler) {
        let controller = configuration.userContentController
        controller.add(handler, contentWorld: .defaultClient, name: "readerOffset")
        let script = """
        let previous = -1;
        let inset = 0;
        function report() {
            const value = Math.min(inset, Math.max(0, window.scrollY));
            if (value === previous) return;
            previous = value;
            window.webkit.messageHandlers.readerOffset.postMessage(value);
        }
        window.setReaderInset = height => {
            const root = document.documentElement;
            const wasHidden = inset > 0 && window.scrollY >= inset;
            const delta = height - inset;
            inset = height;
            root.style.setProperty("padding-top", height + "px", "important");
            root.style.setProperty("min-height", "calc(100vh + " + height + "px)", "important");
            root.style.setProperty("box-sizing", "border-box", "important");
            if (wasHidden && delta !== 0) window.scrollBy({top: delta, behavior: "instant"});
            report();
        };
        window.setReaderInset(\(Int(height)));
        window.addEventListener("scroll", report, {passive: true});
        """
        controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true, in: .defaultClient))
    }
}

extension RenderedMail.Coordinator: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let reader, message.frameInfo.isMainFrame, let number = message.body as? NSNumber else { return }
        let offset = min(reader.height, max(0, CGFloat(number.doubleValue)))
        if reader.offset != offset { reader.offset = offset }
    }

    // A window resize can finish before the new document has installed its script.
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        syncInset(in: webView)
    }

    private func syncInset(in webView: WKWebView) {
        guard let reader else { return }
        webView.callAsyncJavaScript("window.setReaderInset(height)", arguments: ["height": reader.height],
                                    in: nil, in: .defaultClient, completionHandler: nil)
    }

    func updateReader(_ newValue: MacReaderScroll, in webView: WKWebView, animated: Bool) {
        let previous = reader
        reader = newValue
        if previous?.height != newValue.height && !webView.isLoading { syncInset(in: webView) }
        if previous?.scrollToTop != newValue.scrollToTop {
            webView.callAsyncJavaScript("window.scrollTo({top: 0, behavior})",
                                        arguments: ["behavior": animated ? "smooth" : "instant"],
                                        in: nil, in: .defaultClient, completionHandler: nil)
        }
    }
}
#endif
