#if os(macOS)
import SwiftUI
import WebKit

/// Where fix requests are kept. The relay when paired, or this Mac's listener.
protocol FixDesk: Sendable {
    func listFixes() async throws -> FixList
    func addFix(_ fix: FixRequest) async throws -> SavedFix
    func noteFix(_ id: String, sent: String, thread: String?) async throws
    func removeFix(_ id: String) async throws
}

struct FixList: Decodable, Sendable {
    var fixes: [FixRequest]?
    /// The relay's address for Claude and ChatGPT on the web, when it's on.
    var connector: String?
}

/// The service adds words to search the code for.
struct SavedFix: Decodable, Sendable {
    let fix: FixRequest
    let search: [String]
    init(_ fix: FixRequest, search: [String] = []) { self.fix = fix; self.search = search }
    init(from decoder: Decoder) throws {
        struct Extra: Decodable { let search: [String]? }
        fix = try FixRequest(from: decoder)
        search = try Extra(from: decoder).search ?? []
    }
}

extension Client: FixDesk {
    func listFixes() async throws -> FixList { try await request(["fixes"]) }
    func addFix(_ fix: FixRequest) async throws -> SavedFix {
        var fix = fix
        fix.email.capturedAt = nil // The service knows when it captured this.
        return try await request(["fixes"], "POST", body: JSONEncoder().encode(fix))
    }
    func noteFix(_ id: String, sent: String, thread: String?) async throws { _ = try await updateFix(id, sent: sent, thread: thread) }
    func removeFix(_ id: String) async throws { try await deleteFix(id) }
}

/// One choice waiting to be sent.
struct FixDraft: Equatable {
    let message: Message
    let part: PickedPart
    /// Where the part is inside the canvas view, for the card.
    let place: CGRect
    var picture: Data?
    var recipient: Bool
    var facts: FixRequest
    /// The words a picture would show, to check them before it goes.
    var shown = ""

    /// Why the picture stays here, or nil when it goes.
    var pictureStays: String? {
        guard picture != nil else { return "Not taken" }
        let rules = Redactor(message)
        if rules.showsSecret(shown) { return "Left out. It shows a key, card or password" }
        return !recipient && rules.showsRecipient(shown) ? "Left out. It shows the recipient" : nil
    }

    /// Exactly what goes, once a comment is added.
    var request: FixRequest {
        var out = facts.prepared(recipient: recipient, for: message)
        out.picture = pictureStays == nil ? picture : nil
        return out
    }
}

/// Everything Mailcatcher shares with AI tools, and whether it may.
@MainActor @Observable
final class MacAgents {
    static let shared: MacAgents = {
        #if DEBUG
        if ProcessInfo.processInfo.environment["MAILCATCHER_SCENE"] != nil { return MacAgents(secrets: MemorySecrets(), defaults: UserDefaults(suiteName: "Mailcatcher.scene")!) }
        #endif
        return MacAgents(secrets: KeychainSecrets())
    }()

    enum Target: String, CaseIterable, Identifiable, Sendable {
        case t3, claude, codex, any, copy
        var id: String { rawValue }
        var title: String {
            switch self { case .t3: "T3 Code"; case .claude: "Claude Code"; case .codex: "Codex"; case .any: "Any Connected Agent"; case .copy: "Copy as Text" }
        }
        var tool: AgentTool? { self == .claude ? .claude : self == .codex ? .codex : nil }
    }

    @ObservationIgnored let secrets: any SecretStore
    @ObservationIgnored let defaults: UserDefaults
    /// Tests and scenes replace these.
    @ObservationIgnored var desk: (any FixDesk)?
    @ObservationIgnored var answerer: ((String) async throws -> AskReply)?

    init(secrets: any SecretStore, defaults: UserDefaults = .standard) {
        self.secrets = secrets
        self.defaults = defaults
        askOn = defaults.bool(forKey: "mac.ask.on")
        askCloud = defaults.bool(forKey: "mac.ask.cloud")
        provider = AskProvider(rawValue: defaults.string(forKey: "mac.ask.provider") ?? "") ?? .anthropic
    }

