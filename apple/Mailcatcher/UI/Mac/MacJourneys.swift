#if os(macOS)
import SwiftUI

/// Everything the Journeys page works out from the inbox and shared settings.
@MainActor
struct JourneyBook {
    struct Entry: Identifiable { let key: String; let journey: Journey; var id: String { key } }
    let entries: [Entry]
    let runs: [JourneyRun]
    let context: JourneyCheck.Context

    init(_ mailbox: Mailbox, _ data: MacData, now: Date) {
        let messages = mailbox.everyMessage.filter(\.hasRun)
        runs = JourneyRun.all(in: messages)
        let order = Dictionary(mailbox.sidebarProjects.enumerated().map { ($1, $0) }) { a, _ in a }
        entries = (data.library.items.journeys ?? [:]).map { Entry(key: $0.key, journey: $0.value) }.sorted { a, b in
            let left = (order[a.journey.project] ?? .max, a.journey.order), right = (order[b.journey.project] ?? .max, b.journey.order)
            return left == right ? (a.journey.name, a.key) < (b.journey.name, b.key) : left < right
        }
        var witnesses = mailbox.fleetStations.map { station in
            // This Mac's own inbox is read directly. Its uploads don't matter.
            let read = station.here && mailbox.nearby.error == nil ? mailbox.nearby.lastRefresh : nil
            return JourneyWitness(name: station.name, online: station.online || read != nil, waiting: read == nil ? station.waiting : 0, clear: read ?? station.clear, seen: station.seen)
        }
        if let alias = mailbox.stationAlias, let mine = witnesses.first(where: { $0.name == alias.fleet }) {
            witnesses.append(JourneyWitness(name: alias.local, online: mine.online, waiting: mine.waiting, clear: mine.clear, seen: mine.seen))
        }
        // Give a run ten minutes of room before its first emails expire.
        let full = max(mailbox.nearby.messages.count, mailbox.fleet.messages.count) >= 500 ? mailbox.everyMessage.last?.capturedAt : nil
        let expiry = data.status?.retention.map { now.addingTimeInterval(-$0) }
        context = .init(witnesses: witnesses, arrivals: FleetWatch.shared.arrivals, horizon: [full, expiry].compactMap { $0 }.max()?.addingTimeInterval(600),
                        relayAnswers: mailbox.relay == nil || mailbox.relayAnswers, template: data.journeyTemplates(), now: now)
    }

    func runs(of project: String) -> [JourneyRun] { runs.filter { $0.project == project } }
    func results(_ journey: Journey, _ run: JourneyRun) -> [StepResult] { JourneyCheck.evaluate(journey.steps, in: run, context) }
    /// The same check, at the moment the last of these emails arrived.
    func replayed(_ journey: Journey, _ run: JourneyRun) -> [StepResult] {
        var then = context
        then.now = run.messages.last?.capturedAt ?? context.now
        return JourneyCheck.evaluate(journey.steps, in: run, then)
    }
}

extension MacData {
    /// Finds an email's template: the name in its header, or the one its
    /// layout was given.
    func journeyTemplates() -> @Sendable (Message) -> String {
        var names = [String: String]()
        for template in templates where !template.suggested {
            for version in template.versions where version.excluded != true {
                if let layout = version.layout { names[template.project + "\n" + layout] = template.name }
            }
        }
        return { [names] message in message.template.isEmpty ? names[message.project + "\n" + (message.layout ?? "")] ?? "" : message.template }
    }
}

