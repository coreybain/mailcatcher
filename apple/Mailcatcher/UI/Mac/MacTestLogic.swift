#if os(macOS)
import Foundation

/// Expectations taken from one email, judged the same way `mcatch check` does.
struct MailTest: Equatable, Sendable {
    enum Rule: Equatable, Sendable {
        case subject(String), contains(String), links(Int, https: Bool), attachment(String), size(Int), plainText
    }
    struct Expectation: Identifiable, Equatable, Sendable {
        let id: String
        let rule: Rule
        let label: String
        /// Whether the chosen email already meets it.
        var on = true
    }

    let expectations: [Expectation]
    let project: String
    let name: String

    init(_ message: Message) {
        var list = [Expectation]()
        // A flag can't be empty, and a line break would leave its quotes.
        if !message.subject.isEmpty, Self.oneLine(message.subject) {
            list.append(.init(id: "subject", rule: .subject(message.subject), label: "Subject is “\(message.subject)”"))
        }
        if let words = Self.distinctive(message) { list.append(.init(id: "contains", rule: .contains(words), label: "Contains \(words)")) }
        let count = Set(message.addresses).count, https = count > 0 && Self.secure(message)
        let links = count == 0 ? "Has no links" : count == 1 ? "Has 1 link" : "Has \(count) links"
        list.append(.init(id: "links", rule: .links(count, https: https), label: https ? links + ", over HTTPS" : links, on: Self.complete(message)))
        if let kind = Self.attachmentKind(message) {
            list.append(.init(id: "attachment", rule: .attachment("*." + kind), label: "Has \("AEFHILMNORSX".contains(kind.uppercased().prefix(1)) ? "an" : "a") \(kind.uppercased()) attached"))
        }
        let limit = Self.limit(message.size)
        list.append(.init(id: "size", rule: .size(limit), label: "Is under \(limit < 1000 ? "\(limit) KB" : "\(limit / 1000) MB")"))
        list.append(.init(id: "text", rule: .plainText, label: "Has a plain-text version", on: Self.hasText(message)))
        expectations = list
        project = message.project
        name = Self.oneLine(message.template) && !message.template.isEmpty ? message.template : "email-test"
    }

    // MARK: Judging

    static func passes(_ rule: Rule, _ message: Message) -> Bool {
        switch rule {
        case .subject(let words): message.subject == words
        case .contains(let words): message.text.contains(words) || decoded(message.html).contains(words)
        case .links(let count, let https): complete(message) && Set(message.addresses).count == count && (!https || secure(message))
        case .attachment(let pattern): message.files.contains { $0.name.hasSuffix(pattern.dropFirst()) && !$0.name.contains("/") }
        case .size(let limit): message.size <= limit * 1000
        case .plainText: hasText(message)
        }
    }