    // MARK: Choosing and the card

    var comment = ""
    var draft: FixDraft?
    var sending = false
    var problem: String?
    /// The card's list of everything that goes.
    var detailed = false
    /// Set to open Settings on the Agents page.
    var wantsSettings = false

    func available(_ data: MacData) -> Bool { desk != nil || data.supports("fixes") }
    private func desk(_ data: MacData) throws -> any FixDesk {
        guard let desk = desk ?? data.client else { throw AgentError.failed("Connect to an inbox first.") }
        return desk
    }

    func begin(_ message: Message, _ state: MacState) {
        guard !state.privacy else { return state.say("Turn off Privacy Mode to send part of an email.") }
        guard !message.html.isEmpty || message.size > 0 else { return }
        if state.place != .mail || state.selection != message.id || state.compare != nil { state.open(message.id) }
        if draft?.message.id != message.id { comment = "" }
        draft = nil; problem = nil
        state.format = .preview
        state.view.inbox = false
        state.marks = []; state.finding = nil; state.change = nil
        state.pop = nil
        state.fixing = true
    }

    func stop(_ state: MacState) {
        state.fixing = false
        if state.pop == .fix { state.pop = nil }
        state.canvas.clearPick()
        draft = nil; comment = ""; problem = nil
    }

    /// Closes the card and lets the person choose again. Their words stay.
    func again(_ state: MacState) {
        guard !sending else { return }
        state.pop = nil; draft = nil; problem = nil
        state.canvas.clearPick()
    }

    func picked(_ part: PickedPart, _ message: Message, _ state: MacState, _ data: MacData) async {
        guard state.fixing, !state.privacy, let place = await state.canvas.place(part.rect) else { return }
        let environment = data.environment(of: message).name
        var facts = FixRequest(comment: "", email: .init(messageId: message.id), view: .init(width: state.canvas.pageWidth, look: "light", images: true, zoom: 100),
                               selection: .init(part))
        if state.view.on {
            facts.view.look = state.view.look == .dark ? "dark" : "light"
            facts.view.images = state.view.images
            facts.view.zoom = state.view.zoom
        }
        let template = data.template(for: message), version = template?.versions.first { $0.messageId == message.id }?.number
        facts.email.project = message.project
        facts.email.subject = message.subject
        facts.email.from = message.from
        facts.email.to = message.to
        facts.email.capturedAt = message.capturedAt
        facts.email.workstation = message.workstation
        facts.email.environment = environment
        facts.email.run = message.run.isEmpty ? nil : message.run
        facts.email.runName = message.runName
        facts.email.runNumber = message.runNumber
        facts.email.template = message.template.isEmpty ? template?.name : message.template
        facts.email.version = version
        facts.email.tags = message.tags
        facts.email.links = message.links
        facts.email.findings = message.issues.filter { facts.selection.covers($0.path) }
        if let template, let version, let before = template.history.first(where: { $0.number < version }),
           let list = try? await data.changes(message.id, since: MacData.source(template, before.number)) {
            facts.email.changes = Array(list.changes.filter { facts.selection.covers($0.path) || facts.selection.covers($0.beforePath) }.prefix(40))
        }
        let words = await state.canvas.words(in: part.rect, margin: 24)
        // The service takes 6 MB for the whole request, and base64 adds a third.
        var picture = await state.canvas.picture(of: part.rect)
        if (picture?.count ?? 0) > 3_500_000 { picture = await state.canvas.picture(of: part.rect, scale: 1) }
        if (picture?.count ?? 0) > 3_500_000 { picture = nil }
        guard state.fixing, state.selection == message.id, state.canvas.picked == part else { return }
        draft = FixDraft(message: message, part: part, place: place, picture: picture, recipient: environment != "Production", facts: facts, shown: words)
        problem = nil
        state.pop = .fix
    }

    // MARK: Destinations