struct MacJourneys: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state
    @State private var now = Date.now
    /// How many emails of the last run have arrived again so far.
    @State private var replay: Int?
    @State private var playing: Task<Void, Never>?
    private let work = MacFleetWork.shared

    var body: some View {
        let book = JourneyBook(mailbox, data, now: now), open = book.entries.first { $0.key == work.journey.key } ?? book.entries.first
        let runs = open.map { book.runs(of: $0.journey.project) } ?? [], run = runs.last { $0.id == work.journey.run } ?? runs.last
        let live = open.flatMap { entry in run.map { !book.results(entry.journey, $0).allSatisfy(\.settled) } } ?? false
        VStack(spacing: 0) {
            WideHeader(title: "Journeys") {
                if let run, !live, replay == nil {
                    Button { play(run) } label: { HStack(spacing: 5) { Image(systemName: "play.fill").font(.system(size: 8.5)); Text("Replay \(run.title)") } }
                        .buttonStyle(.mac).help("Watch its emails arrive again, one by one")
                }
                Button("New from a Run…") { state.panel = .newJourney }.buttonStyle(.mac).disabled(!data.supports("library") || book.runs.isEmpty)
            }
            if let open {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        ForEach(book.entries) { entry in
                            if entry.key == open.key { JourneyGrid(book: book, entry: entry, runs: runs, run: replay.flatMap { run?.after($0) } ?? run, replaying: replay != nil) }
                            else { JourneyRow(book: book, entry: entry) }
                        }
                    }
                    .padding(EdgeInsets(top: 16, leading: 18, bottom: 24, trailing: 18))
                }
            } else { empty(book) }
        }
        // A run in progress moves on by itself, also when no mail arrives.
        .task(id: live) {
            while !Task.isCancelled { try? await Task.sleep(for: .seconds(live ? 1 : 15)); now = .now }
        }
        .onChange(of: mailbox.messages.first?.id) { now = .now }
        .onChange(of: [run?.id, open?.key]) { stop() }
        .onChange(of: work.journey.step) { if work.journey.step != nil { stop() } }
        .onDisappear(perform: stop)
    }

    /// Ticks the steps off again in the order the emails came. Real gaps can be
    /// minutes, so each email takes the same short moment.
    private func play(_ run: JourneyRun) {
        stop()
        work.journey.step = nil
        work.journey.cell = nil
        replay = 1
        playing = Task {
            for count in 1...run.messages.count {
                replay = count
                try? await Task.sleep(for: .milliseconds(max(120, min(520, 6000 / run.messages.count))))
                guard !Task.isCancelled else { return }
            }
            replay = nil
        }
    }

    private func stop() { playing?.cancel(); playing = nil; replay = nil }

    @ViewBuilder private func empty(_ book: JourneyBook) -> some View {
        if data.status != nil, !data.supports("library") {
            FleetEmpty(symbol: "point.topleft.down.to.point.bottomright.curvepath", title: "Journeys need an update", detail: "Update the \(mailbox.relay == nil ? "listener on this Mac" : "relay") to save journeys for your fleet.") {}
        } else {
            FleetEmpty(symbol: "point.topleft.down.to.point.bottomright.curvepath", title: "No journeys yet",
                       detail: "A journey is the emails a workflow should send, in order. " + (book.runs.isEmpty ? "Start a test with mcatch run, let it send its emails, then make a journey from that run." : "Make one from a run that went well.")) {
                if !book.runs.isEmpty { Button("New from a Run…") { state.panel = .newJourney }.buttonStyle(.mac(primary: true)) }
            }
        }
    }
}

/// Chooses the last column. Until someone does, it follows the newest run.
private struct RunPicker: View {
    let runs: [JourneyRun]
    private let work = MacFleetWork.shared
    var body: some View {
        Picker("Show Run", selection: Binding { work.journey.run } set: { work.journey.run = $0; work.journey.cell = nil }) {
            Text("Newest Run").tag(String?.none)
            Divider()
            ForEach(runs.suffix(30).reversed()) { Text("\($0.title), \(FleetStation.moment($0.started))").tag(String?.some($0.id)) }
        }
        .pickerStyle(.menu)
    }
}

