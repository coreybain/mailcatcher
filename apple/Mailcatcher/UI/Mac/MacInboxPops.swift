#if os(macOS)
import SwiftUI

/// The bottom row of a card.
private struct PopFooter<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View { HStack(spacing: 8) { content }.padding(.top, 12) }
}

private struct PopTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).type(14, .bold, tracking: -0.15).lineLimit(1).frame(height: 19).accessibilityAddTraits(.isHeader) }
}

// MARK: Smart folder

struct MacFolderPop: View {
    @Inbox private var inbox
    @FocusState private var naming: Bool

    var body: some View {
        @Bindable var ui = inbox.state.inbox
        let draft = ui.draft, editing = inbox.personal.folders.contains { $0.id == draft.id }, context = inbox.context
        let matches = inbox.all.filter { InboxRules.matches($0, draft, context) }, remembered = InboxRules.remembered(draft, context)
        VStack(alignment: .leading, spacing: 0) {
            PopTitle(editing ? "Edit smart folder" : "New smart folder")
            Group {
                if inbox.state.privacy && draft.search != nil { SecureField("Name", text: $ui.draft.name) } else { TextField("Name", text: $ui.draft.name) }
            }
            .focused($naming).macField(height: 25).padding(.top, 10).padding(.bottom, 10).onSubmit(save)
            HStack(spacing: 6) {
                Text("Match")
                InboxSelect(title: "Match all or any", options: [.init("all"), .init("any")], selection: Binding(get: { draft.any ? "any" : "all" }, set: { ui.draft.any = $0 == "any" }), fill: false, color: Look.muted)
                Text("of these")
            }
            .type(11.5).foregroundStyle(Look.muted).padding(.bottom, 8)
            VStack(spacing: 7) {
                ForEach(InboxRules.names, id: \.self) { rule in
                    HStack(spacing: 7) {
                        Text(rule).foregroundStyle(Look.muted).frame(width: 86, alignment: .leading)
                        InboxSelect(title: rule, options: options(rule), selection: Binding(get: { draft.rules[rule] ?? "Any" }, set: { ui.draft.rules[rule] = $0 == "Any" ? nil : $0 }))
                    }
                }
            }
            if !remembered.isEmpty {
                HStack(spacing: 4) { Text("Also"); Masked(remembered.joined(separator: ", ")).lineLimit(2) }.type(11.5).foregroundStyle(Look.muted).padding(.top, 9)
            }
            RowBox {
                Text(matches.count == 1 ? "1 email matches" : "\(matches.count) emails match").fontWeight(.bold).frame(height: 17.5)
                ForEach(matches.prefix(2)) { Text(inbox.subject($0)).type(11.5).foregroundStyle(Look.muted).lineLimit(1).frame(height: 15.5) }
            }
            .padding(.top, 11)
            PopFooter {
                Spacer(minLength: 0)
                Button("Cancel") { inbox.state.pop = nil }.buttonStyle(.mac).keyboardShortcut(.cancelAction)
                Button(editing ? "Save" : "Create", action: save).buttonStyle(.mac(primary: true)).disabled(name.isEmpty)
            }
        }
        .padding(14).frame(width: 326).onAppear { naming = true }
    }

    private var name: String { inbox.state.inbox.draft.name.trimmingCharacters(in: .whitespaces) }

    private func save() {
        guard !name.isEmpty else { return }
        var folder = inbox.state.inbox.draft
        folder.name = name
        if let index = inbox.personal.folders.firstIndex(where: { $0.id == folder.id }) { inbox.personal.folders[index] = folder } else { inbox.personal.folders.append(folder) }
        inbox.state.show(.folder(folder.id))
        inbox.state.inbox.gained = .folder(folder.id)
    }

    private func options(_ rule: String) -> [InboxSelect.Option] {
        let mailbox = inbox.mailbox, list: [InboxSelect.Option] = switch rule {
        case "Kind": ["Sign-in", "Quote", "Billing"].map { .init($0) }
        case "Environment": MailEnvironment.names.map { .init($0) }
        case "Checks": ["Has warnings", "Passed"].map { .init($0) }
        case "Project": inbox.projects.map { .init($0, mailbox.projectTitle($0)) }
        case "Workstation": mailbox.stations.map { .init($0) }
        default: ["Has a file", "Has a PDF"].map { .init($0) }
        }
        // Keep a value that no longer exists, so editing doesn't lose it.
        let kept = inbox.state.inbox.draft.rules[rule].map { value in list.contains { $0.value == value } ? [] : [InboxSelect.Option(value)] } ?? []
        return [.init("Any")] + list + kept
    }
}

