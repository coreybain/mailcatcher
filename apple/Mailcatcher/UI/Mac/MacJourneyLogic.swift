#if os(macOS)
import Foundation

/// One run of a project, with the mail that carries its run ID.
struct JourneyRun: Identifiable, Equatable, Sendable {
    let id: String
    let project: String
    let number: Int?
    let name: String?
    let messages: [Message]

    var started: Date { messages.first?.capturedAt ?? .distantPast }
    /// "Run 42". Older listeners don't count runs, so their ID stands in.
    var title: String { "Run \(short)" }
    var short: String { number.map(String.init) ?? String(id.prefix(4)) }

    /// The run as it stood once this many of its emails had arrived.
    func after(_ count: Int) -> JourneyRun { JourneyRun(id: id, project: project, number: number, name: name, messages: Array(messages.prefix(max(1, count)))) }

    /// Oldest first. Includes mail in Trash, which was still received.
    static func all(in messages: [Message], project: String? = nil) -> [JourneyRun] {
        var groups = [String: [Message]]()
        for message in messages where message.hasRun && (project == nil || message.project == project) {
            groups[message.project + "\n" + message.run, default: []].append(message)
        }
        return groups.values.map { group in
            let sorted = group.sorted { ($0.capturedAt, $0.id) < ($1.capturedAt, $1.id) }
            return JourneyRun(id: sorted[0].run, project: sorted[0].project, number: sorted.compactMap(\.runNumber).first,
                              name: sorted.compactMap(\.runName).first { !$0.isEmpty }, messages: sorted)
        }
        .sorted { ($0.started, $0.id) < ($1.started, $1.id) }
    }
}

/// What is known about a workstation that sent mail in a run.
struct JourneyWitness: Equatable, Sendable {
    let name: String
    let online: Bool
    let waiting: Int
    /// Everything it captured up to here has arrived.
    let clear: Date?
    let seen: Date?
}

struct StepResult: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case waiting, overdue, unknown, missing, received
        /// Captured on time. Only the upload to the relay was late.
        case uploadedLate
        /// The app sent it after it was due.
        case sentLate
        case many(Int)
        case few(Int)
    }
    let state: State
    let title: String
    let detail: String
    let messages: [Message]

    var asExpected: Bool { state == .received || state == .uploadedLate }
    var settled: Bool { ![.waiting, .overdue, .unknown].contains(state) }

    /// The word in the last column.
    var label: String {
        switch state {
        case .waiting: "Waiting"
        case .overdue: "Overdue"
        case .unknown: "Can’t tell yet"
        case .missing: "Missing"
        case .received: "Received"
        case .uploadedLate: "Uploaded late"
        case .sentLate: "Sent late"
        case .many(let count): "Received \(Self.times(count))"
        case .few(let count): "Received \(Self.times(count))"
        }
    }
    static func times(_ count: Int) -> String { count == 1 ? "once" : count == 2 ? "twice" : "\(count) times" }
}

/// Judges a run against the emails someone expects. Uses capture times, so a
/// slow upload never makes an app look late, and says "Can't tell yet" for as
/// long as a workstation in the run could still be holding the email.
enum JourneyCheck {
    struct Context: Sendable {
        var witnesses: [JourneyWitness] = []
        /// When this Mac first saw a message arrive. Missing when it wasn't watching.
        var arrivals: [String: Date] = [:]
        /// Mail captured before this may have expired or be out of reach.
        var horizon: Date?
        var relayAnswers = true
        /// The template an email belongs to, by name.
        var template: @Sendable (Message) -> String = { $0.template }
        var now = Date.now
    }

    static func evaluate(_ steps: [JourneyStep], in run: JourneyRun, _ context: Context) -> [StepResult] {
        var results = [StepResult]()
        var anchor = run.started, anchorTitle = "the run starting"
        for step in steps {
            let matches = run.messages.filter { context.template($0) == step.template }
            let due = anchor.addingTimeInterval(Double(step.within))
            results.append(judge(step, matches, due: due, after: anchorTitle, run, context))
            // An email that never came can't start the next clock, so its due time does.
            anchor = matches.first?.capturedAt ?? due
            anchorTitle = step.title
        }
        return results
    }

