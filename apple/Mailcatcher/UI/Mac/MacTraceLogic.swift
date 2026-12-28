#if os(macOS)
import Foundation

struct TraceSearch: Equatable, Sendable {
    enum Span: String, CaseIterable, Hashable, Sendable { case recent = "Last 15 minutes", today = "Today" }
    var words: String
    var span: Span
    /// When someone pressed Find. Evidence has to be newer than this.
    var began: Date

    var from: Date { span == .today ? Calendar.current.startOfDay(for: began) : began.addingTimeInterval(-900) }

    func matches(_ message: Message) -> Bool {
        let words = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, message.capturedAt >= from else { return false }
        return ([message.subject, message.to, message.from, message.template] + (message.rcptTo ?? [])).contains { $0.localizedStandardContains(words) }
    }
}

/// What the evidence says about a missing email. It never guesses. A
/// workstation counts as "No match" only when it reported, after the search
/// began, that nothing is waiting there.
struct TraceReport: Equatable, Sendable {
    enum Mark: Sendable { case none, seen, held, unseen }
    struct Hop: Equatable, Sendable { var mark: Mark = .none; var text = "" }
    enum Tone: Sendable { case found, warn, quiet, looking }
    struct Row: Equatable, Identifiable, Sendable {
        let id: String
        let name: String
        let text: String
        let tone: Tone
    }
    enum Outcome: Equatable, Sendable {
        case looking
        case found(String)
        /// In Trash, so it can't be opened from here.
        case trashed
        case nowhere
        /// Could still be on these workstations, or on the relay when empty.
        case unsure([String])
    }

    var hops: [Hop]
    var rows: [Row]
    var title: String
    var detail: String
    var outcome: Outcome

    static let start = TraceReport(hops: Array(repeating: Hop(), count: 5), rows: [], title: "", detail: "", outcome: .looking)

    struct Evidence: Sendable {
        var stations: [FleetStation]
        var messages: [Message]
        /// Captures the relay has. The rest are only on this Mac.
        var uploaded: Set<String> = []
        var trashed: Set<String> = []
        /// This Mac's listener answered at this time. Its inbox was read
        /// directly, so its upload queue doesn't matter.
        var listenerRead: Date?
        /// Nil when there's no relay to ask.
        var relayAnswers: Bool?
        /// The oldest email in reach, when the inbox holds more than it shows.
        var oldest: Date?
        /// When this Mac saw an email reach the relay, if it was watching.
        var arrivals: [String: Date] = [:]
        /// Mail a workstation was holding when the search began.
        var held: [String: Int] = [:]
        var smtp = "127.0.0.1 on port 1025"
        /// Port of a running delivery simulation, which may have refused it.
        var simulator: Int?
        var title: @Sendable (String) -> String = { $0 }
    }