private struct JourneyTitle: View {
    let journey: Journey
    let summary: String
    var body: some View {
        InboxProjectIcon(project: journey.project, size: 30)
        VStack(alignment: .leading, spacing: 0) {
            Text(journey.name).type(15, .bold).lineLimit(1).frame(minHeight: 20.2)
            Text(summary).foregroundStyle(Look.muted).lineLimit(1).frame(minHeight: 17.5)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A journey that isn't open.
private struct JourneyRow: View {
    let book: JourneyBook
    let entry: JourneyBook.Entry
    var body: some View {
        let run = book.runs(of: entry.journey.project).last
        Button { MacFleetWork.shared.journey = .init(key: entry.key) } label: {
            HStack(spacing: 10) {
                JourneyTitle(journey: entry.journey, summary: run.map { JourneyCheck.summary(book.results(entry.journey, $0), in: $0) } ?? "No runs yet")
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(Look.muted)
            }
            .padding(8).contentShape(.rect)
        }
        .buttonStyle(.plain).hoverWash(9).padding(-8).accessibilityHint("Shows its steps")
    }
}

private struct JourneyGrid: View {
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let book: JourneyBook
    let entry: JourneyBook.Entry
    let runs: [JourneyRun]
    let run: JourneyRun?
    let replaying: Bool
    private let work = MacFleetWork.shared

    var body: some View {
        let journey = entry.journey, place = runs.firstIndex { $0.id == run?.id } ?? 0
        let past = Array(runs[..<place].suffix(4)), before = past.map { ($0, book.results(journey, $0)) }
        let now = run.map { replaying ? book.replayed(journey, $0) : book.results(journey, $0) }, step = chosen(now), looked = before.first { $0.0.id == work.journey.cell }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                JourneyTitle(journey: journey, summary: run.flatMap { run in now.map { JourneyCheck.summary($0, in: run) } } ?? "No runs yet")
                Menu {
                    if !runs.isEmpty { RunPicker(runs: runs); Divider() }
                    Button("Delete Journey", role: .destructive) { remove() }
                } label: { Image(systemName: "ellipsis").font(.system(size: 14)).foregroundStyle(Look.muted).frame(width: 26, height: 26).contentShape(.rect) }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).hoverWash().fixedSize().accessibilityLabel("Journey options")
            }
            .padding(.bottom, 12)
            Grid(horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    heading("Expected step").frame(maxWidth: .infinity, alignment: .leading)
                    ForEach(past) { heading($0.short).lineLimit(1).frame(width: 34) }
                    heading(run?.title ?? "").frame(width: 126)
                }
                .frame(height: 26)
                ForEach(Array(journey.steps.enumerated()), id: \.offset) { index, item in
                    GridRow {
                        Button { select(index) } label: {
                            HStack(spacing: 9) {
                                Text("\(index + 1)").monospacedDigit().foregroundStyle(Look.muted).frame(width: 12, alignment: .leading).fixedSize()
                                Text(item.title).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .frame(minWidth: 150, maxHeight: .infinity).contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        ForEach(before, id: \.0.id) { run, results in
                            Button { select(index, run.id) } label: { StepDot(state: results[index].state).frame(width: 34, height: 37).contentShape(.rect) }
                                .buttonStyle(.plain).hoverFill(Look.selection, on: index == step && looked?.0.id == run.id)
                                .accessibilityLabel("\(run.title), \(item.title), \(results[index].label)")
                        }
                        Button { select(index) } label: { last(now?[index]).frame(width: 126, height: 37, alignment: .leading).contentShape(.rect) }
                            .buttonStyle(.plain).hoverFill(Look.wash2, on: index == step && looked == nil)
                            .accessibilityLabel("\(run?.title ?? "No run"), \(item.title), \(now?[index].label ?? "Not run yet")")
                    }
                    .frame(height: 38).overlay(alignment: .top) { Look.edge.frame(height: 1) }
                }
            }
            .type(12.5).animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: now?.map(\.label))
            if let step, !replaying {
                let shown = looked.map { ($0.0, $0.1[step]) } ?? run.flatMap { run in now.map { (run, $0[step]) } }
                StepDetail(step: journey.steps[step], index: step, run: shown?.0, result: shown?.1, isLast: looked == nil).padding(.top, 14)
            }
        }
    }

    private func heading(_ text: String) -> some View { Text(text).type(11, .semibold).foregroundStyle(Look.hint) }

    @ViewBuilder private func last(_ result: StepResult?) -> some View {
        let state = result?.state ?? .waiting
        HStack(spacing: 7) {
            StepDot(state: state)
            Text(result?.label ?? "Not run yet").type(11.5, .medium).lineLimit(1)
        }
        .foregroundStyle(state == .missing ? Look.red : state == .waiting ? Look.muted : result?.asExpected == true ? Look.ink : Look.warn)
        .padding(.leading, 12)
    }

