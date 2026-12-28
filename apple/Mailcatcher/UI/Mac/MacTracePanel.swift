#if os(macOS)
import SwiftUI

struct MacTracePanel: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacState.self) private var state
    let query: String
    @State private var words = ""
    @State private var span = TraceSearch.Span.recent
    @State private var trace: TraceSearch?
    @State private var shown = 0
    @State private var now = Date.now
    @FocusState private var focused: Bool
    private let watch = FleetWatch.shared

    var body: some View {
        let report = report
        Panel(width: 640, top: 50, close: { state.panel = nil }) {
            FleetSheetHeader(title: "Find a missing email") { state.panel = nil }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    field.macField(height: 28).focused($focused).onSubmit(find)
                    FleetSelect(title: "Time", options: TraceSearch.Span.allCases.map { ($0, $0.rawValue) }, selection: $span, height: 28)
                    Button("Find", action: find).buttonStyle(FindButtonStyle())
                }
                TracePath(hops: report.hops).padding(.top, 16)
                if trace != nil {
                    rows(report).padding(.top, 14)
                    if !report.title.isEmpty, shown >= report.rows.count { verdict(report).padding(.top, 13).transition(.offset(y: 10).combined(with: .opacity)) }
                } else {
                    Text("Mailcatcher checks every workstation, its upload queue and the relay. It can’t see inside your app.")
                        .fleetSmall().foregroundStyle(Look.muted).padding(.top, 14)
                }
            }
            .padding(EdgeInsets(top: 0, leading: 18, bottom: 16, trailing: 18))
            .calm(.easeOut(duration: 0.25), value: shown).calm(.easeOut(duration: 0.25), value: report.title)
        }
        .onAppear { words = query; focused = true }
        .onChange(of: words) { trace = nil }
        .onChange(of: span) { trace = nil }
        .task(id: trace) { await follow() }
    }

    @ViewBuilder private var field: some View {
        if state.privacy { SecureField("Recipient or subject", text: $words) } else { TextField("Recipient or subject", text: $words) }
    }

    private var search: FleetWatch.Search? { trace.flatMap { trace in watch.search(for: trace) ?? watch.finished.last { $0.trace == trace } } }
    private var report: TraceReport {
        guard let trace else { return .start }
        return TraceReport.look(trace, .init(mailbox, held: search?.held ?? [:]), now: now)
    }

    private func find() {
        guard !words.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        shown = 0; now = .now
        trace = TraceSearch(words: words, span: span, began: .now)
    }

    /// Asks again until every online workstation has reported since Find.
    private func follow() async {
        guard trace != nil else { return }
        while !Task.isCancelled {
            await mailbox.refresh()
            now = .now
            let count = report.rows.count
            while shown < count, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(140))
                shown += 1
            }
            try? await Task.sleep(for: .seconds(report.outcome == .looking ? 1 : 3))
        }
    }

    private func rows(_ report: TraceReport) -> some View {
        VStack(spacing: 0) {
            ForEach(report.rows.prefix(shown)) { row in
                HStack(spacing: 9) {
                    Group {
                        switch row.tone {
                        case .found: Image(systemName: "checkmark").foregroundStyle(Look.green)
                        case .warn: Image(systemName: "exclamationmark.triangle").foregroundStyle(Look.warn)
                        case .quiet: Image(systemName: "magnifyingglass").foregroundStyle(Look.muted)
                        case .looking: Spinner(size: 13)
                        }
                    }
                    .font(.system(size: 12)).frame(width: 15)
                    Text(row.name).fontWeight(.semibold).lineLimit(1).frame(width: 116, alignment: .leading)
                    Text(row.text).foregroundStyle(row.tone == .warn ? Look.ink : Look.muted).frame(maxWidth: .infinity, alignment: .leading)
                }
                .type(12.5).padding(.horizontal, 11).padding(.vertical, 7).frame(minHeight: 34)
                .overlay(alignment: .top) { if row.id != report.rows.first?.id { Look.edge.frame(height: 1).padding(.leading, 11) } }
                .transition(.opacity).accessibilityElement(children: .combine)
            }
        }
        .background(Look.box, in: .rect(cornerRadius: 9))
    }

    private func verdict(_ report: TraceReport) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 0) {
                Text(report.title).fontWeight(.bold).frame(minHeight: 17.5)
                Text(report.detail).fleetLine().foregroundStyle(Look.muted).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
            switch report.outcome {
            case .found(let id): Button("Show Email") { state.show(.inbox); state.open(id) }.buttonStyle(.mac(primary: true)).keyboardShortcut(.defaultAction)
            case .nowhere:
                Button("Copy SMTP Settings") {
                    let smtp = mailbox.smtpSettings ?? FleetSMTP(host: "127.0.0.1", port: 1025)
                    fleetCopy(smtp.text)
                    state.say("\(smtp.host), port \(smtp.port) copied")
                }.buttonStyle(.mac)
            case .unsure(let ids):
                if trace.flatMap(watch.search) != nil {
                    HStack(spacing: 5) { Image(systemName: "checkmark").font(.system(size: 11)); Text("You’ll be told") }.foregroundStyle(Look.green)
                } else {
                    Button(ids.count > 1 ? "Tell Me When They’re Back" : "Tell Me When It’s Back") {
                        if let trace { watch.wait(for: trace, mailbox.fleetStations.filter { ids.contains($0.id) }) }
                    }.buttonStyle(.mac)
                }
            case .looking, .trashed: EmptyView()
            }
        }
    }
}

