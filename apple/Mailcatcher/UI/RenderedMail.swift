import SwiftUI
import WebKit

#if os(macOS)
typealias NativeWebView = NSViewRepresentable
#else
typealias NativeWebView = UIViewRepresentable
#endif

struct RenderedMail: NativeWebView {
    let html: String
    #if os(iOS)
    var subject: String?
    var collapsed: Binding<Bool>?
    var scrollToTop = false
    #else
    var reader: MacReaderScroll?
    #endif

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var current: String?
        #if os(iOS)
        var collapsed: Binding<Bool>?
        var scrollToTop = false
        #else
        var reader: MacReaderScroll?
        #endif

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard action.navigationType == .other, action.targetFrame?.isMainFrame == true,
                  action.request.url?.absoluteString == "about:blank" else { return .cancel }
            return .allow
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            if let current { webView.loadHTMLString(PreviewDocument.wrap(current), baseURL: nil) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    private func makeView(_ context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        let webView: WKWebView
        #if os(iOS)
        if let subject {
            let reader = ReaderWebView(frame: .zero, configuration: config)
            reader.installSubject(subject)
            context.coordinator.scrollToTop = scrollToTop
            reader.scrollView.delegate = context.coordinator
            webView = reader
        } else {
            webView = WKWebView(frame: .zero, configuration: config)
        }
        #else
        context.coordinator.reader = reader
        // Keep the single open reader drawn during popovers and split-view
        // resizes, even if the Mac window is in the background.
        if reader != nil { config.preferences.inactiveSchedulingPolicy = .none }
        reader?.install(in: config, handler: context.coordinator)
        webView = WKWebView(frame: .zero, configuration: config)
        #endif
        webView.navigationDelegate = context.coordinator
        webView.allowsLinkPreview = false
        return webView
    }

    private func load(_ webView: WKWebView, context: Context) {
        guard context.coordinator.current != html else { return }
        context.coordinator.current = html
        webView.loadHTMLString(PreviewDocument.wrap(html), baseURL: nil)
    }

    #if os(macOS)
    func makeNSView(context: Context) -> WKWebView { makeView(context) }
    func updateNSView(_ view: WKWebView, context: Context) {
        if let reader {
            context.coordinator.updateReader(reader, in: view, animated: !context.environment.accessibilityReduceMotion)
        }
        load(view, context: context)
    }
    #else
    func makeUIView(context: Context) -> WKWebView { makeView(context) }
    func updateUIView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.collapsed = collapsed
        load(view, context: context)
        if coordinator.scrollToTop != scrollToTop {
            coordinator.scrollToTop = scrollToTop
            (view as? ReaderWebView)?.revealSubject(animated: !context.environment.accessibilityReduceMotion)
        }
    }
    #endif
}

#if os(iOS)
extension RenderedMail.Coordinator: UIScrollViewDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        (webView as? ReaderWebView)?.revealSubject(animated: false)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard let collapsed, scrollView.contentInset.top > 0 else { return }
        let hidden = scrollView.contentOffset.y >= -ReaderSubject.bottomPadding
        if collapsed.wrappedValue != hidden { collapsed.wrappedValue = hidden }
    }
}

// Put the native subject in WebKit's scroll view so zooming and long emails
// still use WebKit's viewport. No script or message markup controls the header.
final class ReaderWebView: WKWebView {
    private var header: UIView?
    private var measuredWidth: CGFloat = 0

    func installSubject(_ title: String) {
        let content = UIHostingConfiguration {
            ReaderSubject(title: title)
        }.margins(.all, 0).makeContentView()
        header = content
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.addSubview(content)
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: ReaderWebView, _) in
            view.measuredWidth = 0
            view.setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let header, bounds.width > 0, measuredWidth != bounds.width else { return }
        measuredWidth = bounds.width
        let height = ceil(header.systemLayoutSizeFitting(
            CGSize(width: bounds.width, height: 0),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
        ).height)
        let atTop = scrollView.contentOffset.y <= -scrollView.contentInset.top + 1
        header.frame = CGRect(x: 0, y: -height, width: bounds.width, height: height)
        scrollView.contentInset.top = height
        if atTop { revealSubject(animated: false) }
    }

    func revealSubject(animated: Bool) {
        scrollView.setContentOffset(CGPoint(x: 0, y: -scrollView.contentInset.top), animated: animated)
    }
}
#endif
