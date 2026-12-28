#if os(macOS)
import Charts
import SwiftUI

/// The Details tab: the capture, its figures, and everything a developer may
/// need to look up once in a while.
struct InspectorDetails: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(MacData.self) private var data
    @Environment(MacState.self) private var state
    let message: Message
    let complete: Bool
    @State private var recent = false
    @State private var delivery = false

    var body: some View {
        let template = data.template(for: message)
        InspectorHeading("Capture", first: true)
        Facts(rows: capture(template))
        InspectorHeading("This capture")
        Facts(rows: [.init(name: "Size", value: Self.size(message.size)), .init(name: "SMTP time", value: "\(message.smtpMillis) ms"), .init(name: "Links", value: "\(message.addresses.count)")]
            + (message.images > 0 ? [.init(name: "Images", value: "\(message.images)")] : [])
            + (message.files.isEmpty ? [] : [.init(name: "Attachments", value: "\(InboxRules.files(message).count)")]))
        if let template {
            Button { state.go(.templates); state.template = template.id } label: {
                HStack(spacing: 3) { Text("Template history"); Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)) }
            }
            .buttonStyle(.macLink).padding(.top, 12)
        }
        VStack(alignment: .leading, spacing: 11) {
            if captures.count > 1 { Disclosure(title: "Recent captures", open: $recent) { RecentCaptures(captures: captures).padding(.top, 8) } }
            Disclosure(title: "Headers and delivery", open: $delivery) {
                Group {
                    if state.privacy { HiddenContent("Headers") } else if complete { DeliveryFacts(message: message) } else { Spinner() }
                }
                .padding(.top, 8)
            }
        }
        .padding(.top, 17)
    }

    static func size(_ bytes: Int) -> String { "\((Double(bytes) / 1000).formatted(.number.precision(.fractionLength(bytes < 9950 ? 1 : 0)))) KB" }

    /// The last seven of this template, oldest first.
    private var captures: [Message] {
        guard !message.template.isEmpty else { return [] }
        return Array(mailbox.messages.filter { $0.project == message.project && $0.template == message.template }.prefix(7).reversed())
    }

    private func capture(_ template: MailTemplate?) -> [Facts.Row] {
        var rows = [Facts.Row(name: "From", value: Message.addresses(in: message.from), secret: true), .init(name: "To", value: Message.addresses(in: message.to), secret: true),
                    .init(name: "Workstation", value: mailbox.stationTitle(message.workstation))]
        if message.hasRun { rows.append(.init(name: "Run", value: message.runNumber.map(String.init) ?? message.runLabel)) }
        if !message.experiment.isEmpty { rows.append(.init(name: "Experiment", value: message.experiment)) }
        let name = !message.template.isEmpty ? message.template : template?.suggested == false ? template?.name ?? "" : ""
        rows.append(.init(name: "Template", value: name.isEmpty ? "Not set" : name))
        if !message.labels.isEmpty { rows.append(.init(name: "Tags", value: message.labels.joined(separator: ", "))) }
        return rows
    }
}

/// The old Analytics tab, for one template on this inbox.
private struct RecentCaptures: View {
    enum Metric: String, CaseIterable, Hashable {
        case size = "Size", time = "SMTP", warnings = "Warnings"
        func value(_ message: Message) -> Double {
            switch self {
            case .size: Double(message.size) / 1000
            case .time: Double(message.smtpMillis)
            case .warnings: Double(message.issues.filter { $0.severity == "warning" }.count)
            }
        }
    }
    @Environment(Mailbox.self) private var mailbox
    let captures: [Message]
    @State private var metric = Metric.size
    @State private var picked: Int?

    var body: some View {
        let index = min(max(0, picked ?? captures.count - 1), captures.count - 1), item = captures[index]
        VStack(alignment: .leading, spacing: 8) {
            Segments(items: Metric.allCases.map { .init(value: $0, title: $0.rawValue) }, selection: $metric, fill: true)
            Chart(Array(captures.enumerated()), id: \.element.id) { position, capture in
                BarMark(x: .value("Capture", position), y: .value(metric.rawValue, metric.value(capture)))
                    .foregroundStyle(position == index ? Look.accent : Look.accent.opacity(0.4)).cornerRadius(3)
                    .accessibilityLabel(ReaderTime.short(capture.capturedAt))
            }
            .chartXAxis(.hidden).chartXSelection(value: $picked).frame(height: 96)
            VStack(alignment: .leading, spacing: 2) {
                Text(ReaderTime.short(item.capturedAt)).fontWeight(.semibold)
                Text("\(InspectorDetails.size(item.size)), \(item.smtpMillis) ms" + difference(index)).foregroundStyle(Look.muted)
                Text("Median SMTP time \(median) ms over \(captures.count) captures.").foregroundStyle(Look.muted)
                if mailbox.partial { Text(mailbox.hasExpiredUploads ? "Some mail expired before upload." : "Some mail may still be uploading.").foregroundStyle(Look.warn) }
            }
            .type(11.5).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func difference(_ index: Int) -> String {
        guard index > 0 else { return "" }
        let change = Double(captures[index].size - captures[index - 1].size) / 1000
        return ", \(change.formatted(.number.sign(strategy: .always()).precision(.fractionLength(1)))) KB from the one before"
    }

    private var median: String {
        let times = captures.map(\.smtpMillis).sorted()
        return (Double(times[(times.count - 1) / 2] + times[times.count / 2]) / 2).formatted()
    }
}

private struct DeliveryFacts: View {
    @Environment(MacState.self) private var state
    let message: Message

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            group("Capture", [("ID", message.id), ("Received", message.capturedAt.formatted(date: .abbreviated, time: .standard)), ("Run", message.run)])
            group("SMTP envelope", [("MAIL FROM", message.mailFrom.isEmpty ? "<>" : message.mailFrom), ("RCPT TO", (message.rcptTo ?? []).joined(separator: "\n"))])
            group("Message", [("From", message.from), ("To", message.to), ("Reply-To", message.replyTo)])
            if !message.headerLines.isEmpty { block("All headers", message.headerLines) }
            if let parts = message.parts, !parts.isEmpty {
                block("MIME parts", parts.map { ([$0.location, $0.type] + [$0.encoding, $0.charset].filter { !$0.isEmpty }).joined(separator: ", ") })
            }
            if !message.files.isEmpty {
                block("Files", message.files.map { ([$0.fileName, $0.type, $0.size.formatted(.byteCount(style: .file))] + ($0.cid.isEmpty ? [] : ["CID " + $0.cid])).joined(separator: ", ") })
            }
            if !message.addresses.isEmpty { block("Links", message.addresses) }
        }
        .textSelection(.enabled)
    }

    private func group(_ title: String, _ rows: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).type(11.5, .semibold)
            ForEach(rows.filter { !$0.1.isEmpty }, id: \.0) { row in
                VStack(alignment: .leading, spacing: 0) {
                    Text(row.0).type(11).foregroundStyle(Look.muted)
                    Text(verbatim: row.1).type(12)
                }
            }
        }
    }

    private func block(_ title: String, _ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title).type(11.5, .semibold)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
                    state.say("\(title) copied")
                }
                .buttonStyle(.macLink(11.5)).accessibilityLabel("Copy \(title)")
            }
            Text(verbatim: lines.joined(separator: "\n")).font(.system(size: 11, design: .monospaced)).lineSpacing(2)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 9).padding(.vertical, 7)
                .background(Look.base, in: .rect(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Look.buttonEdge, lineWidth: 0.5) }
        }
    }
}
#endif