/// `.btn.pri` at the height of the field beside it.
private struct FindButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.type(12.5, .medium).foregroundStyle(.white).padding(.horizontal, 11).frame(height: 28)
            .background(Look.accent, in: .rect(cornerRadius: 7)).brightness(configuration.isPressed ? -0.05 : 0).contentShape(.rect)
    }
}

/// The five places an email passes through.
private struct TracePath: View {
    let hops: [TraceReport.Hop]
    private static let stops = [("Your app", "chevron.left.forwardslash.chevron.right"), ("Listener", "server.rack"), ("Upload queue", "square.and.arrow.down"), ("Relay", "server.rack"), ("Inbox", "tray")]

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(Self.stops.enumerated()), id: \.element.0) { index, stop in
                let hop = hops[index], linked = index > 0 && hops[index - 1].mark == .seen && (hop.mark == .seen || hop.mark == .held)
                VStack(spacing: 0) {
                    circle(hop.mark, stop.1).padding(.bottom, 6)
                    Text(stop.0).type(12, .semibold).foregroundStyle(hop.mark == .seen ? Look.green : Look.ink).frame(minHeight: 16.2)
                    Text(hop.text.isEmpty ? " " : hop.text).fleetSmall().foregroundStyle(Look.muted).lineLimit(1).padding(.horizontal, 4)
                }
                .frame(maxWidth: .infinity)
                .background(alignment: .top) {
                    if index > 0 {
                        GeometryReader { area in
                            let width = max(0, area.size.width - 54)
                            ZStack(alignment: .leading) {
                                Rectangle().fill(Look.wash2)
                                Rectangle().fill(Look.dot).frame(width: linked ? width : 0).calm(.easeInOut(duration: 0.4), value: linked)
                            }
                            .frame(width: width, height: 2).offset(x: -area.size.width / 2 + 27, y: 20)
                        }
                    }
                }
                .accessibilityElement().accessibilityLabel("\(stop.0): \(hop.text.isEmpty || hop.text == "–" ? "not checked" : hop.text)")
            }
        }
        .padding(.top, 10).padding(.bottom, 2)
    }

    private func circle(_ mark: TraceReport.Mark, _ symbol: String) -> some View {
        Circle().fill(mark == .seen ? Look.dot.opacity(0.17) : mark == .held ? Look.amber.opacity(0.15) : Look.wash)
            .overlay {
                switch mark {
                case .seen: Circle().strokeBorder(Look.dot, lineWidth: 1.5)
                case .held: Circle().strokeBorder(Look.amber, lineWidth: 1.5)
                case .unseen: Circle().strokeBorder(Look.hint, style: StrokeStyle(lineWidth: 1.5, dash: [3, 2.5]))
                case .none: EmptyView()
                }
            }
            .overlay { Image(systemName: symbol).font(.system(size: symbol.hasPrefix("chevron") ? 13 : 15.5)).foregroundStyle(mark == .seen ? Look.green : mark == .held ? Look.warn : Look.hint) }
            .frame(width: 42, height: 42).calm(.easeInOut(duration: 0.3), value: mark)
    }
}
#endif
