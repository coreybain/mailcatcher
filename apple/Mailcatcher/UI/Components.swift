import SwiftUI

struct MessageRow: View {
    let message: Message
    #if os(macOS)
    private let titleFont = Font.title3.weight(.semibold)
    private let detailFont = Font.body
    #else
    private let titleFont = Font.headline
    private let detailFont = Font.subheadline
    #endif
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            #if os(iOS)
            ProjectIcon(name: message.project).font(.title3).frame(width: 26)
            #endif
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(message.project).font(titleFont).lineLimit(1)
                    Spacer(minLength: 2)
                    Text(message.capturedAt, format: .dateTime.hour().minute())
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Text(message.title).font(titleFont).lineLimit(2)
                Text(message.compactOrigin).font(detailFont).foregroundStyle(.secondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true).help(message.origin)
                if !message.issues.isEmpty { IssuesLabel(message: message).font(.footnote.weight(.medium)) }
            }
        }.accessibilityElement(children: .combine)
    }
}

struct ProjectIcon: View {
    let name: String
    private var icon: (String, Color) {
        let palette: [(String, Color)] = [
            ("mountain.2.fill", .teal), ("globe.americas.fill", .blue), ("square.3.layers.3d", .orange),
            ("leaf.fill", .green), ("hexagon.fill", .indigo), ("paperplane.fill", .cyan),
            ("sun.max.fill", .orange), ("sailboat.fill", .purple)
        ]
        let index = name.utf8.reduce(0) { ($0 * 31 + Int($1)) % palette.count }
        return palette[index]
    }
    var body: some View {
        Image(systemName: icon.0).foregroundStyle(icon.1).accessibilityHidden(true)
    }
}

struct AvailabilityDot: View {
    let active: Bool
    var body: some View {
        Circle().fill(active ? Color.green : .secondary.opacity(0.5)).frame(width: 8, height: 8)
            .accessibilityLabel(active ? "Online" : "Last seen over two minutes ago or unknown")
    }
}

func stationGlyph(_ name: String) -> String {
    if name.localizedCaseInsensitiveContains("mini") { return "macmini" }
    if name.localizedCaseInsensitiveContains("linux") { return "server.rack" }
    return "laptopcomputer"
}

struct IssuesLabel: View {
    let message: Message
    var body: some View {
        let errors = message.issues.filter { $0.severity == "error" }.count
        let warnings = message.issues.count - errors
        if errors > 0 || warnings > 0 {
            let titles = [
                errors > 0 ? (errors == 1 ? "1 error" : "\(errors) errors") : nil,
                warnings > 0 ? (warnings == 1 ? "1 warning" : "\(warnings) warnings") : nil
            ].compactMap { $0 }
            Label(titles.joined(separator: " · "), systemImage: errors > 0 ? "xmark.octagon" : "exclamationmark.triangle")
                .foregroundStyle(errors > 0 ? Color.red : .orange)
        } else if (message.findings ?? []).contains(where: { $0.severity == "passed" }) {
            Label("Checks passed", systemImage: "checkmark.circle").foregroundStyle(.green)
        } else {
            Label("Not checked", systemImage: "questionmark.circle").foregroundStyle(.secondary)
        }
    }
}

struct CopyButton: View {
    let title: String
    let value: String
    @State private var copied = false
    var body: some View {
        Button(copied ? "Copied" : title, systemImage: copied ? "checkmark" : "doc.on.doc") {
            #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
            #else
            UIPasteboard.general.string = value
            #endif
            copied = true
        }
        .task(id: copied) {
            if copied {
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        }
    }
}

struct SheetFrame<Content: View>: View {
    let title: String
    @ViewBuilder var content: () -> Content
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            content()
                .navigationTitle(title)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
        #if os(macOS)
        .frame(minWidth: 490, idealWidth: 580, minHeight: 420, idealHeight: 590)
        #endif
    }
}

extension View {
    func addressInput() -> some View {
        #if os(iOS)
        self.keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        self.autocorrectionDisabled()
        #endif
    }
}
