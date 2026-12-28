#if os(iOS)
import SwiftUI
import WebKit

struct RenderedMail: UIViewRepresentable {
    let html: String
    var styles: MailStyles?
    var subject: String?
    var collapsed: Binding<Bool>?
    var scrollToTop = false

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var current: String?
        var styles: MailStyles?
        var collapsed: Binding<Bool>?
        var scrollToTop = false

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard action.navigationType == .other, action.targetFrame?.isMainFrame == true,
                  action.request.url?.absoluteString == "about:blank" else { return .cancel }
            return .allow
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            if let current { webView.loadHTMLString(PreviewDocument.wrap(current, styles), baseURL: nil) }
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
        if let subject {
            let reader = ReaderWebView(frame: .zero, configuration: config)
            reader.installSubject(subject)
            context.coordinator.scrollToTop = scrollToTop
            reader.scrollView.delegate = context.coordinator
            webView = reader
        } else {
            webView = WKWebView(frame: .zero, configuration: config)
        }
        webView.navigationDelegate = context.coordinator
        webView.allowsLinkPreview = false
        return webView
    }

    private func load(_ webView: WKWebView, context: Context) {
        guard context.coordinator.current != html || context.coordinator.styles != styles else { return }
        context.coordinator.current = html
        context.coordinator.styles = styles
        webView.loadHTMLString(PreviewDocument.wrap(html, styles), baseURL: nil)
    }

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
}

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