    /// The step someone picked, or the first one that needs a look.
    private func chosen(_ results: [StepResult]?) -> Int? {
        if let step = work.journey.step, step < entry.journey.steps.count { return step }
        guard let results, results.allSatisfy(\.settled) else { return nil }
        return results.firstIndex { !$0.asExpected } ?? results.indices.last
    }

    private func select(_ step: Int, _ run: String? = nil) {
        work.journey.key = entry.key
        work.journey.step = step
        work.journey.cell = run
    }

    private func remove() {
        let key = entry.key, journey = entry.journey, data = data, state = state
        Task {
            do {
                try await data.save("journeys", key, Journey?.none, previous: journey)
                MacFleetWork.shared.journey = .init()
                state.say("Journey deleted") {
                    Task {
                        do { try await data.save("journeys", key, journey, previous: nil); MacFleetWork.shared.journey = .init(key: key) }
                        catch { state.say(error.localizedDescription) }
                    }
                }
            } catch { state.say(error.localizedDescription) }
        }
    }
}

private struct HoverFill: ViewModifier {
    let color: Color
    let on: Bool
    @State private var hovered = false
    func body(content: Content) -> some View { content.background(hovered ? color : on ? Look.selection : .clear).onHover { hovered = $0 } }
}
private extension View { func hoverFill(_ color: Color, on: Bool) -> some View { modifier(HoverFill(color: color, on: on)) } }

/// `.dt`
private struct StepDot: View {
    let state: StepResult.State
    private static let green = Look.dynamic(0x2B9F49, 0x2B9F49), orange = Look.dynamic(0xD98A00, 0xD98A00)

    var body: some View {
        ZStack {
            switch state {
            case .received, .uploadedLate:
                Circle().fill(Self.green)
                Image(systemName: "checkmark").font(.system(size: 8, weight: .semibold)).foregroundStyle(.white)
            case .many(let count), .few(let count):
                Circle().fill(Self.orange)
                Text("\(count)").foregroundStyle(.white)
            case .missing:
                Circle().strokeBorder(Look.red, lineWidth: 1.8)
                Text("!").foregroundStyle(Look.red)
            case .overdue, .sentLate:
                Circle().strokeBorder(Self.orange, lineWidth: 1.8)
                Text("!").foregroundStyle(Look.warn)
            case .unknown:
                Circle().strokeBorder(Look.hint, style: StrokeStyle(lineWidth: 1.5, dash: [3, 2.2]))
                Text("?").foregroundStyle(Look.hint)
            case .waiting: Circle().strokeBorder(Look.hint, lineWidth: 1.5)
            }
        }
        .font(.system(size: 10, weight: .bold)).frame(width: 17, height: 17)
    }
}

private struct StepDetail: View {
    @Environment(MacState.self) private var state
    let step: JourneyStep
    let index: Int
    let run: JourneyRun?
    let result: StepResult?
    let isLast: Bool

    var body: some View {
        RowBox {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(isLast ? "" : "\(run?.title ?? ""), ")\(step.title): \((result?.title ?? "Not run yet").lowercasedFirst)").fontWeight(.bold).frame(minHeight: 17.5)
                    Text(result?.detail ?? "Start a run of this project to see it here.").fleetLine().foregroundStyle(Look.muted).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 12) {
                    if let result, let message = result.messages.last {
                        Button("Open Email") { state.show(.inbox); state.open(message.id) }.buttonStyle(.mac(small: true))
                    } else if let result, isLast, [.missing, .overdue, .unknown].contains(result.state) {
                        Button("Find Missing Email…") { state.panel = .trace(step.template) }.buttonStyle(.mac(small: true))
                    }
                    Button("Edit Step…") { state.pop = .journeyStep(index) }.buttonStyle(.mac(small: true)).popAnchor(.journeyStep(index))
                }
            }
            HStack(spacing: 18) {
                Text("Template \(Text(step.template).font(.system(size: 11.5, weight: .medium, design: .monospaced)).foregroundStyle(Look.ink))").lineLimit(1)
                Text("Same project and run")
                Text(JourneyCheck.rule(step))
            }
            .fleetSmall().frame(minHeight: 17.5).foregroundStyle(Look.muted)
        }
    }
}

private extension String { var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() } }

