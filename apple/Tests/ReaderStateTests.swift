#if os(macOS)
import SwiftUI
import Testing
import WebKit
@testable import MailcatcherCore

private func mail(_ id: String, _ changes: [String: Any] = [:]) throws -> Message {
    var fields: [String: Any] = [
        "id": id, "project": "QuoteCloud", "workstation": "BB Studio", "run": "", "experiment": "", "template": "quote-ready", "tags": [String](),
        "capturedAt": "2026-12-28T10:34:18.204Z", "subject": "Your quote", "from": "Quotes <quotes@quote.cloud>", "to": "Priya <priya@northside.test>",
        "mailFrom": "", "replyTo": "", "headers": NSNull(), "source": "", "html": "", "text": "", "links": [String](), "images": 0,
        "smtpMillis": 1, "size": 1, "attachments": NSNull(), "findings": [[String: Any]]()
    ]
    fields.merge(changes) { $1 }
    return try Client.decoder().decode(Message.self, from: JSONSerialization.data(withJSONObject: fields))
}

/// A canvas in a window of its own, driven the way the reader drives it.
@MainActor
private final class Page {
    let controller = CanvasController()
    private let window: NSWindow
    private let host: NSHostingView<AnyView>
    private let html: String
    private let styles: MailStyles?
    private let width: CGFloat
    private let layout: CGFloat?
    private let still: Bool

    init(_ html: String, styles: MailStyles? = nil, width: CGFloat = 600, layout: CGFloat? = nil, still: Bool = false, style: CanvasStyle = CanvasStyle()) async throws {
        _ = NSApplication.shared
        self.html = html; self.styles = styles; self.width = width; self.layout = layout; self.still = still
        host = NSHostingView(rootView: AnyView(EmptyView()))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        try await show(style)
    }

    func show(_ style: CanvasStyle) async throws {
        let drawn = controller.drawn
        host.rootView = AnyView(Holder(html: html, styles: styles, style: style, controller: controller, layout: layout, still: still).frame(width: width))
        host.layoutSubtreeIfNeeded()
        for _ in 0..<200 where controller.drawn == drawn { try await Task.sleep(for: .milliseconds(20)) }
        try #require(controller.drawn > drawn)
        // The size arrives as its own message.
        try await Task.sleep(for: .milliseconds(60))
    }

    func text(_ code: String, _ arguments: [String: Any] = [:]) async throws -> String {
        let view = try #require(controller.webView)
        return try await view.callAsyncJavaScript(code, arguments: arguments, in: nil, contentWorld: .defaultClient) as? String ?? ""
    }
    func css(_ selector: String, _ property: String) async throws -> String {
        try await text("return getComputedStyle(document.querySelector(s)).getPropertyValue(p)", ["s": selector, "p": property])
    }

    private struct Holder: View {
        let html: String, styles: MailStyles?, style: CanvasStyle
        let controller: CanvasController
        let layout: CGFloat?, still: Bool
        var body: some View {
            MailCanvas(html: html, styles: styles, style: style, controller: controller, layout: layout, scrolls: !still).frame(height: still ? max(1, controller.height) : 500)
        }
    }
}

