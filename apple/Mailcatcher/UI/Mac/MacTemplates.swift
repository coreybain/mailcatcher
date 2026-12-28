#if os(macOS)
import SwiftUI

struct MacTemplates: View {
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state

    var body: some View {
        if let template = data.templates.first(where: { $0.id == state.template }) { TemplateHistory(template: template).id(template.id) }
        else { TemplateLibrary() }
    }
}

private struct TemplateLibrary: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state
    @State private var project: String?

    var body: some View {
        let shown = sorted.filter { (project == nil || $0.project == project) && !$0.history.isEmpty }
        let named = shown.filter { !$0.suggested }, suggested = shown.filter(\.suggested)
        VStack(spacing: 0) {
            WideHeader(title: "Templates") { projectMenu }
            if shown.isEmpty { empty } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        grid(named) { TemplateCard(template: $0) }
                        if !suggested.isEmpty {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("Suggested").fontWeight(.bold).accessibilityAddTraits(.isHeader)
                                Text("Matched by layout. Name one to start its history.").fleetSmall().foregroundStyle(Look.muted)
                            }
                            .padding(.top, named.isEmpty ? 0 : 20).padding(.bottom, 9)
                            grid(suggested) { template in
                                VStack(alignment: .leading, spacing: 6) {
                                    TemplateCard(template: template)
                                    Button("Name…") { state.pop = .templateName(template.id) }.buttonStyle(.mac(small: true)).popAnchor(.templateName(template.id))
                                }
                            }
                        }
                    }
                    .padding(EdgeInsets(top: 16, leading: 18, bottom: 24, trailing: 18))
                }
            }
        }
    }

    private func grid<Card: View>(_ templates: [MailTemplate], @ViewBuilder _ card: @escaping (MailTemplate) -> Card) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 15, alignment: .top)], alignment: .leading, spacing: 16) {
            ForEach(templates) { card($0) }
        }
    }

    /// Projects in the sidebar's order, then the names.
    private var sorted: [MailTemplate] {
        let order = Dictionary(mailbox.sidebarProjects.enumerated().map { ($1, $0) }) { a, _ in a }
        return data.templates.sorted {
            let a = order[$0.project] ?? .max, b = order[$1.project] ?? .max
            return a == b ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : a < b
        }
    }

    @ViewBuilder private var projectMenu: some View {
        let projects = Set(data.templates.map(\.project)).sorted { mailbox.projectTitle($0).localizedStandardCompare(mailbox.projectTitle($1)) == .orderedAscending }
        if projects.count > 1 {
            Menu {
                Picker("Project", selection: $project) {
                    Text("All Projects").tag(String?.none)
                    ForEach(projects, id: \.self) { Text(mailbox.projectTitle($0)).tag(String?.some($0)) }
                }.pickerStyle(.inline).labelsHidden()
            } label: { Text(project.map(mailbox.projectTitle) ?? "All projects").type(13).foregroundStyle(Look.muted) }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().accessibilityLabel("Project")
        }
    }

    @ViewBuilder private var empty: some View {
        if data.status != nil, !data.supports("templates") {
            FleetEmpty(symbol: "square.3.layers.3d", title: "Template history needs an update", detail: "Update the \(mailbox.relay == nil ? "listener on this Mac" : "relay") to keep the versions of each email your apps send.") {}
        } else if let problem = data.problem {
            FleetEmpty(symbol: "exclamationmark.triangle", title: "Couldn’t load templates", detail: problem) { Button("Try Again") { Task { await data.refresh() } }.buttonStyle(.mac) }
        } else {
            FleetEmpty(symbol: "square.3.layers.3d", title: "No templates yet", detail: "Send an email to Mailcatcher. Emails with the same design share a template, and each change becomes a version.") {}
        }
    }
}

/// One email drawn small, at the mock-up's 560 points wide.
private struct TemplatePicture: View {
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state
    let template: MailTemplate
    let version: Int
    let scale: CGFloat
    let height: CGFloat
    private let studio = FleetThumbnails.shared

