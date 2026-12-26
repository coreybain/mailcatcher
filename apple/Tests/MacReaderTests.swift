#if os(macOS)
import SwiftUI
import Testing
import WebKit
@testable import MailcatcherCore

@MainActor
@Suite(.serialized)
struct MacReaderTests {
    private func host<Content: View>(_ view: Content) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 672, height: 520),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: view)
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    private func descendant<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
        if let result = view as? T { return result }
        for child in view?.subviews ?? [] {
            if let result = descendant(type, in: child) { return result }
        }
        return nil
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        try #require(condition())
    }

    @Test(arguments: [MessageFormat.preview, .text, .source])
    func shortTextScrollsWithSubject(_ format: MessageFormat) async throws {
        let message = try sample("mac-reader", [])
        var collapsed = false
        let state = Binding(get: { collapsed }, set: { collapsed = $0 })
        let window = host(ScrollingMessage(message: message, format: format, collapsed: state,
                                          scrollToTop: false, inspect: {}))
        defer { window.contentView = nil }
        let scroll = try #require(descendant(NSScrollView.self, in: window.contentView))
        try await waitFor { (scroll.documentView?.frame.height ?? 0) > scroll.bounds.height + 40 }
        let height = try #require(scroll.documentView?.frame.height)
        #expect((50...56).contains(height - scroll.contentSize.height))
        #expect(!collapsed)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: height - scroll.contentSize.height))
        try await waitFor { collapsed }
        scroll.contentView.scroll(to: .zero)
        try await waitFor { !collapsed }
    }

    @Test(arguments: [false, true])
    func htmlInsetTracksNativeSubjectAndReturnToTop(long: Bool) async throws {
        let html = long ? "<div style='height:2200px'>A long email</div>" : "<div>A short email</div>"
        let subject = long ? "Hello Alex, here are the arrival instructions and the complete itinerary for your upcoming stay at Lake Cabin" : "Your cabin is booked"
        let message = try sample("mac-preview", [], subject: subject, html: html)
        var collapsed = false
        let state = Binding(get: { collapsed }, set: { collapsed = $0 })
        func preview(returnToTop: Bool) -> MacScrollingPreview {
            MacScrollingPreview(message: message, collapsed: state, scrollToTop: returnToTop, inspect: {})
        }
        let window = host(preview(returnToTop: false))
        defer { window.contentView = nil }
        let host = try #require(window.contentView as? NSHostingView<MacScrollingPreview>)
        try await waitFor { descendant(WKWebView.self, in: host)?.isLoading == false }
        let web = try #require(descendant(WKWebView.self, in: host))
        #expect(!web.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        #expect(!web.configuration.websiteDataStore.isPersistent)
        let coordinator = try #require(web.navigationDelegate as? RenderedMail.Coordinator)
        let height = try #require(coordinator.reader?.height)
        if long { #expect(height > 80) } else { #expect((50...56).contains(height)) }
        let top = try await web.evaluateJavaScript("document.body.getBoundingClientRect().top")
        #expect((top as? NSNumber)?.doubleValue == Double(height))
        #expect(!collapsed)
        _ = try await web.evaluateJavaScript("window.scrollTo(0, 600)")
        try await waitFor { collapsed }
        window.setContentSize(NSSize(width: 340, height: 520))
        host.layoutSubtreeIfNeeded()
        try await waitFor { web.bounds.width == 340 }
        #expect(collapsed)
        host.rootView = preview(returnToTop: true)
        try await waitFor { !collapsed && coordinator.reader?.offset == 0 }
        let resized = try await web.evaluateJavaScript("document.body.getBoundingClientRect().top")
        #expect((resized as? NSNumber)?.doubleValue == Double(coordinator.reader?.height ?? 0))
    }
}
#endif
