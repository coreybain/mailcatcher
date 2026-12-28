#if os(macOS)
import SwiftUI
import WebKit

struct MacTestPanel: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state
    let messageID: String
    @State private var message: Message?
    @State private var test: MailTest?
    @State private var on = Set<String>()
    @State private var results: [String: Bool] = [:]
    @State private var note: (text: String, tone: Tone)?
    @State private var tab = Tab.terminal
    @State private var job: Task<Void, Never>?
    @State private var waiting = false
    @State private var arrived: Message?
    @State private var marks: [MailMark] = []
    @State private var problem: String?
    @State private var canvas = CanvasController()

    private enum Tone { case quiet, good, bad }
    private enum Tab: Hashable { case terminal, actions }
    private static let width: CGFloat = 560, scale: CGFloat = 0.6

    var body: some View {
        Panel(width: min(866, state.width - 36), height: 512, top: 34) {
            FleetSheetHeader(title: "Create test from email")
            HStack(spacing: 0) {
                preview.frame(width: Self.width * Self.scale + 36).frame(maxHeight: .infinity, alignment: .top).background(Look.bar).clipped()
                Group {
                    if let test, let message { choices(test, message) }
                    else if let problem { Text(problem).foregroundStyle(Look.muted) }
                    else { Spinner() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: test == nil ? .center : .top).leadingEdge()
            }
            .frame(maxHeight: .infinity).topEdge()
            footer
        }
        .task(id: messageID) {
            do {
                let full = try await load(messageID), made = MailTest(full)
                message = full
                test = made
                on = Set(made.expectations.filter(\.on).map(\.id))
            } catch { problem = error.localizedDescription }
        }
        .onDisappear { job?.cancel() }
    }

    private func load(_ id: String) async throws -> Message { id.hasPrefix("version:") ? try await data.load(id) : try await mailbox.message(id) }

    // MARK: Email

    private var preview: some View {
        GeometryReader { area in
            // Tall emails scroll in the frame. Short ones end where they end.
            let room = (area.size.height - 36) / Self.scale, height = canvas.height > 0 ? min(canvas.height, room) : room
            Group {
                if let message {
                    MailCanvas(html: message.html.isEmpty ? Self.plain(message.text) : message.html, styles: message.styles, style: CanvasStyle(privacy: state.privacy, marks: marks), controller: canvas)
                        .frame(width: Self.width, height: height).scaleEffect(Self.scale, anchor: .topLeading)
                }
            }
            .frame(width: Self.width * Self.scale, height: height * Self.scale, alignment: .topLeading)
            .background(.white, in: .rect(cornerRadius: 6)).clipShape(.rect(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6.5).stroke(Look.edge, lineWidth: 1).padding(-0.5) }
            .background { RoundedRectangle(cornerRadius: 6).fill(.white).shadow(color: .black.opacity(0.1), radius: 9, y: 5) }
            .padding(18)
        }
    }

    private static func plain(_ text: String) -> String {
        "<pre style=\"white-space:pre-wrap;font:14px/21px ui-monospace,Menlo;padding:22px 26px;margin:0\">\(text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;"))</pre>"
    }

    /// Finds the smallest element with these words, or the first link when
    /// there are none. Counts children the way the canvas does.
    static let finder = """
    const kids = e => [...e.children].filter(c => !c.tagName.startsWith("MC-"));
    const flat = e => (e.textContent || "").replace(/\\s+/g, " ");
    let e = document.body;
    if (words) {
      for (;;) { const next = kids(e).findLast(c => flat(c).includes(words)); if (!next) break; e = next; }
      const row = e.closest("tr"); if (row && row.cells.length > 1 && row.cells.length < 6 && !row.querySelector("table")) e = row;
    } else e = document.querySelector("a[href]") || document.querySelector("a");
    if (!e || e === document.body) return null;
    const path = []; while (e !== document.body) { path.unshift(kids(e.parentElement).indexOf(e)); e = e.parentElement; }
    return path.join(".");
    """

    /// Outlines the part of the email an expectation is about.
    private func outline(_ item: MailTest.Expectation?) {
        guard let item, let view = canvas.webView else { marks = []; return }
        let words: String
        switch item.rule {
        case .contains(let text): words = text
        case .links(let count, _) where count > 0: words = ""
        default: marks = []; return
        }
        Task {
            let path = try? await view.callAsyncJavaScript(Self.finder, arguments: ["words": words], contentWorld: .defaultClient) as? String
            marks = path.map { [MailMark(path: $0)] } ?? []
        }
    }

    // MARK: Choices

    private func choices(_ test: MailTest, _ message: Message) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let arrived { arrival(arrived).padding(.bottom, 9) }
            Text("Expect that this email").fontWeight(.bold).frame(minHeight: 17.5)
            VStack(spacing: 0) {
                ForEach(test.expectations) { item in
                    ExpectationRow(item: item, on: Binding { on.contains(item.id) } set: { value in choose(item.id, value) }, result: on.contains(item.id) ? results[item.id] : nil) { outline($0 ? item : nil) }
                }
            }
            .padding(.top, 6).padding(.bottom, 9)
            HStack {
                Segments(items: [.init(value: Tab.terminal, title: "Terminal"), .init(value: .actions, title: "GitHub Actions")], selection: $tab)
                Spacer()
                Button("Copy") { fleetCopy(code(test) + "\n"); state.say("Test copied") }.buttonStyle(.macLink)
            }
            .padding(.bottom, 7)
            ScrollView {
                Group {
                    if state.privacy { Text("Hidden in Privacy Mode").foregroundStyle(Look.muted) } else { Text(verbatim: code(test)).textSelection(.enabled) }
                }
                .font(.system(size: 11, design: .monospaced)).lineSpacing(1.9).frame(maxWidth: .infinity, alignment: .topLeading).padding(.horizontal, 11).padding(.vertical, 9)
            }
            .scrollIndicators(.never).frame(minHeight: 96, maxHeight: .infinity)
            .background(Look.base, in: .rect(cornerRadius: 8)).overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Look.buttonEdge, lineWidth: 0.5) }
        }
        .padding(.horizontal, 16).padding(.vertical, 13)
    }

    private func code(_ test: MailTest) -> String { tab == .terminal ? test.terminal(on) : test.workflow(on) }

    private func choose(_ id: String, _ value: Bool) {
        if value { on.insert(id) } else { on.remove(id) }
        if !waiting { job?.cancel(); results = [:]; note = nil }
    }

    private func arrival(_ message: Message) -> some View {
        HStack(spacing: 9) {
            Image(systemName: "envelope").font(.system(size: 14)).foregroundStyle(Look.green)
            VStack(alignment: .leading, spacing: 1) {
                Text("New email arrived at \(FleetStation.time(message.capturedAt))").fontWeight(.bold)
                Text([mailbox.projectTitle(message.project), mailbox.stationTitle(message.workstation), message.runNumber.map { "run \($0)" }].compactMap { $0 }.joined(separator: " · "))
                    .fleetSmall().foregroundStyle(Look.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Show") { state.panel = nil; state.show(.inbox); state.open(message.id) }.buttonStyle(.mac(small: true))
        }
        .type(12).padding(.horizontal, 10).padding(.vertical, 7).background(Look.selection, in: .rect(cornerRadius: 8))
        .transition(.scale(scale: 0.965).combined(with: .opacity))
    }

    // MARK: Checking

    private var footer: some View {
        FleetSheetFooter {
            if waiting { Spinner() }
            Text(note?.text ?? (on.isEmpty && test != nil ? "Choose at least one expectation." : "Checking this capture doesn’t prove your app still sends it."))
                .fleetSmall().foregroundStyle(note?.tone == .good ? Look.green : note?.tone == .bad ? Look.red : Look.muted)
                .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            Button("Close") { state.panel = nil }.buttonStyle(.mac).keyboardShortcut(.cancelAction)
            Button("Check This Capture") { if let message { begin { await judge(message, "This capture") } } }.buttonStyle(.mac).disabled(waiting || on.isEmpty || message == nil)
            if waiting { Button("Stop Waiting") { job?.cancel(); waiting = false; note = nil }.buttonStyle(.mac) }
            else { Button("Test the Next Email") { begin { await next() } }.buttonStyle(.mac(primary: true)).disabled(on.isEmpty || message == nil) }
        }
    }

    private func begin(_ work: @escaping @MainActor () async -> Void) {
        job?.cancel()
        results = [:]; note = nil; arrived = nil
        job = Task { await work() }
    }

    private func judge(_ message: Message, _ who: String) async {
        guard let test else { return }
        var failed = [MailTest.Expectation]()
        for item in test.expectations where on.contains(item.id) {
            try? await Task.sleep(for: .milliseconds(190))
            guard !Task.isCancelled else { return }
            let passed = MailTest.passes(item.rule, message)
            withAnimation(.easeOut(duration: 0.2)) { results[item.id] = passed }
            if !passed { failed.append(item) }
        }
        guard !on.isEmpty else { note = nil; return }
        // Someone may have changed the choices while it was checking.
        note = (state.privacy && !failed.isEmpty ? "\(who) fails \(failed.count == 1 ? "1 expectation" : "\(failed.count) expectations")." : MailTest.sentence(who, failed: failed), failed.isEmpty ? .good : .bad)
    }

    private func next() async {
        guard let message else { return }
        let start = Date.now, known = Set(mailbox.everyMessage.map(\.id))
        waiting = true
        note = ("Send it from your app. Only mail that arrives from now on counts.", .quiet)
        while !Task.isCancelled {
            await mailbox.refresh()
            if let found = mailbox.messages.last(where: { MailTest.isNext($0, after: start, known: known, like: message) }) {
                guard !Task.isCancelled else { return }
                waiting = false
                withAnimation(.easeOut(duration: 0.2)) { arrived = found }
                note = ("Checking the new email.", .quiet)
                do { let full = try await mailbox.message(found.id); await judge(full, "The new email") }
                catch { if !Task.isCancelled { note = (error.localizedDescription, .bad) } }
                return
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}

private struct ExpectationRow: View {
    let item: MailTest.Expectation
    @Binding var on: Bool
    let result: Bool?
    let hover: (Bool) -> Void
    var body: some View {
        Toggle(isOn: $on) {
            HStack(spacing: 9) {
                Masked(item.label).lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
                if let result {
                    Image(systemName: result ? "checkmark" : "xmark").font(.system(size: 12)).foregroundStyle(result ? Look.green : Look.red)
                        .transition(.scale(scale: 0.8).combined(with: .opacity)).accessibilityLabel(result ? "Passed" : "Failed")
                }
            }
        }
        .toggleStyle(FleetCheck(spacing: 9)).frame(minHeight: 22).padding(.vertical, 2).onHover(perform: hover)
    }
}
#endif