    var body: some View {
        // The newest capture can change without a new version.
        let kept = template.versions.first { $0.number == version }?.messageId ?? "", source = MacData.source(template, version), key = source + "\n" + kept
        Color.white.frame(height: height)
            .overlay(alignment: .topLeading) {
                if let picture = studio.pictures[FleetThumbnails.key(key, scale, state.privacy)] {
                    Image(nsImage: picture).resizable().interpolation(.high)
                        .frame(width: FleetThumbnails.size.width * scale, height: FleetThumbnails.size.height * scale).transition(.opacity)
                }
            }
            .clipShape(.rect(cornerRadius: 9))
            .onAppear { load(key, source) }.onChange(of: state.privacy) { load(key, source) }.onChange(of: key) { load(key, source) }
            .accessibilityHidden(true)
    }

    private func load(_ key: String, _ source: String) {
        let data = data
        studio.request(key, scale: scale, privacy: state.privacy) { try await data.load(source) }
    }
}

private struct CardFrame: ViewModifier {
    var hovered: Bool
    var picked = false
    func body(content: Content) -> some View {
        content
            .overlay {
                let width: CGFloat = picked ? 2.5 : hovered ? 2 : 1
                RoundedRectangle(cornerRadius: 9 + width / 2).stroke(picked || hovered ? Look.accent : Look.edge, lineWidth: width).padding(-width / 2)
            }
            .background { RoundedRectangle(cornerRadius: 9).fill(.white).shadow(color: .black.opacity(hovered ? 0.13 : 0.06), radius: hovered ? 8 : 3, y: hovered ? 6 : 2) }
            .calm(.easeInOut(duration: 0.15), value: hovered).calm(.easeInOut(duration: 0.15), value: picked)
    }
}

private struct TemplateCard: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacState.self) private var state
    let template: MailTemplate
    @State private var hovered = false

    var body: some View {
        Button { state.picks = []; state.template = template.id } label: {
            VStack(alignment: .leading, spacing: 0) {
                TemplatePicture(template: template, version: template.history.first?.number ?? 1, scale: 0.3, height: 124).modifier(CardFrame(hovered: hovered))
                HStack(spacing: 6) {
                    InboxProjectIcon(project: template.project, size: 14)
                    // A suggestion's name comes from a subject.
                    if template.suggested { Masked(template.name).allowsHitTesting(false) } else { Text(template.name) }
                }
                .type(12.5, .semibold).lineLimit(1).frame(minHeight: 16.9).padding(.top, 7)
                Text(versions).fleetSmall().foregroundStyle(Look.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
        }
        .buttonStyle(.plain).onHover { hovered = $0 }
        .accessibilityLabel("\(state.privacy && template.suggested ? "Suggested template" : template.name), \(mailbox.projectTitle(template.project)), \(versions)")
    }
    private var versions: String { template.history.count == 1 ? "1 version" : "\(template.history.count) versions" }
}

private struct TemplateHistory: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state
    let template: MailTemplate

    var body: some View {
        let history = template.history, picks = state.picks.filter { pick in history.contains { $0.number == pick } }
        VStack(spacing: 0) {
            WideHeader(title: state.privacy && template.suggested ? "Suggested template" : template.name, back: { state.template = nil; state.picks = [] }) {
                Text("\(mailbox.projectTitle(template.project)), \(history.count == 1 ? "1 version" : "\(history.count) versions")").foregroundStyle(Look.muted).lineLimit(1)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("Versions").fontWeight(.bold).frame(minHeight: 17.5).accessibilityAddTraits(.isHeader)
                        Spacer()
                        if history.count > 1 { Text("Pick two to compare").fleetSmall().foregroundStyle(Look.muted) }
                    }
                    .padding(.bottom, 8)
                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: 11) {
                            ForEach(history) { VersionCard(template: template, version: $0, order: picks.firstIndex(of: $0.number)) { pick($0) } }
                        }
                        .padding(EdgeInsets(top: 4, leading: 3, bottom: 10, trailing: 3))
                    }
                    .scrollIndicators(.never).frame(height: 181.5)
                    HStack(spacing: 8) { actions(picks) }.frame(minHeight: 27, alignment: .leading).padding(.top, 8).padding(.bottom, 14)
                    Text("Size and warnings").fontWeight(.bold).frame(minHeight: 17.5).accessibilityAddTraits(.isHeader)
                    SizeChart(versions: Array(history.prefix(7).reversed())).frame(maxWidth: 660).padding(.top, 6)
                }
                .padding(EdgeInsets(top: 16, leading: 18, bottom: 24, trailing: 18))
            }
        }
    }

    private func pick(_ number: Int) {
        state.picks = state.picks.contains(number) ? state.picks.filter { $0 != number } : Array((state.picks + [number]).suffix(2))
    }

    @ViewBuilder private func actions(_ picks: [Int]) -> some View {
        if picks.count == 2, let low = picks.min(), let high = picks.max() {
            Button("Compare Version \(low) and \(high)") {
                state.compare = CompareRequest(before: MacData.source(template, low), after: MacData.source(template, high),
                                               title: state.privacy && template.suggested ? "Suggested template" : template.name, template: template.id)
            }.buttonStyle(.mac(primary: true))
        } else if let number = picks.first {
            Button("Open Email") { open(number) }.buttonStyle(.mac)
            Button("Not This Template") { remove(number) }.buttonStyle(.mac)
        }
    }

    /// The capture itself while the inbox has it, or the copy its version keeps.
    private func open(_ number: Int) {
        guard let version = template.versions.first(where: { $0.number == number }) else { return }
        let live = mailbox.messages.contains { $0.id == version.messageId }
        if live { state.show(.inbox) }
        state.open(live ? version.messageId : MacData.source(template, number))
    }

    private func remove(_ number: Int) {
        let id = template.id, data = data, state = state
        state.picks = []
        Task {
            do {
                try await data.editTemplate(id, .exclude(number))
                state.say("Version \(number) removed from this template") {
                    Task {
                        do { try await data.editTemplate(id, .include(number)) }
                        catch { state.say(error.localizedDescription) }
                    }
                }
            } catch { state.say(error.localizedDescription) }
        }
    }
}