@MainActor
@Suite(.serialized)
struct CanvasTests {
    // Written by internal/capture from awkward markup: missing end tags, crossed
    // formatting, content pushed out of a table and links inside links.
    private static let paths = ##"[{"html": "<table><tr><td>One<td>Two<tr><td colspan=\"2\"><p>Three<p>Four</table>", "paths": {"0": "table:One Two Three Four", "0.0": "tbody:One Two Three Four", "0.0.0": "tr:One Two", "0.0.0.0": "td:One", "0.0.0.1": "td:Two", "0.0.1": "tr:Three Four", "0.0.1.0": "td:Three Four", "0.0.1.0.0": "p:Three", "0.0.1.0.1": "p:Four"}}, {"html": "<p>Open <b>bold <i>both</b> italic</i> plain</p><div>After<br>break</div>", "paths": {"0": "p:Open bold both italic plain", "0.0": "b:bold both", "0.0.0": "i:both", "0.1": "i:italic", "1": "div:After break", "1.0": "br:"}}, {"html": "<table><tr><td>Cell</td></tr><div>Fostered</div></table><p>End</p>", "paths": {"0": "div:Fostered", "1": "table:Cell", "1.0": "tbody:Cell", "1.0.0": "tr:Cell", "1.0.0.0": "td:Cell", "2": "p:End"}}, {"html": "<ul><li>First<li>Second <a>link <a>other</a></ul>", "paths": {"0": "ul:First Second link other", "0.0": "li:First", "0.1": "li:Second link other", "0.1.0": "a:link", "0.1.1": "a:other"}}, {"html": "<center><p title=\"Tip\">Shown<img alt=\"A\"></p></center><h1>Head</h1>", "paths": {"0": "center:Shown", "0.0": "p:Shown", "0.0.0": "img:", "1": "h1:Head"}}, {"html": "<table><thead><tr><th>H</th></tr></thead><tbody><tr><td><table><tr><td>Deep</td></tr></table></td></tr></tbody></table>", "paths": {"0": "table:H Deep", "0.0": "thead:H", "0.0.0": "tr:H", "0.0.0.0": "th:H", "0.1": "tbody:Deep", "0.1.0": "tr:Deep", "0.1.0.0": "td:Deep", "0.1.0.0.0": "table:Deep", "0.1.0.0.0.0": "tbody:Deep", "0.1.0.0.0.0.0": "tr:Deep", "0.1.0.0.0.0.0.0": "td:Deep"}}]"##

    @Test func pathsPointAtTheSameElementsAsTheService() async throws {
        struct Sample: Decodable { let html: String; let paths: [String: String] }
        for sample in try JSONDecoder().decode([Sample].self, from: Data(Self.paths.utf8)) {
            // Privacy Mode and Images Off add elements. They must not move a path.
            for style in [CanvasStyle(), CanvasStyle(images: false, privacy: true)] {
                let page = try await Page(sample.html, style: style)
                for (path, expected) in sample.paths {
                    let found = try await page.text("""
                    const e = mc.element(path); if (!e) return "missing";
                    const c = e.cloneNode(true); c.querySelectorAll("mc-alt").forEach(x => x.remove()); c.querySelectorAll("br,p,div,td,th,li,tr").forEach(x => x.after(" "));
                    return e.tagName.toLowerCase() + ":" + c.textContent.replace(/\\s+/g, " ").trim();
                    """, ["path": path])
                    #expect(found.replacingOccurrences(of: " ", with: "") == expected.replacingOccurrences(of: " ", with: ""), "\(path) in \(sample.html)")
                }
            }
        }
    }

    @Test func contrastIsMeasuredFromTheScreen() async throws {
        let page = try await Page("<div style='background-color:#ffffff'><p style='color:#a9a9ae;font-size:11px'>Footer</p><h1 style='color:#949494;font-size:25px'>Title</h1></div>")
        let footer = try #require(await page.controller.measure("0.0")), title = try #require(await page.controller.measure("0.1"))
        #expect(footer.color == "#a9a9ae" && footer.background == "#ffffff" && footer.known)
        #expect(footer.need == 4.5 && title.need == 3)
        #expect(abs(footer.ratio - (Contrast.ratio("#a9a9ae", "#ffffff") ?? 0)) < 0.01)
        #expect((Contrast.ratio(footer.suggested, "#ffffff") ?? 0) >= 4.5)
        try await page.show(CanvasStyle(dark: true))
        let night = try #require(await page.controller.measure("0.0"))
        #expect(night.background == "#18191c" && night.color != footer.color)
        #expect((Contrast.ratio(night.suggested, night.background) ?? 0) >= 4.5)
    }

