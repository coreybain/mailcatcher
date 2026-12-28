import Foundation

enum MailAddress {
    // Shorten a single named mailbox. Keep lists and unfamiliar formats intact.
    static func compact(_ header: String, fallback: String) -> String {
        let value = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return fallback }
        guard value.hasSuffix(">"), let open = value.firstIndex(of: "<"),
              !value[open...].dropLast().contains(">") else { return value }
        var name = value[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
        if name.hasPrefix("\""), name.hasSuffix("\""), name.count >= 2 {
            name = String(name.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if name.contains(",") || name.contains("@") {
            return value
        }
        if !name.isEmpty { return name }
        let address = value[open...].dropFirst().dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
        return address.isEmpty ? fallback : address
    }
}

struct Attachment: Codable, Equatable, Sendable {
    let name: String
    let type: String
    let size: Int
    let cid: String
    let data: Data?

    var fileName: String {
        let component = (name as NSString).lastPathComponent
        return component.isEmpty || component.hasPrefix(".") ? "attachment" : component
    }
}

struct Finding: Codable, Equatable, Sendable {
    let rule: String
    let severity: String
    let location: String
    let message: String
    let fix: String
    var path: String?
    var detail: [String: String]?
}

struct MIMEPart: Codable, Equatable, Sendable {
    let location: String
    let type: String
    let encoding: String
    let charset: String
}

struct Message: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var project: String
    let projectSender: String?
    var projectHeader: Bool?
    let workstation: String
    let run: String
    let runName: String?
    let capturedAt: Date
    let subject: String
    let from: String
    let to: String
    let replyTo: String
    let mailFrom: String
    let rcptTo: [String]?
    let template: String
    let experiment: String
    let tags: [String]?
    let headers: [String: [String]]?
    let text: String
    var html: String
    var styles: MailStyles?
    let imageHosts: [String]?
    let sourceBytes: Data?
    let parts: [MIMEPart]?
    let source: String
    let size: Int
    let smtpMillis: Int
    let links: [String]?
    let images: Int
    let attachments: [Attachment]?
    var findings: [Finding]?
    var messageID: String?
    var preheader: Preheader?
    var digest: String?
    var layout: String?
    var action: MailAction?
    var runNumber: Int?

    var title: String { subject.isEmpty ? "No subject" : subject }
    var runLabel: String {
        guard !run.isEmpty else { return "Ordinary mail" }
        let identifier = run.count <= 10 ? run : String(run.prefix(8))
        let title = (runName?.isEmpty == false ? runName : nil) ?? "Run"
        return "\(title) \(identifier)"
    }
    var origin: String { run.isEmpty ? workstation : "\(workstation) · \(runLabel)" }
    var compactOrigin: String {
        hasRun ? "\(workstation) · Run \(run.prefix(8))" : workstation
    }
    var labels: [String] { tags ?? [] }
    var addresses: [String] { links ?? [] }
    var files: [Attachment] { attachments ?? [] }
    var issues: [Finding] { (findings ?? []).filter { $0.severity == "error" || $0.severity == "warning" } }
    var hasErrors: Bool { (findings ?? []).contains { $0.severity == "error" } }
    var hasRun: Bool { !run.isEmpty }
    var headerLines: [String] {
        (headers ?? [:]).sorted { $0.key < $1.key }.flatMap { key, values in
            values.map { "\(key): \($0)" }
        }
    }

    var plainContent: String {
        if !text.isEmpty { return text }
        return html.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            .unescapedMailText
    }

    var reference: String? {
        let plain = plainContent
        let range = plain.range(of: #"\b[A-Z]{2,8}-[0-9]{3,12}\b"#, options: .regularExpression)
        return range.map { String(plain[$0]) }
    }

    func matches(_ search: String, tags: Set<String>, issuesOnly: Bool) -> Bool {
        guard tags.isSubset(of: labels), !issuesOnly || !issues.isEmpty else { return false }
        if search.isEmpty { return true }
        return ([subject, from, to, project, workstation, run, template, experiment] + labels).contains {
            $0.localizedStandardContains(search)
        }
    }
}

struct Comparison: Sendable {
    let a: Message
    let b: Message

    var changes: [String] {
        var fields = [String]()
        if a.subject != b.subject { fields.append("subject") }
        if a.html != b.html { fields.append("HTML") }
        if a.text != b.text { fields.append("plain text") }
        if a.addresses != b.addresses { fields.append("links") }
        if a.images != b.images { fields.append("image count") }
        return fields
    }

    static func pair(for current: Message, in messages: [Message]) throws -> Comparison {
        guard !current.experiment.isEmpty, current.hasRun else {
            throw ClientError("Open a message captured in a run with an experiment name.")
        }
        let matches = messages.filter {
            $0.project == current.project && $0.run == current.run &&
            $0.workstation == current.workstation && $0.experiment == current.experiment
        }
        func variant(_ tag: String) throws -> Message {
            let found = matches.filter { $0.labels.contains(tag) }
            guard found.count == 1, let message = found.first else {
                throw ClientError("Expected one message tagged \(tag) in this experiment. Found \(found.count).")
            }
            return message
        }
        let a = try variant("variant-a")
        let b = try variant("variant-b")
        guard a.id != b.id else { throw ClientError("The same message has both variant tags. Tag two different captures.") }
        return Comparison(a: a, b: b)
    }

    func checks(for message: Message, reference: String) -> [Check] {
        let addresses = Set(message.addresses)
        let incomplete = (message.findings ?? []).contains { finding in
            ["link.unsupported", "link.limit", "inspection.incomplete", "inspection.limit"].contains(finding.rule)
        }
        var result = [
            Check(label: "One link", passed: !incomplete && addresses.count == 1),
            Check(label: "Plain text", passed: !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty),
            Check(label: "HTTPS links", passed: !incomplete && addresses.allSatisfy { LinkTarget.webURL($0)?.scheme?.lowercased() == "https" })
        ]
        if !reference.isEmpty {
            result.insert(Check(label: "Contains \(reference)", passed: message.text.contains(reference) || message.html.unescapedMailText.contains(reference)), at: 0)
        }
        return result
    }

    struct Check: Identifiable {
        let label: String
        let passed: Bool
        var id: String { label }
    }
}

struct LinkTarget {
    static func webURL(_ raw: String) -> URL? {
        guard let components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty, components.user == nil, components.password == nil else { return nil }
        return components.url
    }

    static func isLoopback(_ url: URL) -> Bool {
        ["localhost", "127.0.0.1", "[::1]", "::1"].contains(url.host?.lowercased() ?? "")
    }

    static func preview(_ original: String, at mapping: String) -> URL? {
        guard let source = webURL(original), isLoopback(source),
              let destination = webURL(mapping), destination.scheme?.lowercased() == "https",
              var base = URLComponents(url: destination, resolvingAgainstBaseURL: false),
              base.query == nil, base.fragment == nil, base.path == "" || base.path == "/",
              let parts = URLComponents(url: source, resolvingAgainstBaseURL: false) else { return nil }
        base.percentEncodedPath = parts.percentEncodedPath
        base.percentEncodedQuery = parts.percentEncodedQuery
        base.percentEncodedFragment = parts.percentEncodedFragment
        return base.url
    }
}

struct ClientError: LocalizedError, Sendable {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// The listener's HTML tokenizer re-escapes literal characters in text nodes.
private extension String {
    var unescapedMailText: String {
        replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&#34;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}