    private static func judge(_ step: JourneyStep, _ matches: [Message], due: Date, after: String,
                              _ run: JourneyRun, _ context: Context) -> StepResult {
        let wanted = max(1, step.times), count = matches.count
        func result(_ state: StepResult.State, _ title: String, _ detail: String) -> StepResult {
            StepResult(state: state, title: title, detail: detail, messages: matches)
        }
        if count < wanted {
            let late = context.now.timeIntervalSince(due)
            if late < 0 {
                let soFar = count == 0 ? "" : " \(count) of \(wanted) so far."
                return result(.waiting, "Waiting", "Expected within \(seconds(step.within)) of \(after).\(soFar)")
            }
            if let horizon = context.horizon, run.started <= horizon {
                return result(.unknown, "Can’t tell yet", "Some mail from this run has expired or is out of reach.")
            }
            if let reason = doubt(run, due: due, context) { return result(.unknown, "Can’t tell yet", reason) }
            if late < Double(min(600, max(30, step.within))) || pending(run, due: due, context) {
                return result(.overdue, "Overdue by \(seconds(Int(late)))", "Nothing \(count == 0 ? "" : "more ")has matched on the workstations that are reporting.")
            }
            if count > 0 {
                return result(.few(count), "Received \(StepResult.times(count))", "Expected \(StepResult.times(wanted)). Only \(count == 1 ? "one capture" : "\(count) captures") matched.")
            }
            return result(.missing, "Missing", "Every workstation in \(run.title.lowercased()) has reported. Nothing matched.")
        }
        if step.times > 0, count > step.times {
            let gap = matches[count - 1].capturedAt.timeIntervalSince(matches[0].capturedAt)
            let ids = Set(matches.compactMap(\.messageID))
            let evidence = ids.isEmpty ? "" : ids.count == 1 ? ", with the same Message-ID" : ids.count == count ? ", with different Message-IDs" : ""
            let captures = count == 2 ? "Two" : "\(count)"
            return result(.many(count), "Received \(StepResult.times(count))",
                          "Expected \(StepResult.times(step.times)). \(captures) captures, \(precise(gap)) apart\(evidence).")
        }
        let last = matches[wanted - 1]
        if last.capturedAt > due {
            return result(.sentLate, "Sent late", "\(last.workstation) captured it \(seconds(Int(last.capturedAt.timeIntervalSince(due).rounded(.up)))) after it was due.")
        }
        if let arrived = context.arrivals[last.id], arrived > due {
            func offset(_ date: Date) -> String { "+" + seconds(Int(date.timeIntervalSince(run.started).rounded()), short: true) }
            return result(.uploadedLate, "Sent on time, uploaded late",
                          "\(last.workstation) captured it at \(offset(last.capturedAt)). The upload reached the relay at \(offset(arrived)).")
        }
        return result(.received, "Received", "Matched by template and run.")
    }

    private static func involved(_ run: JourneyRun, _ context: Context) -> [(String, JourneyWitness?)] {
        Set(run.messages.map(\.workstation)).sorted().map { name in (name, context.witnesses.first { $0.name == name }) }
    }

    /// Why the email could still exist. Nil when nobody could be holding it.
    private static func doubt(_ run: JourneyRun, due: Date, _ context: Context) -> String? {
        for (name, witness) in involved(run, context) {
            guard let witness else { return "\(name) is no longer in your fleet." }
            if let clear = witness.clear, clear >= due { continue }
            if !context.relayAnswers { return "The relay isn’t answering." }
            if witness.waiting > 0 { return "\(name) has \(FleetStation.emails(witness.waiting)) waiting to upload." }
            if !witness.online { return witness.seen.map { "\(name) hasn’t reported since \(FleetStation.moment($0, now: context.now))." } ?? "\(name) hasn’t reported yet." }
        }
        return nil
    }

    /// Online with nothing waiting, but its last report is older than the due time.
    private static func pending(_ run: JourneyRun, due: Date, _ context: Context) -> Bool {
        involved(run, context).contains { $0.1?.clear.map { $0 < due } ?? true }
    }

    static func summary(_ results: [StepResult], in run: JourneyRun) -> String {
        guard results.allSatisfy(\.settled) else { return "\(run.title): in progress" }
        return "\(run.title): \(results.filter(\.asExpected).count) of \(results.count) steps as expected"
    }

    static func passed(_ results: [StepResult]) -> Bool { !results.isEmpty && results.allSatisfy(\.asExpected) }

    // MARK: A new journey

    static let limits = [10, 30, 120, 600]

    struct Draft: Identifiable, Equatable { let step: JourneyStep; let offset: TimeInterval; var id: String { step.template } }

    /// The emails one run sent, in order. An email without a template name
    /// can't be recognised next time, so it's left out.
    static func drafts(from run: JourneyRun, template: (Message) -> String) -> [Draft] {
        var order = [String](), groups = [String: [Message]]()
        for message in run.messages {
            let name = template(message)
            guard !name.isEmpty else { continue }
            if groups[name] == nil { order.append(name) }
            groups[name, default: []].append(message)
        }
        var previous = run.started
        return order.prefix(100).map { name in
            let group = groups[name]!, first = group[0].capturedAt, gap = first.timeIntervalSince(previous)
            previous = first
            return Draft(step: JourneyStep(title: title(name), template: name, times: group.count > 2 ? 0 : group.count,
                                           within: limits.dropFirst().first { Double($0) >= gap * 2 } ?? limits.last!), offset: first.timeIntervalSince(run.started))
        }
    }

    /// "quote-ready" reads "Quote ready".
    static func title(_ template: String) -> String {
        let words = template.split { "-_./ ".contains($0) }.joined(separator: " ")
        return words.isEmpty ? template : words.prefix(1).uppercased() + words.dropFirst()
    }

    // MARK: Words

    static func seconds(_ count: Int, short: Bool = false) -> String {
        if short { return count < 120 ? "\(count) s" : "\(count / 60) min" }
        func say(_ count: Int, _ unit: String) -> String { count == 1 ? "1 \(unit)" : "\(count) \(unit)s" }
        if count >= 86_400, count % 86_400 == 0 || count > 172_800 { return say(count / 86_400, "day") }
        if count >= 7200 { return say(count / 3600, "hour") }
        if count >= 120 { return say(count / 60, "minute") }
        return say(max(0, count), "second")
    }

    private static func precise(_ gap: TimeInterval) -> String {
        gap < 60 ? "\(gap.formatted(.number.precision(.fractionLength(1)))) seconds" : seconds(Int(gap))
    }

    static func rule(_ step: JourneyStep) -> String { "\(arrives(step.times)), within \(seconds(step.within))" }
    static func arrives(_ times: Int) -> String {
        switch times { case 0: "Any number of times"; case 1: "Once"; case 2: "Twice"; default: "\(times) times" }
    }
}
#endif
