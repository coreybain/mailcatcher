#if os(iOS)
import SwiftUI
import Testing
import WebKit
@testable import MailcatcherCore

@MainActor
@Suite(.serialized)
struct ReaderTests {
    private let subject = "First capture from ubuntu-laptop1"

    @Test(arguments: [MessageFormat.preview, .text, .source])
    func shortTextCanCollapse(format: MessageFormat) async throws {
        var collapsed = false
        let message = try sample("reader", [])
        let reader = ScrollingMessage(message: message, format: format,
                                      collapsed: Binding(get: { collapsed }, set: { collapsed = $0 }),
                                      scrollToTop: false)
        let host = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 650))
        host.rootViewController = UIHostingController(rootView: reader)
        host.isHidden = false
        defer { host.isHidden = true }
        host.setNeedsLayout()
        host.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        let scroll = try #require(descendant(UIScrollView.self, in: host))
        let top = -scroll.adjustedContentInset.top
        let bottom = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
        #expect(bottom - top > 44)
        #expect(!collapsed)
        scroll.contentOffset.y = bottom
        host.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        #expect(collapsed)
        // SwiftPM runs without an app display link. Exercise manual scrolling in both directions.
        scroll.contentOffset.y = top
        host.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        #expect(!collapsed)
    }

    private func descendant<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
        if let result = view as? T { return result }
        for child in view.subviews {
            if let result = descendant(type, in: child) { return result }
        }
        return nil
    }

    @Test(arguments: [false, true])
    func htmlStartsBelowNavigationBar(compact: Bool) async throws {
        let message = try sample("header", ["setup", "smtp"], subject: subject)
        let reader = NavigationStack {
            VStack(spacing: 0) {
                RenderedMail(html: "<p>Welcome</p>", subject: subject)
                Divider()
                Color.clear.frame(height: 54)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    ReaderToolbarTitle(message: message, collapsed: compact, showDetails: {}, returnToTop: {})
                }
            }
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 650))
        window.rootViewController = UIHostingController(rootView: reader)
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(350))
        let bar = try #require(descendant(UINavigationBar.self, in: window))
        let web = try #require(descendant(ReaderWebView.self, in: window))
        // The translucent navigation background extends below the actual toolbar.
        let title = try #require(bar.topItem?.titleView)
        let bottom = title.convert(title.bounds, to: window).maxY
        let top = web.convert(web.bounds, to: window).minY
        #expect(title.bounds.height >= 44)
        #expect(top >= bottom - 1)
        #expect(top <= bottom + 12)
        #expect(web.scrollView.contentOffset.y == -web.scrollView.contentInset.top)
    }

    @Test(arguments: ["<p>Short email</p>", "<div style='height:2200px'>Long email</div>"])
    func htmlSubjectScrollsWithDocument(html: String) async throws {
        var collapsed = false
        let coordinator = RenderedMail.Coordinator()
        coordinator.collapsed = Binding(get: { collapsed }, set: { collapsed = $0 })
        let view = ReaderWebView(frame: CGRect(x: 0, y: 0, width: 430, height: 650),
                                 configuration: WKWebViewConfiguration())
        view.installSubject(subject)
        let scroll = view.scrollView
        scroll.delegate = coordinator
        view.navigationDelegate = coordinator
        view.layoutIfNeeded()
        view.loadHTMLString(PreviewDocument.wrap(html), baseURL: nil)
        let minimumHeight = html.contains("Long") ? 2200 : view.bounds.height
        for _ in 0..<100 {
            if !view.isLoading && scroll.contentSize.height >= minimumHeight { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(!view.isLoading)
        let height = scroll.contentInset.top
        #expect((75...125).contains(height))
        #expect(scroll.contentOffset.y == -height)
        #expect(!collapsed)
        #expect(scroll.contentSize.height >= minimumHeight)
        #expect(scroll.subviews.contains { $0.frame.minY == -height && $0.frame.height == height })
        scroll.contentOffset.y = -height / 2
        #expect(!collapsed)
        scroll.contentOffset.y = 0
        #expect(collapsed)
        view.revealSubject(animated: false)
        #expect(!collapsed)
        #expect(scroll.contentOffset.y == -height)
        view.frame.size.width = 320
        view.setNeedsLayout()
        view.layoutIfNeeded()
        #expect(scroll.contentInset.top >= height)
        #expect(scroll.contentOffset.y == -scroll.contentInset.top)
    }
}
#endif