    @Test func privacyHidesEveryWordAndPutsItBack() async throws {
        let html = "<p title='Secret tip'>Hello <b>Priya</b></p><a style='background-color:#d9560a;color:#ffffff'>Pay now</a><img alt='Her photo' width='200' height='100'>"
        let page = try await Page(html)
        let before = try await page.text("return document.body.innerHTML")
        try await page.show(CanvasStyle(images: false, privacy: true))
        // Every word, alt text included, sits inside something transparent.
        let bare = try await page.text("""
        const walk = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT), out = [];
        while (walk.nextNode()) if (walk.currentNode.data.trim() && getComputedStyle(walk.currentNode.parentElement).color !== "rgba(0, 0, 0, 0)") out.push(walk.currentNode.data);
        return out.join("|") + (document.querySelector("[title]") ? "tooltip" : "");
        """)
        #expect(bare.isEmpty)
        #expect(try await page.css("a", "background-color") == "rgb(217, 86, 10)")
        try await page.show(CanvasStyle())
        #expect(try await page.text("return document.body.innerHTML") == before)
    }

    @Test func darkModeKeepsPicturesAndButtons() async throws {
        let html = "<div style='background-color:#ffffff;border-top:1px solid #e4e7ec'><img alt='' style='background-color:#ffffff' width='40' height='40'><p style='color:#17202e'>Text</p><a style='background-color:#d9560a;color:#ffffff'>Go</a></div>"
        let page = try await Page(html)
        try await page.show(CanvasStyle(dark: true))
        // The colours fade in. This window is never in front, so it also checks
        // that they arrive when WebKit isn't animating.
        try await Task.sleep(for: .milliseconds(500))
        let panel = try await page.css("div", "background-color")
        #expect(panel == "rgb(24, 25, 28)")
        #expect(try await page.css("img", "background-color") == "rgb(255, 255, 255)")
        #expect(try await page.css("img", "filter") == "none")
        #expect(try await page.css("a", "background-color") == "rgb(217, 86, 10)")
        #expect(try await page.css("a", "color") == "rgb(255, 255, 255)")
        #expect(try await page.css("div", "border-top-color") == "rgb(52, 55, 62)")
        try await page.show(CanvasStyle())
        try await Task.sleep(for: .milliseconds(400))
        for (selector, property) in [("div", "background-color"), ("div", "border-top-color"), ("p", "color")] {
            let now = try await page.css(selector, property), first = try await Page(html).css(selector, property)
            #expect(now == first)
        }
    }

    @Test func cutOffIsMeasured() async throws {
        let table = "<table style='min-width:400px'><tr><td>Lights</td><td>$1,350</td></tr><tr><td>Total</td><td>$4,620</td></tr></table>"
        let html = "<div style='padding:0 18px'><p>Thanks for showing us around on Thursday. This covers everything we talked about for the workshop, with a few notes on timing.</p>\(table)</div>"
        let narrow = try await Page(html, width: 390, still: true), wide = try await Page(html, width: 440, still: true)
        #expect(narrow.controller.needs.map { abs($0 - 418) <= 18 } == true)
        #expect(narrow.controller.cut == .price)
        #expect(wide.controller.needs == nil && wide.controller.cut == nil)
        // Drawn smaller, it is still laid out at its own width.
        let scaled = try await Page(html, width: 300, layout: 440, still: true)
        #expect(scaled.controller.needs == nil && abs(scaled.controller.scale - 300 / 440) < 0.01)
    }

    @Test func aFullHeightEmailDoesNotGrowForEver() async throws {
        let page = try await Page("<div style='min-height:100vh'>Hi</div><p>After</p>", still: true)
        let first = page.controller.height
        try await Task.sleep(for: .milliseconds(500))
        #expect(first > 700 && first < 900 && page.controller.height == first)
        // What an agent or a person copies is still what the sender wrote.
        #expect(try await page.text("return mc.describe('0').html").contains("100vh"))
    }