private struct VersionCard: View {
    let template: MailTemplate
    let version: MailTemplate.Version
    let order: Int?
    let pick: (Int) -> Void
    @State private var hovered = false

    var body: some View {
        Button { pick(version.number) } label: {
            VStack(alignment: .leading, spacing: 0) {
                TemplatePicture(template: template, version: version.number, scale: 0.2, height: 128).modifier(CardFrame(hovered: hovered, picked: order != nil))
                    .overlay(alignment: .topTrailing) {
                        if let order {
                            Text("\(order + 1)").type(11, .bold).foregroundStyle(.white).frame(width: 18, height: 18).background(Look.accent, in: .circle).padding(6)
                        }
                    }
                Text("Version \(String(version.number))").type(12.5, .semibold).frame(minHeight: 16.9).padding(.top, 7)
                Text(Self.day(version.firstSeen)).fleetSmall().foregroundStyle(Look.muted)
            }
            .frame(width: 112, alignment: .leading).lineLimit(1).contentShape(.rect)
        }
        .buttonStyle(.plain).onHover { hovered = $0 }
        .accessibilityLabel("Version \(version.number), \(Self.day(version.firstSeen)), \(FleetStation.bytes(Int64(version.size)))").accessibilityAddTraits(order == nil ? [] : .isSelected)
    }

    static func day(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return "Today, \(date.formatted(.dateTime.hour(.defaultDigits(amPM: .omitted)).minute()))" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }
}

/// Size of each version over time, with its warnings underneath.
private struct SizeChart: View {
    let versions: [MailTemplate.Version]