struct MacStepPop: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state
    let index: Int
    @State private var title = ""
    @State private var problem: String?

    var body: some View {
        let entry = entry
        VStack(alignment: .leading, spacing: 0) {
            if let entry, index < entry.journey.steps.count {
                let step = entry.journey.steps[index]
                TextField("Step name", text: $title).textFieldStyle(.plain).type(14, .bold, tracking: -0.15).onSubmit { rename(entry) }.help("Rename this step")
                VStack(spacing: 7) {
                    row("Template") {
                        FleetSelect(title: "Template", options: names(entry.journey, step).map { ($0, $0) }, selection: bind(entry, \.template), fill: true)
                    }
                    row("Arrives") {
                        FleetSelect(title: "Arrives", options: choices([1, 2, 0], step.times).map { ($0, JourneyCheck.arrives($0)) }, selection: bind(entry, \.times), fill: true)
                    }
                    row("Within") {
                        FleetSelect(title: "Within", options: choices(JourneyCheck.limits, step.within).sorted().map { ($0, JourneyCheck.seconds($0)) }, selection: bind(entry, \.within), fill: true)
                    }
                }
                .padding(.top, 9)
                if let problem { Text(problem).fleetSmall().foregroundStyle(Look.warn).padding(.top, 8) }
                HStack {
                    Spacer(minLength: 0)
                    Button("Done") { rename(entry); state.pop = nil }.buttonStyle(.mac(primary: true)).keyboardShortcut(.defaultAction)
                }
                .padding(.top, 12)
                .onAppear { title = step.title }
            }
        }
        .padding(14).frame(width: 288)
        .background { Button("Close") { state.pop = nil }.keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true) }
    }

    private var entry: JourneyBook.Entry? {
        let all = JourneyBook(mailbox, data, now: .now).entries
        return all.first { $0.key == MacFleetWork.shared.journey.key } ?? all.first
    }

    private func row<Content: View>(_ name: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8) { Text(name).foregroundStyle(Look.muted).frame(width: 74, alignment: .leading); content() }
    }

    private func names(_ journey: Journey, _ step: JourneyStep) -> [String] {
        let known = data.templates.filter { $0.project == journey.project && !$0.suggested }.map(\.name)
        return Set(known + journey.steps.map(\.template) + [step.template]).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
    /// Keeps a value another reader chose, even if this menu wouldn't offer it.
    private func choices(_ usual: [Int], _ current: Int) -> [Int] { usual.contains(current) ? usual : usual + [current] }

    private func bind<Value: Equatable>(_ entry: JourneyBook.Entry, _ path: WritableKeyPath<JourneyStep, Value>) -> Binding<Value> {
        Binding { entry.journey.steps[index][keyPath: path] } set: { value in
            guard entry.journey.steps[index][keyPath: path] != value else { return }
            var next = entry.journey
            next.steps[index][keyPath: path] = value
            save(entry, next)
        }
    }

    private func rename(_ entry: JourneyBook.Entry) {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != entry.journey.steps[index].title else { return }
        var next = entry.journey
        next.steps[index].title = name
        save(entry, next)
    }

    private func save(_ entry: JourneyBook.Entry, _ next: Journey) {
        problem = nil
        Task {
            do { try await data.save("journeys", entry.key, next, previous: entry.journey) }
            catch { problem = error.localizedDescription; await data.refresh() }
        }
    }
}