    @Test func previewFixOnlyChangesThePreview() async throws {
        let finding: [String: Any] = ["rule": "a11y.contrast", "severity": "warning", "location": "HTML", "message": "Footer text is hard to read", "fix": "", "path": "0",
                                      "detail": ["suggested": "#75757c", "paths": "0 1"]]
        let message = try mail("a", ["html": "<p style='color:#a9a9ae'>One</p><p style='color:#a9a9ae'>Two</p>", "findings": [finding]])
        let copy = message, key = try #require(message.findings?.first).key
        #expect(MailStage.fixes(message, for: nil).isEmpty)
        let fixes = MailStage.fixes(message, for: key)
        #expect(fixes == ["0": ["color": "#75757c"], "1": ["color": "#75757c"]])
        let page = try await Page(message.html)
        try await page.show(CanvasStyle(fixes: fixes))
        #expect(try await page.css("p", "color") == "rgb(117, 117, 124)")
        #expect(await page.controller.original("0")?.color == "#a9a9ae")
        try await page.show(CanvasStyle())
        #expect(try await page.css("p", "color") == "rgb(169, 169, 174)")
        #expect(message == copy)
    }

    @Test func phoneRulesFollowTheWidthTheEmailIsLaidOutAt() async throws {
        let html = "<table width='100%'><tr><td class='col' width='50%'>One</td><td class='col'>Two</td></tr></table>"
        let styles = MailStyles(css: ".col{padding:0;}\n@media (max-width:600px){.col{display:block!important;width:100%!important;}}\nhtml,body{height:100%!important;overflow:hidden!important;}")
        #expect(try await Page(html, styles: styles, width: 390).css(".col", "display") == "block")
        #expect(try await Page(html, styles: styles, width: 760).css(".col", "display") == "table-cell")
        // Drawn at half size in a phone-sized space, it is still a wide email.
        let small = try await Page(html, styles: styles, width: 380, layout: 760, still: true)
        #expect(try await small.css(".col", "display") == "table-cell")
        // "height:100%" would make the page as tall as its own window.
        #expect(small.controller.height > 10 && small.controller.height < 100)
        let phone = try await Page(html, styles: styles, width: 195, layout: 390, still: true)
        #expect(try await phone.css(".col", "display") == "block")
        #expect(phone.controller.needs == nil)
    }

    @Test func anEmailsOwnDarkRulesReplaceTheSimulatedOnes() async throws {
        let styles = MailStyles(css: ".card{color:#222222;}", dark: ".card{background-color:#101820!important;color:#ffcc00!important;}", body: ["class": "page", "style": "font-family:Georgia;\">"])
        let page = try await Page("<div class='card' style='background-color:#ffffff'>Hi</div><p>Plain</p>", styles: styles)
        #expect(try await page.css(".card", "color") == "rgb(34, 34, 34)")
        #expect(try await page.css("body.page", "font-family").contains("Georgia"))
        try await page.show(CanvasStyle(dark: true))
        try await Task.sleep(for: .milliseconds(450)) // Colours fade for a moment.
        #expect(try await page.css(".card", "background-color") == "rgb(16, 24, 32)")
        #expect(try await page.css(".card", "color") == "rgb(255, 204, 0)")
        #expect(try await page.css("html", "background-color") == "rgb(24, 25, 28)")
        #expect(try await page.css("p", "color") == "rgb(232, 233, 236)")
        try await page.show(CanvasStyle())
        try await Task.sleep(for: .milliseconds(450))
        #expect(try await page.css(".card", "background-color") == "rgb(255, 255, 255)")
        #expect(try await page.css("p", "color") == "rgb(21, 22, 25)")
    }

    @Test func noRuleOfTheEmailsCanUndoPrivacyMode() async throws {
        let styles = MailStyles(css: "#a #a .b *,*{color:#ff0000!important;background-color:#ffffff!important;display:inline!important;width:100%!important;}")
        let page = try await Page("<div id='a'><div id='a'><p class='b'>Hello Priya</p></div></div>", styles: styles, style: CanvasStyle(privacy: true, marks: [MailMark(path: "0", label: "", safe: true)]))
        #expect(try await page.css("mc-w", "color") == "rgba(0, 0, 0, 0)")
        #expect(try await page.css("mc-layer", "position") == "absolute")
    }