    private(set) var grant: AgentGrant?
    private(set) var projects: [T3Code.Project] = []
    private(set) var connecting = false
    private(set) var tools: [AgentTool: URL] = [:]
    private(set) var added: Set<AgentTool> = []
    @ObservationIgnored private var ready = false
    @ObservationIgnored private var signIn: Task<Void, Never>?
    @ObservationIgnored private var t3: T3Code?

    /// Reads saved connections the first time something needs them.
    func prepare() {
        guard !ready else { return }
        ready = true
        if let data = try? secrets.read("t3"), let saved = try? JSONDecoder().decode(AgentGrant.self, from: data) { use(saved) }
        find()
    }

    func find() {
        tools = Dictionary(uniqueKeysWithValues: AgentTool.allCases.compactMap { tool in tool.find().map { (tool, $0) } })
        added = AgentFile.read() == nil ? [] : Set(AgentTool.allCases.filter { defaults.bool(forKey: "mac.agents.added." + $0.rawValue) })
    }

    #if DEBUG
    /// Tests swap the server behind a connection.
    func pretendToBe(_ grant: AgentGrant) { let known = projects; use(grant); projects = known }
    func pretend(grant: AgentGrant?, projects: [T3Code.Project], tools: [AgentTool: URL], added: Set<AgentTool>, fixes: [FixRequest] = []) {
        // No client, so a scene can never reach a real T3 Code.
        ready = true; use(grant); t3 = nil; self.projects = projects; self.tools = tools; self.added = added; self.fixes = fixes
    }
    #endif

    private func use(_ grant: AgentGrant?) {
        self.grant = grant
        t3 = grant.map { T3Code(MCPClient($0)) }
        if grant == nil { projects = [] }
    }

    func connected(_ target: Target) -> Bool {
        switch target {
        case .t3: grant?.live == true
        case .claude: tools[.claude] != nil && added.contains(.claude)
        case .codex: tools[.codex] != nil && added.contains(.codex)
        case .any, .copy: true
        }
    }
    var nothingConnected: Bool { !connected(.t3) && !connected(.claude) && !connected(.codex) }

    /// The last choice for this project, or the first agent that's ready.
    func target(for project: String) -> Target {
        _ = choices
        if let saved = saved("targets")[project].flatMap(Target.init) { return saved }
        return [.t3, .claude, .codex].first(where: connected) ?? .t3
    }
    func choose(_ target: Target, for project: String) { save("targets", project, target.rawValue); problem = nil }

    /// T3 Code's project for one of Mailcatcher's, chosen once.
    func t3Project(for project: String) -> T3Code.Project? {
        _ = choices
        if let id = saved("t3")[project], let known = projects.first(where: { $0.id == id }) { return known }
        func flat(_ name: String) -> String { name.lowercased().filter { $0.isLetter || $0.isNumber } }
        return projects.first { flat($0.title) == flat(project) } ?? (projects.count == 1 ? projects.first : nil)
    }
    func choose(_ t3: T3Code.Project, for project: String) { save("t3", project, t3.id); choose(.t3, for: project) }

    private var choices = 0
    private func saved(_ name: String) -> [String: String] { defaults.dictionary(forKey: "mac.fix." + name) as? [String: String] ?? [:] }
    private func save(_ name: String, _ key: String, _ value: String?) {
        var all = saved(name)
        all[key] = value
        defaults.set(all, forKey: "mac.fix." + name)
        choices += 1
    }

    func loadProjects() async {
        guard connected(.t3), let t3 else { return }
        do { projects = try await t3.projects() } catch { if !(error is CancellationError) { note(error) } }
    }

    private func note(_ error: any Error) {
        if error as? AgentError == .signInAgain { forgetT3() }
        problem = error.localizedDescription
    }

    func connectT3(_ address: String) {
        guard !connecting else { return }
        problem = nil
        connecting = true
        signIn = Task {
            defer { connecting = false }
            do {
                let grant = try await AgentSignIn(origin: AgentOrigin(address)).run { url in _ = await MainActor.run { NSWorkspace.shared.open(url) } }
                try secrets.write(JSONEncoder().encode(grant), "t3")
                use(grant)
                NSApp.activate()
                await loadProjects()
            } catch is CancellationError {
            } catch { problem = error.localizedDescription }
        }
    }
    func cancelSignIn() { signIn?.cancel() }