    var body: some View {
        let sizes = versions.map { Double($0.size) / 1000 }, low = sizes.min() ?? 0, spread = max(6, (sizes.max() ?? 0) - low)
        GeometryReader { area in
            let k = area.size.width / 600
            let points = sizes.enumerated().map { CGPoint(x: (26 + Double($0.offset) * 88) * k, y: (88 - ($0.element - low) / spread * 50) * k) }
            ZStack(alignment: .topLeading) {
                Path { path in for y in [96.0, 66, 36] { path.move(to: CGPoint(x: 26 * k, y: y * k)); path.addLine(to: CGPoint(x: 574 * k, y: y * k)) } }.stroke(Look.edge, lineWidth: k)
                Path { $0.addLines(points) }.stroke(Look.accent, style: StrokeStyle(lineWidth: 2.2 * k, lineJoin: .round))
                ForEach(Array(versions.enumerated()), id: \.element.id) { index, version in
                    let point = points[index]
                    Circle().fill(Look.accent).overlay { Circle().stroke(Look.base, lineWidth: 2 * k) }.frame(width: 8 * k, height: 8 * k).position(point)
                    Text(size(version)).foregroundStyle(Look.ink).position(x: point.x, y: point.y - 14 * k)
                    Text("v\(String(version.number))").position(x: point.x, y: 110 * k)
                    if version.warnings > 0 { Text(warnings(version)).foregroundStyle(Look.warn).position(x: point.x, y: 126 * k) }
                }
            }
            .font(.system(size: 11 * k)).foregroundStyle(Look.muted).lineLimit(1).fixedSize(horizontal: false, vertical: false)
        }
        .aspectRatio(600 / 138, contentMode: .fit)
        .accessibilityElement().accessibilityLabel("Size and warnings").accessibilityValue(versions.map { "Version \($0.number), \(size($0)), \(warnings($0))" }.joined(separator: ". "))
    }

    private func size(_ version: MailTemplate.Version) -> String { version.size >= 1_000_000 ? FleetStation.bytes(Int64(version.size)) : "\(max(1, Int((Double(version.size) / 1000).rounded()))) KB" }
    private func warnings(_ version: MailTemplate.Version) -> String {
        version.warnings == 1 ? "1 warning" : "\(version.warnings) warnings"
    }
}

struct MacTemplateNamePop: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state
    let id: String
    @State private var name = ""
    @State private var problem: String?
    @State private var saving = false
    @FocusState private var focused: Bool

    var body: some View {
        let count = template?.history.reduce(0) { $0 + $1.captures } ?? 0
        VStack(alignment: .leading, spacing: 0) {
            Text("Name this template").type(14, .bold, tracking: -0.15).frame(minHeight: 18.9).padding(.bottom, 3)
            Text("\(count == 1 ? "1 email matches" : "\(count) emails match") its layout. New matches will join its history.")
                .fleetSmall().foregroundStyle(Look.muted).fixedSize(horizontal: false, vertical: true).padding(.bottom, 9)
            TextField("Template name", text: $name).labelsHidden().macField().font(.system(size: 12.5, design: .monospaced)).focused($focused).onSubmit(save)
            if let problem { Text(problem).fleetSmall().foregroundStyle(Look.warn).padding(.top, 7) }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Cancel") { state.pop = nil }.buttonStyle(.mac).keyboardShortcut(.cancelAction)
                Button("Save", action: save).buttonStyle(.mac(primary: true)).disabled(trimmed.isEmpty || saving)
            }
            .padding(.top, 12)
        }
        .padding(14).frame(width: 290)
        .onAppear {
            if let template { name = state.privacy ? "" : Self.suggestion(template.name, project: mailbox.projectTitle(template.project)) }
            focused = true
        }
    }

    private var template: MailTemplate? { data.templates.first { $0.id == id } }
    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func save() {
        guard !trimmed.isEmpty, !saving else { return }
        saving = true; problem = nil
        Task {
            defer { saving = false }
            do { try await data.editTemplate(id, .name(trimmed)); state.pop = nil }
            catch { problem = error.localizedDescription }
        }
    }

    /// "Reset your password" becomes "reset-password".
    static func suggestion(_ subject: String, project: String) -> String {
        let skip = Set(["a", "an", "the", "to", "your", "you", "my", "our", "is", "are", "was", "has", "for", "from", "of", "in", "on", "and", "we"] + project.lowercased().split(separator: " ").map(String.init))
        let words = subject.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { word in !skip.contains(word) && !word.contains { $0.isNumber } }
        return words.prefix(4).joined(separator: "-")
    }
}
#endif