    @Test func outlinesFollowTheScale() async throws {
        let page = try await Page("<div style='height:100px'></div><p style='margin:0;width:200px;height:40px'>Here</p>", width: 300, layout: 600, still: true,
                                  style: CanvasStyle(marks: [MailMark(path: "1", label: "New")]))
        let rect = try #require(await page.controller.rect("1"))
        #expect(rect.x == 0 && rect.y == 100 && rect.width == 200 && rect.height == 40)
        // On screen, the outline surrounds the element at half size.
        let gap = try await page.text("const o = document.querySelector('mc-layer').shadowRoot.querySelector('div > div').getBoundingClientRect(), e = mc.element('1').getBoundingClientRect(); return [o.left - e.left, o.top - e.top, e.width].map(Math.round).join()")
        #expect(gap == "-2,-2,100" || gap == "-3,-2,100")
    }

    @Test func pickingReturnsTheElementUnderThePointer() async throws {
        let page = try await Page("<div style='height:100px'>Top</div><a style='display:block;height:40px'>Review quote</a>", width: 300, layout: 600, still: true, style: CanvasStyle(pick: true))
        _ = try await page.text("for (const t of ['mousedown', 'mouseup']) document.elementFromPoint(40, 60).dispatchEvent(new MouseEvent(t, {bubbles: true, clientX: 40, clientY: 60, detail: 1})); return ''")
        for _ in 0..<50 where page.controller.picked == nil { try await Task.sleep(for: .milliseconds(20)) }
        let part = try #require(page.controller.picked)
        #expect(part.path == "1" && part.text == "Review quote" && part.kind == "element")
        #expect(part.rect.y == 100 && part.rect.height == 40)
    }
}

/// Drags through a window's own event path. It says it is key, because a real
/// background window drops the first click, and never takes focus.
@MainActor
@Suite(.serialized)
struct DragTests {
    private final class Front: NSWindow { override var isKeyWindow: Bool { true }; override var isMainWindow: Bool { true } }

    private func window(_ width: CGFloat, _ height: CGFloat, _ view: some View) async throws -> NSWindow {
        _ = NSApplication.shared
        let window = Front(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        // On screen as far as SwiftUI knows, but out of sight and behind everything.
        window.alphaValue = 0
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderBack(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        return window
    }

    /// Points from the top left.
    private func drag(_ window: NSWindow, from start: CGPoint, to end: CGPoint) async throws {
        let height = try #require(window.contentView?.bounds.height)
        func send(_ type: NSEvent.EventType, _ part: CGFloat) async throws {
            let event = try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: start.x + (end.x - start.x) * part, y: height - start.y - (end.y - start.y) * part), modifierFlags: [],
                                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            window.sendEvent(event)
            try await Task.sleep(for: .milliseconds(20))
        }
        try await send(.leftMouseDown, 0)
        for step in 1...6 { try await send(.leftMouseDragged, CGFloat(step) / 6) }
        try await send(.leftMouseUp, 1)
        try await Task.sleep(for: .milliseconds(80))
    }

    @Test func dividerFollowsThePointerAndStopsAtTheEdge() async throws {
        let state = MacState()
        state.view.split = 0.5
        struct Stage: View {
            @Bindable var state: MacState
            var body: some View {
                Color.white.frame(width: 400, height: 300)
                    .overlay(alignment: .topLeading) { SplitDivider(split: $state.view.split, label: "Divider", size: CGSize(width: 400, height: 300), space: "test") }
                    .coordinateSpace(.named("test"))
            }
        }
        let window = try await window(400, 300, Stage(state: state))
        try await drag(window, from: CGPoint(x: 200, y: 150), to: CGPoint(x: 100, y: 150))
        #expect(abs(state.view.split - 0.25) < 0.02)
        try await drag(window, from: CGPoint(x: 100, y: 150), to: CGPoint(x: -80, y: 150))
        #expect(state.view.split == 0.02)
        window.close()
    }

    @Test func handleChangesTheWidthAndTheWarning() async throws {
        let model = MacModel(), state = model.state, table = "<table style='min-width:400px'><tr><td>Lights</td><td>$1,350</td></tr><tr><td>Total</td><td>$4,620</td></tr></table>"
        let message = try mail("a", ["html": "<div style='padding:0 18px'><p>Thanks for showing us around on Thursday. This covers everything we talked about.</p>\(table)</div><div style='height:400px'></div>"])
        state.view = ViewAs(on: true, device: .phone)
        let window = try await window(700, 500, MailStage(message: message).macModel(model).environment(Mailbox()).frame(width: 700, height: 500))
        for _ in 0..<150 where state.canvas.cut == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(state.canvas.cut == .price)
        // The frame is centred, so its edge moves half as far as its width.
        let edge = 350 + 195 + 8.0
        try await drag(window, from: CGPoint(x: edge, y: 180), to: CGPoint(x: edge + 40, y: 180))
        #expect(state.view.width.map { abs($0 - 470) <= 2 } == true)
        for _ in 0..<100 where state.canvas.cut != nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(state.canvas.cut == nil)
        window.close()
    }
}

@MainActor
struct ReaderStateTests {
    @Test func contrastMatchesTheService() throws {
        #expect(Contrast.ratio("#000000", "#ffffff") == 21)
        #expect(try abs(#require(Contrast.ratio("#a9a9ae", "#ffffff")) - 2.34) < 0.02)
        // Rounds down, so a near miss never reads as a pass.
        #expect(Contrast.label(4.46) == "4.4:1" && Contrast.label(4.5) == "4.5:1")
        #expect(Contrast.need(4.5) == "4.5:1" && Contrast.need(3) == "3:1")
        #expect(Contrast.ratio("red", "#ffffff") == nil)
    }