    private func forgetT3() { try? secrets.erase("t3"); use(nil) }

    func disconnectT3() async {
        guard let grant else { return }
        forgetT3()
        await AgentSignIn.revoke(grant)
    }

    static var mcatch: String { Bundle.main.bundleURL.appending(path: "Contents/Helpers/mcatch").path }

    /// Makes the connection file first, so the tools work as soon as they start.
    func addTools(_ tool: AgentTool, _ data: MacData) async throws {
        guard let binary = tools[tool] else { return }
        let fresh = AgentFile.read() == nil
        if fresh {
            guard let client = data.client, data.supports("fixes") else { throw AgentError.failed("Connect to an inbox that supports fix requests first.") }
            let token = try await client.agentAccess(name: "Agents on " + Listener.computerName)
            try AgentFile.write(Client(server: client.base.absoluteString, token: token))
        }
        do { try await tool.run(binary, tool.adding(Self.mcatch)) }
        catch {
            if fresh { await dropAccess() }
            throw error
        }
        defaults.set(true, forKey: "mac.agents.added." + tool.rawValue)
        find()
    }

    func removeTools(_ tool: AgentTool) async throws {
        // Access ends even when the tool can't remove its entry, or already had.
        var failure: (any Error)?
        if let binary = tools[tool] { do { try await tool.run(binary, tool.removing) } catch { failure = error } }
        defaults.removeObject(forKey: "mac.agents.added." + tool.rawValue)
        added.remove(tool)
        if added.isEmpty { await dropAccess() }
        find()
        if let failure { throw failure }
    }

    /// Ends the token at the service, then removes the file either way.
    private func dropAccess() async {
        if let client = AgentFile.read() { let _: Client.Ignored? = try? await client.request(["fixes", "access"], "DELETE") }
        try? AgentFile.remove()
    }

    // MARK: Sending

    func send(_ state: MacState, _ data: MacData, _ personal: MacPersonal) async {
        guard let draft, !sending else { return }
        let words = comment.trimmingCharacters(in: .whitespacesAndNewlines), project = draft.message.project, target = target(for: project)
        guard !words.isEmpty || !connected(target) else { return }
        guard words.utf8.count <= 4000 else { return problem = "Keep this under 4,000 characters." }
        guard connected(target) else { wantsSettings = true; return }
        guard !state.privacy else { return problem = "Turn off Privacy Mode to send part of an email." }
        var fix = draft.request
        fix.comment = words
        fix.sent = target == .any ? nil : target == .copy ? "copied" : target.rawValue

        var folder: URL?
        if target.tool != nil {
            folder = personal.folderFor[project].map { URL(filePath: $0, directoryHint: .isDirectory) } ?? Self.askFolder(project)
            guard let folder else { return }
            personal.folderFor[project] = folder.path
        }
        if target == .t3, t3Project(for: project) == nil { return problem = "Choose a T3 Code project first." }

        sending = true; problem = nil
        defer { sending = false }
        var kept: String?
        do {
            let desk = try desk(data), saved = try await desk.addFix(fix)
            kept = saved.fix.id
            fix.id = saved.fix.id
            var done = "Saved for your agents", open: (@MainActor () -> Void)?
            let text = FixMessage.text(fix, search: saved.search, mark: FixMessage.newMark(), command: target.tool == nil ? "mcatch" : AgentTool.shown([Self.mcatch]))
            switch target {
            case .t3:
                guard let t3, let place = t3Project(for: project) else { throw AgentError.signInAgain }
                let thread = try await t3.launch(place.id, title: FixMessage.title(fix), message: text, request: fix.id)
                save("t3", project, place.id)
                save("threads", fix.id, thread.id)
                try? await desk.noteFix(fix.id, sent: "t3", thread: thread.link?.absoluteString ?? thread.id)
                done = "Sent to T3 Code"
                if let link = thread.link { open = { NSWorkspace.shared.open(link) } }
            case .claude, .codex:
                guard let tool = target.tool, let binary = tools[tool], let folder else { return }
                try await AgentTerminal.open(AgentTerminal.prepare(binary, in: folder, prompt: text))
                done = "Opened \(tool.title) in Terminal"
            case .copy:
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                done = "Request copied"
            case .any: break
            }
            choose(target, for: project)
            stop(state)
            // The toast's one button says Undo unless it is given a name.
            if let open { state.say(done, action: "Open", undo: open) } else { state.say(done) }
            await refresh(data)
        } catch {
            // Keep the saved request when it may have arrived. Otherwise a
            // second try would leave two.
            if let kept, error as? AgentError != .noAnswer { try? await desk(data).removeFix(kept) }
            note(error)
        }
    }