    private static func hasText(_ message: Message) -> Bool { !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private static func complete(_ message: Message) -> Bool {
        !(message.findings ?? []).contains { ["link.unsupported", "link.limit", "inspection.incomplete", "inspection.limit"].contains($0.rule) }
    }
    private static func secure(_ message: Message) -> Bool {
        message.addresses.allSatisfy { URLComponents(string: $0).map { $0.scheme?.lowercased() == "https" && $0.host?.isEmpty == false } == true }
    }

    /// "Total is $4,200" becomes "total is $4,200" inside a sentence.
    static func sentence(_ who: String, failed: [Expectation]) -> String {
        guard !failed.isEmpty else { return "\(who) passes." }
        return "\(who) fails: \(failed.map { $0.label.prefix(1).lowercased() + $0.label.dropFirst() }.joined(separator: ", "))."
    }

    // MARK: Choosing

    /// Words worth expecting every time: a total, a reference, an amount, or
    /// the heading. Never a sign-in code, which changes with each email.
    static func distinctive(_ message: Message) -> String? {
        let lines = visible(message), code = message.action?.code
        let money = #"[$€£¥]\s?\d[\d,.]*\d|[$€£¥]\s?\d"#
        func amount(_ text: String) -> String? { text.range(of: money, options: .regularExpression).map { String(text[$0]) } }
        var choices = [String]()
        if let total = lines.lastIndex(where: { $0.lowercased().hasPrefix("total") }) {
            choices += [amount(lines[total]), total + 1 < lines.count ? amount(lines[total + 1]) : nil].compactMap { $0 }
        }
        if let reference = message.reference { choices.append(reference) }
        choices += lines.compactMap(amount)
        choices += lines.filter { line in
            let words = line.split(separator: " ")
            return words.count >= 2 && line.count <= 60 && !line.contains { $0.isNumber } && !line.contains("@") && !line.contains("://")
        }
        return choices.first { choice in
            oneLine(choice) && passes(.contains(choice), message) && code.map { !choice.contains($0) && !$0.contains(choice) } != false
        }
    }

    private static func visible(_ message: Message) -> [String] {
        let source = message.html.isEmpty ? message.text : decoded(message.html
            .replacingOccurrences(of: #"(?is)<(style|head|title)\b.*?</\1>"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "\n", options: .regularExpression))
        return source.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// The listener writes these five entities and leaves other text as it is.
    static func decoded(_ html: String) -> String {
        guard html.contains("&") else { return html }
        return [("&lt;", "<"), ("&gt;", ">"), ("&#34;", "\""), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")].reduce(html) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }

    private static func attachmentKind(_ message: Message) -> String? {
        let kinds = message.files.filter { $0.cid.isEmpty || $0.type == "application/pdf" }.map { ($0.name as NSString).pathExtension }
            .filter { !$0.isEmpty && $0.count <= 8 && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) } }
        return kinds.first { $0.lowercased() == "pdf" } ?? kinds.first
    }

    /// A round limit with room for ordinary changes.
    static func limit(_ size: Int) -> Int {
        let wanted = Double(size) / 1000 * 1.25
        return [10, 20, 30, 40, 60, 80, 100, 150, 200, 300, 500, 800, 1000, 2000, 5000, 10_000, 20_000, 50_000].first { Double($0) >= wanted } ?? 100_000
    }

    static func oneLine(_ text: String) -> Bool { !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) } }

    // MARK: Commands

    /// One shell argument. Nothing inside single quotes means anything to a
    /// shell except the quote itself.
    static func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// Leaves simple words bare, the way a person would type them.
    static func argument(_ text: String) -> String {
        let plain = !text.isEmpty && !text.hasPrefix("-") && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
        return plain ? text : quoted(text)
    }

    /// Finds the email, then checks it. Runs inside a private run.
    func script(_ on: Set<String>) -> String {
        let chosen = expectations.filter { on.contains($0.id) }
        var filter = "", flags = [String]()
        for item in chosen {
            switch item.rule {
            case .subject(let words): filter = " --subject \(Self.quoted(words))"
            case .contains(let words): flags.append("--contains \(Self.quoted(words))")
            case .links(let count, let https): flags.append("--links \(count)" + (https ? " --https-only" : ""))
            case .attachment(let pattern): flags.append("--attachment \(Self.quoted(pattern))")
            case .size(let limit): flags.append("--max-size \(limit)KB")
            case .plainText: flags.append("--require-text")
            }
        }
        let wait = "ID=$(mcatch wait\(filter) --json | jq -r .message)"
        return wait + "\n" + (flags.isEmpty ? "mcatch inspect \"$ID\"" : "mcatch check \"$ID\" \\\n  " + flags.joined(separator: " \\\n  "))
    }

    /// `mcatch wait` only works inside a private run, so the text starts one.
    /// The quoted SH keeps the outer shell from reading anything in between.
    func terminal(_ on: Set<String>) -> String {
        """
        mcatch run --project \(Self.argument(safe(project))) --name \(Self.argument(name)) -- sh <<'SH'
        npm run send-email   # whatever sends it
        \(script(on))
        SH
        """
    }

    func workflow(_ on: Set<String>) -> String {
        let title = String(name.map { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) ? $0 : "-" })
        // GitHub fills in its own expressions before any shell runs.
        let body = terminal(on).replacingOccurrences(of: "${{", with: "${{ '${{' }}")
        return "- name: Check \(title)\n  run: |\n    " + body.replacingOccurrences(of: "\n", with: "\n    ")
    }

    private func safe(_ text: String) -> String { Self.oneLine(text) && !text.isEmpty ? text : "mail" }

    // MARK: The next email

    /// Whether a capture is the next one of the same kind: same project and
    /// template, and captured after someone started waiting. An older email
    /// that only uploads now doesn't count.
    static func isNext(_ message: Message, after start: Date, known: Set<String>, like original: Message) -> Bool {
        guard !known.contains(message.id), message.capturedAt >= start.addingTimeInterval(-1), message.project == original.project else { return false }
        if !original.template.isEmpty || !message.template.isEmpty { return message.template == original.template }
        if let layout = original.layout, message.layout == layout { return true }
        return message.from == original.from && message.subject == original.subject
    }
}
#endif