    private func template(_ versions: [(Int, String, Bool)]) -> MailTemplate {
        MailTemplate(id: "t", project: "QuoteCloud", name: "quote-ready", suggested: false, total: versions.count, versions: versions.map {
            .init(number: $0.0, messageId: $0.1, firstSeen: .now, lastSeen: .now, captures: 1, size: 1, warnings: 0, plainText: true, excluded: $0.2)
        })
    }

    @Test func baselinesAreEarlierVersionsAndTheSavedExample() {
        let history = template([(5, "e", false), (4, "d", false), (3, "c", true), (2, "b", false), (1, "a", false)])
        let plain = MacData.baselines(history, own: 5, examples: [])
        #expect(plain.map(\.source) == ["version:t:4", "version:t:2", "version:t:1"])
        #expect(MacData.baselines(history, own: 1, examples: []).isEmpty)
        #expect(MacData.baselines(history, own: nil, examples: []).isEmpty)
        // A version that is also the Saved Example is listed once, by that name.
        let saved = MacData.baselines(history, own: 5, examples: [(id: "x", version: 2, captured: .now)])
        #expect(saved.map(\.source) == ["version:t:4", "version:t:1", "x"])
        #expect(saved.last?.label == "Saved Example, version 2")
        // Someone's choice holds until it no longer applies.
        #expect(ChangeHistory.chosen(plain, "version:t:1") == "version:t:1")
        #expect(ChangeHistory.chosen(plain, "version:t:9") == "version:t:4")
        #expect(ChangeHistory.chosen([], "version:t:1") == nil)
    }

    private func change(_ id: String, _ op: String, _ kinds: [String], path: String? = nil, label: String? = nil, name: String = "Total") -> MailChange {
        MailChange(id: id, op: op, kinds: kinds, title: "Total is", before: "$1", after: "$2", label: label, name: name, path: path)
    }

    @Test func comparisonShowsOnlyWhatCanBeSeenAndWasChosen() {
        let list = [change("a", "changed", ["content"], path: "0"), change("b", "changed", ["colour", "spacing"], path: "0"), change("c", "added", ["content"]), change("d", "added", ["images"], path: "1")]
        #expect(CompareSide.visible(list, ignored: [], kinds: ["content", "colour", "images", "spacing"]).map(\.id) == ["a", "b", "d"])
        #expect(CompareSide.visible(list, ignored: ["a"], kinds: ["spacing"]).map(\.id) == ["b"])
        #expect(CompareSide.visible(list, ignored: [], kinds: []).isEmpty)
    }