    static func askFolder(_ project: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.message = "Choose the folder with the code for \(project). Mailcatcher remembers it."
        panel.prompt = "Choose"
        return panel.runModal() == .OK ? panel.url : nil
    }

    // MARK: Requests

    private(set) var fixes: [FixRequest] = []
    private(set) var connector: String?
    private(set) var threads: [String: String] = [:]
    var showing: String?

    func refresh(_ data: MacData) async {
        guard available(data), let list = try? await desk(data).listFixes() else { return }
        let next = (list.fixes ?? []).sorted { $0.id > $1.id }
        if next != fixes { fixes = next }
        let known = Set(next.map(\.id)), kept = saved("threads").filter { known.contains($0.key) }
        if kept.count != saved("threads").count { defaults.set(kept, forKey: "mac.fix.threads") }
        connector = list.connector
    }

    /// While a list is open. T3 Code is asked once for each open thread.
    func watch(_ data: MacData, _ ids: @escaping @MainActor () -> [FixRequest]) async {
        prepare()
        await refresh(data)
        if connected(.t3), let t3 {
            for fix in ids().prefix(12) where fix.sent == "t3" && !["fixed", "declined"].contains(fix.status) {
                guard let id = saved("threads")[fix.id], let word = try? await t3.state(of: id) else { continue }
                threads[fix.id] = word
            }
        }
        while !Task.isCancelled {
            guard (try? await Task.sleep(for: .seconds(6))) != nil else { return }
            await refresh(data)
        }
    }

    /// Oldest first, so a request keeps its number.
    func fixes(for message: String) -> [FixRequest] { fixes.filter { $0.email.messageId == message }.reversed() }

    func pins(for message: String) -> [MailMark] {
        fixes(for: message).enumerated().map { index, fix in
            MailMark(path: fix.selection.path ?? "", label: "\(index + 1)", color: fix.status == "fixed" ? 0x2B9F49 : fix.status == "declined" ? 0x64646B : 0x007AFF, place: .pin, safe: true)
        }
    }

    func remove(_ fix: FixRequest, _ data: MacData, _ state: MacState) async {
        do {
            try await desk(data).removeFix(fix.id)
            fixes.removeAll { $0.id == fix.id }
            save("threads", fix.id, nil)
        } catch { state.say("Couldn’t remove this request") }
    }

    /// The page to open for a request's thread, when it's on T3 Code's origin.
    func thread(_ fix: FixRequest) -> URL? {
        guard let text = fix.thread, let url = LinkTarget.webURL(text), grant?.origin.owns(url) == true else { return nil }
        return url
    }

    /// The first email from the same template since this was fixed.
    func newer(than fix: FixRequest, _ mailbox: Mailbox, _ data: MacData) -> Message? {
        guard fix.status == "fixed", let since = fix.updatedAt, let old = mailbox.messages.first(where: { $0.id == fix.email.messageId }) else { return nil }
        let template = data.template(for: old)?.id
        return mailbox.messages.first { next in
            next.id != old.id && next.capturedAt > since && next.project == old.project
                && (template != nil && data.template(for: next)?.id == template || !old.template.isEmpty && next.template == old.template)
        }
    }

    // MARK: Ask

