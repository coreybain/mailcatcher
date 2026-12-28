#if os(macOS)
import Foundation

/// One row in the list. Newest first.
struct MailStack: Identifiable, Equatable, Sendable {
    let id: String
    let messages: [Message]
    var newest: Message { messages[0] }
    var many: Bool { messages.count > 1 }
}

/// The same content sent more than once in a moment. Evidence, not a verdict.
struct DuplicateBurst: Equatable, Sendable {
    /// Oldest first.
    let messages: [Message]
    var digest: String { messages[0].digest ?? "" }
    var span: TimeInterval { messages[messages.count - 1].capturedAt.timeIntervalSince(messages[0].capturedAt) }
    /// "3 in 1.2 s"
    var label: String { "\(messages.count) in \(Self.seconds(max(0.1, span)))" }

    static func seconds(_ value: TimeInterval) -> String {
        value.formatted(.number.precision(.fractionLength(value < 10 ? 1 : 0))) + " s"
    }
}

/// Decides which emails share a row. The list, the menu bar, ⌘K and the reader
/// all use this, so an email never belongs to different stacks in two places.
enum Stacks {
    /// Emails sent further apart than this aren't one burst.
    static let gap: TimeInterval = 5
    /// Two on their own have to be this close.
    static let pair: TimeInterval = 2

    /// Every part must match. Emails for other people, workstations, runs or
    /// variants never share a row, however alike they look.
    static func key(_ message: Message) -> String {
        let recipients = (message.rcptTo ?? []).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.sorted()
        let sender = (message.projectSender ?? address(message.from)).lowercased()
        let variants = message.labels.filter { $0.lowercased().hasPrefix("variant") }.sorted()
        return [message.project, sender,
                message.template.isEmpty ? "subject:" + message.subject : "template:" + message.template,
                recipients.isEmpty ? message.to.lowercased() : recipients.joined(separator: ","),
                message.workstation, message.run, message.experiment, variants.joined(separator: ",")].joined(separator: "\u{0}")
    }

    /// Keeps the list's order. Each stack sits where its newest email is.
    static func group(_ messages: [Message], stacking: Bool = true) -> [MailStack] {
        guard stacking else { return messages.map { MailStack(id: $0.id, messages: [$0]) } }
        var order = [String](), members = [String: [Message]]()
        for message in messages {
            let key = key(message)
            if members[key] == nil { order.append(key) }
            members[key, default: []].append(message)
        }
        return order.map { MailStack(id: $0, messages: members[$0] ?? []) }
    }

    /// Possible duplicates among emails that already share a stack: three or
    /// more in a short burst, or two within two seconds.
    static func bursts(in stack: [Message], separate: Set<String> = []) -> [DuplicateBurst] {
        guard stack.count > 1 else { return [] }
        let known = stack.filter { $0.digest?.isEmpty == false && !separate.contains($0.digest ?? "") }
        return Dictionary(grouping: known) { $0.digest ?? "" }.values.flatMap { same -> [DuplicateBurst] in
            var runs = [[Message]]()
            for message in same.sorted(by: { ($0.capturedAt, $0.id) < ($1.capturedAt, $1.id) }) {
                if let last = runs.last?.last, message.capturedAt.timeIntervalSince(last.capturedAt) <= gap { runs[runs.count - 1].append(message) } else { runs.append([message]) }
            }
            return runs.map(DuplicateBurst.init).filter { $0.messages.count > 2 || ($0.messages.count == 2 && $0.span <= pair) }
        }
        .sorted { $0.messages[0].capturedAt > $1.messages[0].capturedAt }
    }

    /// The burst this email is part of, looking through the whole inbox.
    static func burst(around message: Message, in messages: [Message], separate: Set<String> = []) -> DuplicateBurst? {
        guard let digest = message.digest, !digest.isEmpty else { return nil }
        let key = key(message)
        return bursts(in: messages.filter { $0.digest == digest && Stacks.key($0) == key }, separate: separate)
            .first { $0.messages.contains { $0.id == message.id } }
    }

    /// The newest code for the same person, when this email's isn't it.
    static func newerCode(than message: Message, in messages: [Message]) -> Message? {
        guard message.action?.code != nil else { return nil }
        let key = key(message)
        guard let newest = messages.first(where: { $0.action?.code != nil && Stacks.key($0) == key }), newest.id != message.id,
              newest.capturedAt > message.capturedAt else { return nil }
        return newest
    }

    /// The last characters of the Message-ID, enough to tell copies apart.
    static func ending(_ message: Message) -> String? {
        guard let local = message.messageID?.split(separator: "@").first else { return nil }
        let plain = local.filter { $0.isLetter || $0.isNumber }
        return plain.isEmpty ? nil : String(plain.suffix(4)).lowercased()
    }

    /// "482 913". Only for showing. Copying keeps the code as it was sent.
    static func spaced(_ code: String) -> String {
        guard code.count == 6 || code.count == 8, code.allSatisfy(\.isNumber) else { return code }
        let middle = code.index(code.startIndex, offsetBy: code.count / 2)
        return code[..<middle] + " " + code[middle...]
    }

    private static func address(_ header: String) -> String {
        guard let open = header.lastIndex(of: "<") else { return header.trimmingCharacters(in: .whitespaces) }
        return header[open...].trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
    }
}
#endif