    @Test func changesInOnePlaceShareAnOutline() {
        let marks = MailChange.marks([change("a", "changed", ["content"], path: "4", label: "New destination"), change("b", "changed", ["colour"], path: "4", label: "Colour and padding"), change("c", "removed", [])])
        #expect(marks.count == 1 && marks[0].label == "New destination, colour and padding")
    }

    @Test func privacyNeverNamesAFile() {
        #expect(change("attachment:pdf", "added", ["content"], name: "Priya-Shah.pdf").hiddenTitle == "Attachment added")
        #expect(change("text:total", "changed", ["content"]).hiddenTitle == "Total changed")
    }

    @Test func linkCardNamesAndSplitsLinks() {
        #expect(MacLinkPop.name(MailAction(code: "1234", link: "x", label: "Sign in", oneTime: true)) == "sign-in link")
        #expect(MacLinkPop.name(MailAction(link: "x", label: "Choose a new password", oneTime: true)) == "password reset link")
        #expect(MacLinkPop.name(MailAction(link: "x", label: "Review quote")) == "Review quote")
        #expect(MacLinkPop.name(nil) == "this link")
        #expect(MacLinkPop.split("http://localhost:3000/auth?t=1") == ("http://localhost:3000", "/auth?t=1"))
        // Nothing before an @ may be shown as if it were the host.
        #expect(MacLinkPop.split("https://bank.test@evil.test/a").host != "https://bank.test")
        #expect(MacLinkPop.split("mailto:a@b.test") == ("", "mailto:a@b.test"))
    }

    @Test func inboxLookUsesTheTrialThenTheEmail() throws {
        let plain = try mail("a", ["text": "First  words\nhere"]), own = try mail("b", ["preheader": ["text": "Valid until Friday", "explicit": true]])
        #expect(MacInboxLook.preview(plain, trial: "") == ("First words here", false))
        #expect(MacInboxLook.preview(own, trial: "") == ("Valid until Friday", true))
        #expect(MacInboxLook.preview(own, trial: "Mine") == ("Mine", true))
        #expect(MacInboxLook.cut("Your quote", at: 4) == ("Your", true) && MacInboxLook.cut("Your", at: 4) == ("Your", false))
    }

    @Test func codesAndAddressesReadWell() throws {
        #expect(Message.spaced("482913") == "482 913" && Message.spaced("12345678") == "1234 5678" && Message.spaced("4821") == "4821" && Message.spaced("AB12CD") == "AB12CD")
        #expect(Message.addresses(in: "Priya <priya@a.test>, Sam <sam@b.test>") == "priya@a.test, sam@b.test")
        #expect(Message.addresses(in: " ") == "Undisclosed")
        #expect(try mail("a", ["text": "2 < 3 & 4"]).page.contains("2 &lt; 3 &amp; 4"))
    }

    @Test func savingNeverReplacesAFile() throws {
        let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(FileSaver.free("terms.pdf", in: folder).lastPathComponent == "terms.pdf")
        try Data().write(to: folder.appending(component: "terms.pdf"))
        #expect(FileSaver.free("terms.pdf", in: folder).lastPathComponent == "terms 2.pdf")
    }

    @Test func attachmentsPreviewOnlyWhatIsSafe() {
        func file(_ name: String, _ type: String, _ data: Data?) -> MailcatcherCore.Attachment { MailcatcherCore.Attachment(name: name, type: type, size: data?.count ?? 0, cid: "", data: data) }
        if case .text(let text) = FilePreview(file("a.csv", "text/csv", Data("a,b".utf8))) { #expect(text == "a,b") } else { Issue.record("CSV should read as text") }
        if case .none = FilePreview(file("a.zip", "application/zip", Data([0x50, 0x4B, 3, 4]))) {} else { Issue.record("A zip has no preview") }
        if case .none = FilePreview(file("a.pdf", "application/pdf", Data("not a pdf".utf8))) {} else { Issue.record("A broken PDF has no preview") }
        if case .none = FilePreview(file("a.txt", "text/plain", nil)) {} else { Issue.record("No data, no preview") }
    }
}
#endif