    var askOn: Bool { didSet { defaults.set(askOn, forKey: "mac.ask.on") } }
    var askCloud: Bool { didSet { defaults.set(askCloud, forKey: "mac.ask.cloud") } }
    var provider: AskProvider { didSet { defaults.set(provider.rawValue, forKey: "mac.ask.provider") } }
    /// One conversation for each email, in memory only.
    var talks: [String: AskTalk] = [:]
    @ObservationIgnored private var answering: [String: Task<Void, Never>] = [:]
    private var keys = 0

    func hasKey(_ provider: AskProvider) -> Bool { _ = keys; return ((try? secrets.read(provider.secret)) ?? nil)?.isEmpty == false }
    func setKey(_ key: String?, _ provider: AskProvider) throws {
        if let key { try secrets.write(Data(key.trimmingCharacters(in: .whitespacesAndNewlines).utf8), provider.secret) } else { try secrets.erase(provider.secret) }
        keys += 1
    }

    func ask(_ question: AskQuestion, _ message: Message, _ data: MacData) {
        guard askOn, talks[message.id]?.waiting != true else { return }
        talks[message.id, default: AskTalk()].start(question)
        answering[message.id] = Task {
            let shape = await MailRuler.measure(message.html, message.styles)
            var changes: ChangeList?
            if let template = data.template(for: message) {
                let version = template.versions.first { $0.messageId == message.id }?.number ?? .max
                if case .changed(let before) = question { changes = try? await data.changes(message.id, since: MacData.source(template, before)) }
                else if let before = template.history.first(where: { $0.number < version }) { changes = try? await data.changes(message.id, since: MacData.source(template, before.number)) }
            }
            guard !Task.isCancelled, talks[message.id]?.waiting == true else { return }
            // Apple's model reads much less at once than a provider's.
            let payload = AskPayload(question, message, shape: shape, changes: changes, limit: askCloud ? 12_000 : 5000)
            talks[message.id]?.ready(payload, shape, changes, review: askCloud)
            if !askCloud { await answer(message) }
        }
    }

    func approve(_ message: Message) {
        guard talks[message.id]?.reviewing == true else { return }
        talks[message.id]?.reviewing = false
        answering[message.id] = Task { await answer(message) }
    }

    func cancel(_ message: Message) {
        answering[message.id]?.cancel()
        talks[message.id]?.cancel()
    }

    private func answer(_ message: Message) async {
        guard let talk = talks[message.id], let payload = talk.payload else { return }
        // Say what's missing here. There is nothing worth sending.
        if let missing = payload.missing {
            talks[message.id]?.finish(AskAnswer(plain: "I can’t tell from what you sent. Ask again and include \(missing)."), nil)
            return
        }
        do {
            let prompt = payload.prompt(mark: FixMessage.newMark()), reply: AskReply
            if let answerer { reply = try await answerer(prompt) }
            else if askCloud {
                guard let key = try secrets.read(provider.secret) else { throw AgentError.failed("Add your \(provider.title) key in Settings, Agents.") }
                reply = try await provider.answer(prompt, key: String(decoding: key, as: UTF8.self))
            } else { reply = try await AskLocal.answer(prompt) }
            guard !Task.isCancelled else { return }
            let answer = AskAnswer(reply.answer, shape: talk.shape, message: message, changes: talk.changes)
            await reveal(answer, reply, message.id)
        } catch is CancellationError {
        } catch { talks[message.id]?.fail(error.localizedDescription) }
    }

    /// Shows an answer a word at a time, like the mock-up.
    private func reveal(_ answer: AskAnswer, _ reply: AskReply, _ id: String) async {
        let count = answer.plain.split(separator: " ").count
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            for words in 1..<max(2, count) {
                talks[id]?.partial = words
                guard (try? await Task.sleep(for: .milliseconds(34))) != nil else { return }
            }
        }
        talks[id]?.finish(answer, reply)
    }
}