// MARK: Star

struct MacStarPop: View {
    @Inbox private var inbox
    var body: some View {
        if let message = inbox.open, let star = inbox.personal.stars[message.id] {
            let personal = inbox.personal
            VStack(alignment: .leading, spacing: 0) {
                PopTitle("Starred")
                Text("Only you see your stars and notes.").type(11.5).foregroundStyle(Look.muted).padding(.top, 3).padding(.bottom, 9)
                if inbox.state.privacy {
                    RowBox { HStack(spacing: 7) { Image(systemName: "eye.slash").font(.system(size: 12)); Text("Note hidden") }.foregroundStyle(Look.muted) }
                } else {
                    TextField("Add a note", text: Binding(get: { star.note }, set: { personal.stars[message.id]?.note = String($0.prefix(500)) }), axis: .vertical)
                        .lineLimit(2...5).frame(minHeight: 34, alignment: .top).macField().accessibilityLabel("Note")
                }
                Text("Collections").type(11.5).foregroundStyle(Look.muted).frame(height: 15.5).padding(.top, 15).padding(.bottom, 6)
                Wrap(spacing: 6) {
                    ForEach(personal.collections, id: \.self) { name in
                        let on = star.collections.contains(name)
                        Button { toggle(name, message) } label: { Pill(text: name, symbol: on ? "checkmark" : "plus", color: on ? Look.blue : Look.muted, height: 23) }
                            .buttonStyle(.plain).accessibilityLabel(name).accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
                keeping(message).padding(.top, 11)
                PopFooter {
                    Button("Remove Star") { personal.stars[message.id] = nil; inbox.state.pop = nil }.buttonStyle(.macLink(13, color: Look.red))
                    Spacer(minLength: 0)
                    Button("Done") { inbox.state.pop = nil }.buttonStyle(.mac(primary: true)).keyboardShortcut(.cancelAction)
                }
            }
            .padding(14).frame(width: 292)
        }
    }

    @ViewBuilder private func keeping(_ message: Message) -> some View {
        let mailbox = inbox.mailbox, place = mailbox.relay == nil ? "this Mac" : "the relay"
        let expiry = try? (mailbox.relay == nil ? mailbox.nearby.status : mailbox.fleet.status)?.expiration(for: message)
        if mailbox.savedIDs.contains(message.id) {
            Text("Saved as an example, so it stays.").type(11.5).foregroundStyle(Look.muted)
        } else if let expiry {
            let soon = Calendar.current.isDateInToday(expiry)
            let day = soon ? "today at \(expiry.formatted(date: .omitted, time: .shortened))" : "on \(expiry.formatted(.dateTime.day().month(.wide)))"
            // The link sits in the sentence, so it wraps with it.
            Text("Leaves \(place) \(day). \(Text(link).fontWeight(.medium).foregroundStyle(Look.blue)) to keep it.").type(11.5).lineSpacing(1.5).foregroundStyle(Look.muted).fixedSize(horizontal: false, vertical: true)
                .environment(\.openURL, OpenURLAction { _ in inbox.saveExample(message, true); return .handled })
        }
    }

    private var link: AttributedString {
        var text = AttributedString("Save\u{A0}as\u{A0}Example")
        text.link = URL(string: "mailcatcher:save-example")
        return text
    }

    private func toggle(_ name: String, _ message: Message) {
        guard var star = inbox.personal.stars[message.id] else { return }
        if star.collections.contains(name) { star.collections.removeAll { $0 == name } } else { star.collections.append(name) }
        inbox.personal.stars[message.id] = star
    }
}

// MARK: Project suggestion

/// Assigns the suggested emails through the same preview, rules and Undo that
/// dragging mail onto a project uses.
struct MacAssignPop: View {
    @Inbox private var inbox
    @State private var draft: AssignmentDraft?
    @State private var problem: String?
    @State private var future = false
    @State private var reviewing = false

    var body: some View {
        if let suggestion = ProjectSuggestion.next(in: inbox.all, rules: inbox.mailbox.projectRules ?? [:], options: inbox.mailbox.projectOptions ?? [:], hidden: inbox.personal.hiddenSuggestions) {
            let mailbox = inbox.mailbox, project = mailbox.projectTitle(suggestion.project)
            let sender = draft?.preview.choices?.first { $0.scope == .sender }, choice = future ? sender : draft?.preview.choices?.first { $0.scope == .selected }
            let count = choice?.ids.count ?? suggestion.ids.count
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    InboxProjectIcon(project: suggestion.project, size: 32)
                    VStack(alignment: .leading, spacing: 0) {
                        PopTitle("Assign to \(project)")
                        HStack(spacing: 4) { Text("From"); Masked(suggestion.sender).lineLimit(1).truncationMode(.middle) }.type(11.5).foregroundStyle(Look.muted).frame(height: 17.5)
                    }
                }
                .padding(.bottom, 10)
                if reviewing { review(choice, suggestion) } else {
                    RowBox {
                        VStack(alignment: .leading, spacing: 0) {
                            Text("These \(count) emails").fontWeight(.bold).frame(height: 17.5)
                            Text("Already captured, in Unsorted").type(11.5).foregroundStyle(Look.muted).frame(height: 17.5)
                        }
                    }
                }
                Toggle(isOn: sender?.existing == true ? .constant(true) : $future) { Text("Automatically assign future matches").frame(maxWidth: .infinity, alignment: .leading) }
                    .toggleStyle(InboxSwitch()).disabled(sender?.allowsRule != true).padding(.horizontal, 2).padding(.top, 12)
                if let note = note(sender, choice) { Text(note).type(11.5).foregroundStyle(Look.warn).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 2).padding(.top, 6) }
                PopFooter {
                    Button { reviewing.toggle() } label: {
                        HStack(spacing: 3) {
                            if reviewing { Image(systemName: "chevron.left").font(.system(size: 9, weight: .bold)); Text("Back") }
                            else { Text("Review \(count) emails"); Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)) }
                        }
                    }
                    .buttonStyle(.macLink).disabled(draft == nil)
                    Spacer(minLength: 0)
                    Button("Cancel") { inbox.state.pop = nil }.buttonStyle(.mac).keyboardShortcut(.cancelAction)
                    Button("Assign \(count)") { if let draft, let choice { assign(draft, choice, suggestion) } }
                        .buttonStyle(.mac(primary: true)).keyboardShortcut(.defaultAction).disabled(choice == nil || count == 0 || inbox.commands.busy)
                }
            }
            .padding(14).frame(width: 384)
            .task(id: suggestion.ids) {
                do { draft = try await mailbox.previewAssignment(name: suggestion.project, ids: suggestion.ids); problem = nil }
                catch is CancellationError {} catch { problem = error.localizedDescription }
            }
        }
    }

    private func review(_ choice: AssignmentChoice?, _ suggestion: ProjectSuggestion) -> some View {
        let ids = Set(choice?.ids ?? suggestion.ids), times = Dictionary(uniqueKeysWithValues: inbox.all.map { ($0.id, $0) })
        let messages = choice.flatMap { draft?.matches($0) } ?? []
        return ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(messages.filter { ids.contains($0.id) }.enumerated()), id: \.element.id) { index, message in
                    HStack(spacing: 8) {
                        // A service can match mail this Mac hasn't loaded.
                        Text(times[message.id].map(inbox.subject) ?? (inbox.state.privacy ? "Email without a project" : message.subject.isEmpty ? "No subject" : message.subject)).lineLimit(1)
                        Spacer(minLength: 0)
                        if let known = times[message.id] { Text(InboxActions.when(known.capturedAt)).type(11.5).monospacedDigit().foregroundStyle(Look.muted) }
                    }
                    .padding(.horizontal, 11).frame(height: 29.5).overlay(alignment: .top) { if index > 0 { Look.edge.frame(height: 1).padding(.leading, 11) } }
                }
            }
        }
        .frame(height: min(196, CGFloat(messages.count) * 29.5)).background(Look.box, in: .rect(cornerRadius: 9)).clipShape(.rect(cornerRadius: 9))
    }

    private func note(_ sender: AssignmentChoice?, _ choice: AssignmentChoice?) -> String? {
        if let problem { return problem }
        if let conflict = sender?.conflict { return "A rule in \(inbox.mailbox.projectTitle(conflict)) already covers this sender." }
        let others = Set((choice.flatMap { draft?.matches($0) } ?? []).map(\.project)).subtracting(["Unsorted"]).sorted()
        return others.isEmpty ? nil : "Also moves mail from \(others.map(inbox.mailbox.projectTitle).joined(separator: ", "))."
    }

    private func assign(_ draft: AssignmentDraft, _ choice: AssignmentChoice, _ suggestion: ProjectSuggestion) {
        let state = inbox.state
        state.pop = nil
        if state.scope == .project("Unsorted"), choice.ids.contains(state.selection ?? "") { state.open(nil) }
        inbox.commands.confirm(draft, choice: choice, future: future, mailbox: inbox.mailbox)
        state.inbox.gained = .project(suggestion.project)
    }
}