struct MacNewJourneyPanel: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state
    @State private var name = ""
    @State private var runID = ""
    @State private var left = Set<String>()
    @State private var problem: String?
    @State private var saving = false
    @FocusState private var focused: Bool

    var body: some View {
        let book = JourneyBook(mailbox, data, now: .now), template = book.context.template
        let runs = book.runs.reversed().filter { run in run.messages.contains { !template($0).isEmpty } }
        let run = runs.first { $0.id == runID } ?? runs.first { passed($0, book) } ?? runs.first
        let drafts = run.map { JourneyCheck.drafts(from: $0, template: template) } ?? [], kept = drafts.filter { !left.contains($0.id) }
        let nameless = run.map { run in run.messages.filter { template($0).isEmpty }.count } ?? 0
        Panel(width: 470, top: 44) {
            FleetSheetHeader(title: "New journey", detail: "Start from a run that went well. Keep the emails you expect every time.")
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    TextField("Name", text: $name).macField(height: 27).focused($focused).onSubmit { create(run, kept) }
                    if let run { FleetSelect(title: "Run", options: runs.prefix(30).map { ($0.id, label($0, book)) }, selection: Binding { run.id } set: { runID = $0; left = [] }, height: 27) }
                }
                if drafts.isEmpty {
                    Text("No run in the inbox has emails with a template name. Add an X-Mailcatcher-Template header to your emails, or name their layouts in Templates.")
                        .foregroundStyle(Look.muted).fixedSize(horizontal: false, vertical: true)
                } else {
                    ViewThatFits(in: .vertical) { list(drafts); ScrollView { list(drafts) } }.frame(maxHeight: 340).fixedSize(horizontal: false, vertical: true)
                }
                if nameless > 0, !drafts.isEmpty {
                    Text("\(nameless == 1 ? "1 email has" : "\(nameless) emails have") no template name, so \(nameless == 1 ? "it" : "they") can’t be a step.").fleetSmall().foregroundStyle(Look.muted)
                }
                if let problem { Text(problem).fleetSmall().foregroundStyle(Look.warn) }
            }
            .padding(EdgeInsets(top: 0, leading: 18, bottom: 14, trailing: 18))
            FleetSheetFooter {
                Text("\(kept.count == 1 ? "1 email" : "\(kept.count) emails"), in this order").fleetSmall().foregroundStyle(Look.muted).frame(maxWidth: .infinity, alignment: .leading)
                Button("Cancel") { state.panel = nil }.buttonStyle(.mac).keyboardShortcut(.cancelAction)
                Button("Create") { create(run, kept) }.buttonStyle(.mac(primary: true)).keyboardShortcut(.defaultAction).disabled(trimmed.isEmpty || kept.isEmpty || saving)
            }
        }
        .onAppear { focused = true }
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func list(_ drafts: [JourneyCheck.Draft]) -> some View {
        VStack(spacing: 0) {
            ForEach(drafts) { draft in
                Toggle(isOn: Binding { !left.contains(draft.id) } set: { if $0 { left.remove(draft.id) } else { left.insert(draft.id) } }) {
                    HStack(spacing: 10) {
                        Text(draft.step.title).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        Text(draft.step.template).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Look.muted).lineLimit(1)
                    }
                    .frame(minHeight: 17.5)
                }
                .toggleStyle(FleetCheck()).padding(.horizontal, 11).padding(.vertical, 6)
                .overlay(alignment: .top) { if draft.id != drafts.first?.id { Look.edge.frame(height: 1).padding(.leading, 11) } }
            }
        }
        .background(Look.box, in: .rect(cornerRadius: 9))
    }

    private func passed(_ run: JourneyRun, _ book: JourneyBook) -> Bool {
        book.entries.contains { $0.journey.project == run.project && JourneyCheck.passed(book.results($0.journey, run)) }
    }

    private func label(_ run: JourneyRun, _ book: JourneyBook) -> String {
        let state = passed(run, book) ? "passed" : FleetStation.emails(run.messages.count)
        let several = Set(book.runs.map(\.project)).count > 1
        return several ? "\(mailbox.projectTitle(run.project)), \(run.title.lowercasedFirst), \(state)" : "\(run.title), \(state)"
    }

    private func create(_ run: JourneyRun?, _ kept: [JourneyCheck.Draft]) {
        guard let run, !trimmed.isEmpty, !kept.isEmpty, !saving else { return }
        let order = (data.library.items.journeys ?? [:]).values.filter { $0.project == run.project }.map(\.order).max().map { $0 + 1 } ?? 0
        let key = UUID().uuidString, journey = Journey(name: trimmed, project: run.project, order: order, steps: kept.map(\.step))
        saving = true; problem = nil
        Task {
            defer { saving = false }
            do {
                try await data.save("journeys", key, journey, previous: nil)
                MacFleetWork.shared.journey = .init(key: key)
                state.panel = nil
                state.say("Journey created")
            } catch { problem = error.localizedDescription }
        }
    }
}
#endif
