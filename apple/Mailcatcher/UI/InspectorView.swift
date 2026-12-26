import Charts
import SwiftUI

enum InspectorTab: String, CaseIterable, Identifiable {
    case checks = "Checks", details = "Details", analytics = "Analytics"
    var id: Self { self }
}

struct InspectorView: View {
    let message: Message
    @Binding var tab: InspectorTab
    @State private var fixes = false

    var body: some View {
        VStack(spacing: 0) {
            Picker("Inspector", selection: $tab) {
                ForEach(InspectorTab.allCases) { section in Text(section.rawValue).tag(section) }
            }.labelsHidden().pickerStyle(.segmented).padding(12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch tab {
                    case .checks: checks
                    case .details: MessageDetails(message: message)
                    case .analytics: AnalyticsView(message: message)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }
        }
        .sheet(isPresented: $fixes) { FixPreview(message: message) }
    }

    private var checks: some View {
        VStack(alignment: .leading, spacing: 12) {
            IssuesLabel(message: message).font(.title3.bold())
            Text("Local checks on this capture. Delivery and recipient activity aren’t measured.")
                .foregroundStyle(.secondary).font(.callout)
            if (message.findings ?? []).contains(where: { ["link.localhost", "mime.no_plain_text"].contains($0.rule) && $0.severity == "warning" }) {
                Button("Preview Fixes…", systemImage: "wand.and.stars") { fixes = true }
            }
            ForEach(["error", "warning", "passed", "unchecked"], id: \.self) { severity in
                let findings = (message.findings ?? []).filter { $0.severity == severity }
                if !findings.isEmpty {
                    Divider()
                    Text(sectionTitle(severity, count: findings.count)).font(.headline)
                    ForEach(Array(findings.enumerated()), id: \.offset) { _, finding in
                        DisclosureGroup {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(finding.location).font(.caption.monospaced()).foregroundStyle(.secondary)
                                Text(finding.rule).font(.caption.monospaced()).foregroundStyle(.secondary)
                                if !finding.fix.isEmpty {
                                    Text("Suggested fix").bold()
                                    Text(finding.fix)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8).textSelection(.enabled)
                        } label: {
                            Label(finding.message, systemImage: icon(severity))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
    }

    private func icon(_ severity: String) -> String {
        switch severity {
        case "error": "xmark.octagon"
        case "warning": "exclamationmark.triangle"
        case "passed": "checkmark.circle"
        default: "questionmark.circle"
        }
    }

    private func sectionTitle(_ severity: String, count: Int) -> String {
        switch severity {
        case "error": "Errors (\(count))"
        case "warning": "Warnings (\(count))"
        case "passed": "Passed (\(count))"
        default: "Not checked (\(count))"
        }
    }
}

private struct MessageDetails: View {
    let message: Message
    var body: some View {
        Group {
            Text("Capture").font(.headline)
            field("ID", message.id)
            field("Received", message.capturedAt.formatted(date: .abbreviated, time: .standard))
            field("Workstation", message.workstation)
            field("Project", message.project)
            field("Run", message.run)
            field("Template", message.template)
            field("Experiment", message.experiment)
            field("Tags", message.labels.joined(separator: ", "))
            Divider()
            Text("SMTP envelope").font(.headline)
            field("MAIL FROM", message.mailFrom.isEmpty ? "<>" : message.mailFrom)
            field("RCPT TO", (message.rcptTo ?? []).joined(separator: ", "))
            Divider()
            Text("Message headers").font(.headline)
            field("From", message.from)
            field("To", message.to)
            field("Reply-To", message.replyTo)
            DisclosureGroup("All headers") {
                Text(verbatim: message.headerLines.joined(separator: "\n")).font(.caption.monospaced())
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            Text("MIME parts").font(.headline)
            ForEach(Array((message.parts ?? []).enumerated()), id: \.offset) { _, part in
                field(part.location, [part.type, part.encoding, part.charset].filter { !$0.isEmpty }.joined(separator: " · "))
            }
            ForEach(Array(message.files.enumerated()), id: \.offset) { _, file in
                field(file.fileName, [file.type, file.size.formatted(.byteCount(style: .file)), file.cid].filter { !$0.isEmpty }.joined(separator: " · "))
            }
            if !message.addresses.isEmpty {
                Divider()
                Text("Links").font(.headline)
                ForEach(message.addresses, id: \.self) { link in Text(verbatim: link).font(.callout.monospaced()) }
            }
        }.textSelection(.enabled)
    }

    @ViewBuilder private func field(_ name: String, _ value: String) -> some View {
        if !value.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.caption).foregroundStyle(.secondary)
                Text(verbatim: value)
            }
        }
    }
}

private enum Metric: String, CaseIterable, Identifiable {
    case size = "Size", time = "SMTP", warnings = "Warnings"
    var id: Self { self }
    func value(_ item: Message) -> Double {
        switch self {
        case .size: return Double(item.size) / 1000
        case .time: return Double(item.smtpMillis)
        case .warnings: return Double(item.issues.filter { $0.severity == "warning" }.count)
        }
    }
}

private struct AnalyticsView: View {
    @Environment(Mailbox.self) private var mailbox
    let message: Message
    @State private var metric: Metric = .size
    @State private var selected: Int?
    private var history: [Message] {
        Array(mailbox.messages.filter { $0.project == message.project && $0.template == message.template }.prefix(7).reversed())
    }

    var body: some View {
        Text("This capture").font(.headline)
        LabeledContent("Encoded size", value: message.kilobytes)
        LabeledContent("Local SMTP", value: "\(message.smtpMillis) ms")
        LabeledContent("Distinct links", value: "\(message.addresses.count)")
        LabeledContent("Images", value: "\(message.images)")
        LabeledContent("Attachments", value: "\(message.files.count)")
        Divider()
        if message.template.isEmpty {
            Text("Add an explicit template identifier to compare this email with earlier captures.").foregroundStyle(.secondary)
        } else {
            Text(message.template).font(.headline)
            Text("Last \(history.count) captures in \(message.project)").font(.callout).foregroundStyle(.secondary)
            Picker("Metric", selection: $metric) {
                ForEach(Metric.allCases) { value in Text(value.rawValue).tag(value) }
            }.pickerStyle(.segmented).labelsHidden()
            chart
            if !history.isEmpty {
                let index = min(max(0, selected ?? history.count - 1), history.count - 1)
                capture(at: index)
                let count = history.filter { Metric.warnings.value($0) > 0 }.count
                Text("\(count) of \(history.count) captures had warnings. Median SMTP time was \(median) ms.").foregroundStyle(.secondary)
            }
            if mailbox.partial {
                Label(mailbox.hasExpiredUploads ? "History is incomplete. Some mail expired before upload." : "History may be incomplete.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        }
    }

    private var chart: some View {
        Chart(Array(history.enumerated()), id: \.element.id) { index, item in
            BarMark(x: .value("Capture", index), y: .value(metric.rawValue, metric.value(item)))
                .foregroundStyle(index == (selected ?? history.count - 1) ? Color.accentColor : .accentColor.opacity(0.4))
                .cornerRadius(4)
                .accessibilityLabel(item.origin)
        }
        .chartXAxis(.hidden)
        .chartXSelection(value: $selected)
        .frame(height: 126)
    }

    private var median: String {
        let times = history.map(\.smtpMillis).sorted()
        let sum = times[(times.count - 1) / 2] + times[times.count / 2]
        return (Double(sum) / 2).formatted()
    }

    private func capture(at index: Int) -> some View {
        let current = history[index]
        return VStack(alignment: .leading, spacing: 5) {
            Text(current.origin).bold()
            Text(current.capturedAt.formatted()).font(.caption).foregroundStyle(.secondary)
            Text("\(current.kilobytes) · \(current.smtpMillis) ms")
            IssuesLabel(message: current)
            if index > 0 {
                let previous = history[index - 1]
                let difference = Double(current.size - previous.size) / 1000
                Text("\(difference.formatted(.number.sign(strategy: .always()).precision(.fractionLength(1)))) KB from the previous capture.")
                if current.missingText && !previous.missingText { Text("This capture lost its plain-text version.") }
            }
        }
    }
}

extension Message {
    var kilobytes: String { (Double(size) / 1000).formatted(.number.precision(.fractionLength(1))) + " KB" }
    var missingText: Bool { issues.contains(where: { $0.rule == "mime.no_plain_text" }) }
}

private struct FixPreview: View {
    let message: Message
    @State private var mapping = ""
    private var simulatedText: String { message.missingText ? message.plainContent.trimmingCharacters(in: .whitespacesAndNewlines) : "" }
    private var size: Int {
        message.addresses.reduce(message.size + simulatedText.utf8.count) { size, link in
            guard let preview = LinkTarget.preview(link, at: mapping) else { return size }
            return size + preview.absoluteString.utf8.count - link.utf8.count
        }
    }
    var body: some View {
        SheetFrame(title: "Preview Fixes") {
            Form {
                Section("Simulation") {
                    Text("This estimate adds the draft text and substitutes each matching URL once. MIME encoding and framing may change the final size.")
                    LabeledContent("Original", value: message.kilobytes)
                    LabeledContent("Estimated", value: (Double(size) / 1000).formatted(.number.precision(.fractionLength(1))) + " KB")
                }
                if message.addresses.contains(where: { LinkTarget.webURL($0).map(LinkTarget.isLoopback) == true }) {
                    Section("Replace localhost") {
                        TextField("https://preview.example.com", text: $mapping).addressInput()
                        ForEach(message.addresses, id: \.self) { link in
                            if let source = LinkTarget.webURL(link), LinkTarget.isLoopback(source) {
                                Text(verbatim: link).foregroundStyle(.secondary)
                                if let preview = LinkTarget.preview(link, at: mapping) {
                                    Text(verbatim: preview.absoluteString).textSelection(.enabled)
                                }
                            }
                        }
                    }
                }
                if message.missingText {
                    Section("Draft plain-text part") {
                        Text(verbatim: simulatedText).textSelection(.enabled)
                        CopyButton(title: "Copy Text", value: simulatedText)
                    }
                }
            }.formStyle(.grouped)
        }
    }
}