// MARK: Environment

struct MacEnvironmentPop: View {
    @Inbox private var inbox
    @State private var problem: String?

    var body: some View {
        if let message = inbox.open {
            let data = inbox.data, environment = data.environment(of: message), saves = data.supports("library")
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    PopTitle(environment.name)
                    Spacer(minLength: 0)
                    Text(environment.confirmed ? "Set by you" : "Suggested").type(11.5).foregroundStyle(Look.muted)
                }
                Text(environment.reason).lineSpacing(1.5).foregroundStyle(Look.muted).fixedSize(horizontal: false, vertical: true).padding(.top, 5).padding(.bottom, 11)
                if environment.name == "Production" {
                    HStack(spacing: 7) { Image(systemName: "exclamationmark.triangle").font(.system(size: 13)); Text("The recipient may be a real person.") }
                        .frame(height: 18).foregroundStyle(Look.warn).padding(.bottom, 10)
                }
                HStack(spacing: 10) {
                    Text("Environment").foregroundStyle(Look.muted).frame(width: 78, alignment: .leading)
                    InboxSelect(title: "Environment", options: options(environment), selection: Binding(get: { environment.name }, set: { choose($0, message, environment) }))
                }
                .disabled(!saves).padding(.bottom, 9)
                HStack(spacing: 10) {
                    Text("Colour").foregroundStyle(Look.muted).frame(width: 78, alignment: .leading)
                    HStack(spacing: 7) {
                        ForEach(Array(MailEnvironment.palette.enumerated()), id: \.element) { index, code in swatch(code, index, environment) }
                    }
                }
                .disabled(!saves)
                if let problem { Text(problem).type(11.5).foregroundStyle(Look.warn).fixedSize(horizontal: false, vertical: true).padding(.top, 9) }
                PopFooter {
                    Text(saves ? "Also in Project Settings" : "Update the relay to change this").type(11.5).foregroundStyle(Look.muted)
                    Spacer(minLength: 0)
                    Button("Done") { inbox.state.pop = nil }.buttonStyle(.mac(primary: true)).keyboardShortcut(.cancelAction)
                }
            }
            .padding(14).frame(width: 324)
        }
    }

    private static let suggestion = "Use Suggestion"

    private func options(_ environment: MailEnvironment) -> [InboxSelect.Option] {
        var list = MailEnvironment.names.map { InboxSelect.Option($0) }
        if !MailEnvironment.names.contains(environment.name) { list.append(.init(environment.name)) }
        if environment.source == .correction { list.append(.init(Self.suggestion)) }
        return list
    }

    private func choose(_ name: String, _ message: Message, _ environment: MailEnvironment) {
        guard name != environment.name || environment.source != .correction else { return }
        save { try await inbox.data.correct(message, to: name == Self.suggestion ? nil : name) }
    }

    private func swatch(_ code: String, _ index: Int, _ environment: MailEnvironment) -> some View {
        let on = inbox.data.colorCode(of: environment.name) == code
        return Button { save { try await inbox.data.setColor(code, for: environment.name) } } label: {
            Circle().fill(Look.hex(code) ?? Look.muted).frame(width: 21, height: 21)
                .overlay { if on { Image(systemName: "checkmark").font(.system(size: 9.5, weight: .bold)).foregroundStyle(.white) } }.contentShape(.circle)
        }
        .buttonStyle(.plain).accessibilityLabel(["Blue", "Green", "Orange", "Red", "Purple", "Grey"][index]).accessibilityAddTraits(on ? .isSelected : [])
    }

    private func save(_ action: @escaping @MainActor () async throws -> Void) {
        problem = nil
        Task { do { try await action() } catch { problem = error.localizedDescription } }
    }
}

/// The filter button opens a real menu, so nothing is drawn here.
struct MacFilterPop: View {
    var body: some View { EmptyView() }
}
#endif