    static func look(_ search: TraceSearch, _ evidence: Evidence, now: Date = .now) -> TraceReport {
        let hit = evidence.messages.filter(search.matches).max { $0.capturedAt < $1.capturedAt }
        let period = span(search, evidence)
        var unsure = [FleetStation](), looking = false
        var rows = evidence.stations.map { station -> Row in
            func row(_ text: String, _ tone: Tone) -> Row { Row(id: station.id, name: station.name, text: text, tone: tone) }
            let was = evidence.held[station.id] ?? 0
            if let hit, evidence.title(hit.workstation) == station.name {
                return row(was > 0 ? "Found. Captured at \(FleetStation.moment(hit.capturedAt, now: now))" : "Captured at \(FleetStation.moment(hit.capturedAt, now: now))", .found)
            }
            if station.here, let read = evidence.listenerRead, read >= search.began { return row("No match \(period)", .quiet) }
            if !station.reachable {
                unsure.append(station)
                return row("Can’t tell yet. The relay isn’t answering", .warn)
            }
            if !station.online {
                unsure.append(station)
                guard let seen = station.seen else { return row("Can’t tell yet. It hasn’t reported", .warn) }
                let tail = station.waiting > 0 ? ", with \(FleetStation.emails(station.waiting)) waiting to upload" : ""
                return row("Offline since \(FleetStation.moment(seen, now: now))\(tail)", .warn)
            }
            if station.waiting > 0 {
                unsure.append(station)
                if was > 0 { return row("Back online, uploading \(FleetStation.emails(station.waiting))", .found) }
                return row("Can’t tell yet. \(FleetStation.emails(station.waiting)) waiting to upload", .warn)
            }
            guard let clear = station.clear, clear >= search.began else {
                // Workstations report about every 20 seconds.
                if now.timeIntervalSince(search.began) < 45 { looking = true; return row("Waiting for its next report", .looking) }
                unsure.append(station)
                return row("Can’t tell yet. It hasn’t reported since you asked", .warn)
            }
            return row(was > 0 ? "Uploaded \(FleetStation.emails(was)), no match" : "No match \(period)", .quiet)
        }

        let app = Hop(mark: .unseen, text: "Not visible")
        if let hit {
            let name = evidence.title(hit.workstation), at = FleetStation.time(hit.capturedAt)
            if !rows.contains(where: { $0.name == name }) { rows.append(Row(id: "hit", name: name, text: "Captured at \(at)", tone: .found)) }
            let sent = evidence.relayAnswers == nil || evidence.uploaded.contains(hit.id), bin = evidence.trashed.contains(hit.id)
            let hops = [app, Hop(mark: .seen, text: "Captured \(clock(hit.capturedAt))"),
                        evidence.relayAnswers == nil ? Hop(text: "Not used") : sent ? Hop(mark: .seen, text: "Sent") : Hop(mark: .held, text: "Waiting"),
                        evidence.relayAnswers == nil ? Hop(text: "Not used") : sent ? Hop(mark: .seen, text: evidence.arrivals[hit.id].map { "Received \(clock($0))" } ?? "Received") : Hop(text: "Not received"),
                        bin ? Hop(mark: .held, text: "In Trash") : Hop(mark: .seen, text: "In your inbox")]
            let day = FleetStation.moment(hit.capturedAt, now: now), arrived = evidence.held.isEmpty ? nil : evidence.arrivals[hit.id]
            return TraceReport(hops: hops, rows: rows, title: bin ? "It’s in Trash" : evidence.held.isEmpty ? "It’s in your inbox" : "Found it",
                               detail: (arrived.map { "Captured at \(day), uploaded at \(FleetStation.moment($0, now: now))." } ?? "\(name) captured it at \(day).") + (bin ? " Restore it in Settings, Projects." : ""),
                               outcome: bin ? .trashed : .found(hit.id))
        }
        if looking {
            return TraceReport(hops: [app, Hop(text: "Looking"), Hop(), Hop(), Hop()], rows: rows, title: "", detail: "", outcome: .looking)
        }
        if evidence.relayAnswers == false {
            return TraceReport(hops: [app, Hop(mark: .unseen, text: "Can’t tell yet"), Hop(mark: .unseen, text: "Can’t tell yet"), Hop(mark: .held, text: "Not answering"), Hop(text: "Not received")],
                               rows: rows, title: "The relay isn’t answering", detail: "Until it’s back, Mailcatcher can only check this Mac.", outcome: .unsure([]))
        }
        if !unsure.isEmpty {
            let waiting = unsure.reduce(0) { $0 + $1.waiting }, back = unsure.filter { $0.online && evidence.held[$0.id] != nil }
            let queue: Hop
            if waiting == 0 { queue = Hop(mark: .unseen, text: "Can’t tell yet") }
            else if !back.isEmpty { queue = Hop(mark: .seen, text: "Uploading") }
            else if unsure.count == 1, !unsure[0].online, let seen = unsure[0].seen { queue = Hop(mark: .held, text: "\(waiting) waiting at \(clock(seen))") }
            else { queue = Hop(mark: .held, text: "\(waiting) waiting") }
            let names = FleetStation.list(unsure.map(\.name), "or"), rest = evidence.stations.count - unsure.count
            let hops = [app, Hop(mark: .unseen, text: "Can’t tell yet"), queue, Hop(text: "Not received"), Hop(text: "Not received")]
            if back.count == unsure.count {
                return TraceReport(hops: hops, rows: rows, title: "\(FleetStation.list(back.map(\.name))) \(back.count == 1 ? "is" : "are") back",
                                   detail: "Checking the mail \(back.count == 1 ? "it was" : "they were") holding.", outcome: .unsure(unsure.map(\.id)))
            }
            return TraceReport(hops: hops, rows: rows, title: "It may still be on \(names)",
                               detail: rest == 0 ? "No workstation has reported since you asked." : rest == 1 ? "The other workstation has reported, and doesn’t have it." : "Every other workstation has reported, and none of them has it.",
                               outcome: .unsure(unsure.map(\.id)))
        }
        var advice = "Check your app’s log, and that it sends to \(evidence.smtp)."
        let expired = evidence.stations.filter { ($0.facts.expiredUploads ?? 0) > 0 }
        if let port = evidence.simulator { advice = "Port \(port) is simulating delivery problems and may have refused it. Send to \(evidence.smtp) instead." }
        else if !expired.isEmpty { advice += " \(FleetStation.list(expired.map(\.name))) also lost mail that expired before it could upload." }
        return TraceReport(hops: [app, Hop(text: "Not captured"), Hop(text: "–"), Hop(text: "–"), Hop(text: "–")], rows: rows,
                           title: "No workstation captured it", detail: advice, outcome: .nowhere)
    }

    private static func clock(_ date: Date) -> String { date.formatted(.dateTime.hour(.defaultDigits(amPM: .omitted)).minute()) }

    /// "between 10:28 and 10:43 am", or less when the inbox doesn't go back that far.
    private static func span(_ search: TraceSearch, _ evidence: Evidence) -> String {
        if let oldest = evidence.oldest, oldest > search.from { return "since \(FleetStation.moment(oldest, now: search.began))" }
        return search.span == .today ? "today" : "between \(clock(search.from)) and \(FleetStation.time(search.began))"
    }
}
#endif