/// One email's questions and answers. Nothing is written to disk.
struct AskTalk {
    enum Line {
        case asked(String)
        case answered(AskAnswer, AskReply?, AskQuestion)
        case report(AskReply, String)
        case failed(String)
    }
    var lines: [Line] = []
    var question: AskQuestion?
    var payload: AskPayload?
    var reviewing = false
    var partial = 0
    private(set) var shape: MailShape?
    private(set) var changes: ChangeList?

    var waiting: Bool { question != nil }
    var done: Set<AskQuestion> {
        Set(lines.compactMap { if case .answered(_, .some, let question) = $0 { question } else { nil } })
    }
    /// The last real answer, unless a report already follows it.
    var reportable: (AskReply, AskAnswer)? {
        for line in lines.reversed() {
            switch line {
            case .report: return nil
            case .answered(let answer, let reply, _): return reply.map { ($0, answer) }
            default: continue
            }
        }
        return nil
    }

    mutating func start(_ question: AskQuestion) {
        lines.append(.asked(question.text))
        self.question = question; payload = nil; reviewing = false; partial = 0
    }
    mutating func ready(_ payload: AskPayload, _ shape: MailShape?, _ changes: ChangeList?, review: Bool) {
        self.payload = payload; self.shape = shape; self.changes = changes; reviewing = review
    }
    mutating func finish(_ answer: AskAnswer, _ reply: AskReply?) {
        guard let question else { return }
        lines.append(.answered(answer, reply, question))
        self.question = nil; payload = nil; partial = 0
    }
    mutating func fail(_ reason: String) { lines.append(.failed(reason)); question = nil; payload = nil; partial = 0 }
    mutating func cancel() {
        guard question != nil else { return }
        lines.removeLast()
        question = nil; payload = nil; reviewing = false; partial = 0
    }
}

extension FixRequest.Selection {
    init(_ part: PickedPart) {
        self.init(kind: part.kind, path: part.path, selector: part.selector, text: part.text, html: part.html, styles: part.styles, within: part.within,
                  x: part.rect.x, y: part.rect.y, width: part.rect.width, height: part.rect.height)
    }
}

extension CanvasController {
    /// A rectangle from the page as it sits in the canvas view right now.
    func place(_ rect: PickedPart.Rect) async -> CGRect? {
        struct Offset: Decodable { let x, y: Double }
        guard let offset: Offset = await read("return JSON.stringify(mc.scroll())") else { return nil }
        // The page is drawn smaller when it doesn't fit.
        let scale = self.scale
        return CGRect(x: (rect.x - offset.x) * scale, y: (rect.y - offset.y) * scale, width: rect.width * scale, height: rect.height * scale)
    }

    /// The width the email is laid out at.
    var pageWidth: Int { webView.map { Int(($0.bounds.width / max(0.05, scale)).rounded()) } ?? 0 }

    /// The words a picture of this rectangle would show.
    func words(in rect: PickedPart.Rect, margin: Double) async -> String {
        let found: String? = await read("""
        const box = {l: x * s - scrollX, t: y * s - scrollY, r: (x + w) * s - scrollX, b: (y + h) * s - scrollY}, out = [], walk = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT), range = document.createRange();
        while (walk.nextNode() && out.length < 3000) {
          const t = walk.currentNode; if (!t.data.trim()) continue;
          range.selectNodeContents(t);
          if ([...range.getClientRects()].some(r => r.right > box.l && r.left < box.r && r.bottom > box.t && r.top < box.b)) out.push(t.data);
        }
        return JSON.stringify(out.join(" ").slice(0, 20000));
        """, ["x": rect.x - margin, "y": rect.y - margin, "w": rect.width + margin * 2, "h": rect.height + margin * 2, "s": scale])
        return found ?? ""
    }

    private func read<Value: Decodable>(_ code: String, _ arguments: [String: Any] = [:]) async -> Value? {
        guard let webView, let text = try? await webView.callAsyncJavaScript(code, arguments: arguments, in: nil, contentWorld: .defaultClient) as? String else { return nil }
        return try? JSONDecoder().decode(Value.self, from: Data(text.utf8))
    }
}
#endif
