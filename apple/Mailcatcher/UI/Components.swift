import SwiftUI
import ImageIO

struct MessageRow: View {
    @Environment(Mailbox.self) private var mailbox
    let message: Message
    #if os(macOS)
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(message.title)
                .font(.body.weight(.semibold))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .help(message.title)
            HStack(spacing: 5) {
                HStack(spacing: 4) {
                    if mailbox.savedIDs.contains(message.id) {
                        Image(systemName: "bookmark.fill").foregroundStyle(Color.accentColor).accessibilityLabel("Saved example")
                    }
                    Text(mailbox.projectTitle(message.project))
                    if let label = message.environmentLabel(mailbox.projectOptions?[message.project]) {
                        Text(label).foregroundStyle(mailbox.projectOptions?[message.project]?.tint ?? .secondary)
                    }
                    Text("·").accessibilityHidden(true)
                    Text(message.compactOrigin)
                }
                .help("\(message.project) · \(message.origin)")
                IssuesLabel(message: message, compact: true)
                Spacer(minLength: 0)
                Text(message.capturedAt, format: .dateTime.hour().minute()).fixedSize()
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
    #else
    private let titleFont = Font.headline
    private let detailFont = Font.subheadline
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ProjectIcon(name: message.project, options: mailbox.projectOptions?[message.project]).font(.title3).frame(width: 26)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if mailbox.savedIDs.contains(message.id) {
                        Image(systemName: "bookmark.fill").foregroundStyle(Color.accentColor).accessibilityLabel("Saved example")
                    }
                    Text(mailbox.projectTitle(message.project)).font(titleFont).lineLimit(1)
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
    #endif
}

struct ProjectIcon: View {
    let name: String
    var options: ProjectOptions? = nil
    var size: CGFloat = 18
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
        if let bytes = options?.logo, let logo = Self.thumbnail(bytes) {
            Image(decorative: logo, scale: 1)
                .resizable().scaledToFit().frame(width: size, height: size)
                .clipShape(.rect(cornerRadius: size * 0.22))
        } else {
            let symbol = options?.icon ?? ""
            Image(systemName: symbol.isEmpty ? icon.0 : symbol)
                .foregroundStyle(options?.tint ?? icon.1).accessibilityHidden(true)
        }
    }

    private static func thumbnail(_ data: Data) -> CGImage? {
        guard data.count <= 65536, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?, ["public.png", "public.jpeg"].contains(type),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width <= 4096,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height <= 4096 else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 96,
            kCGImageSourceCreateThumbnailWithTransform: true
        ] as CFDictionary)
    }
}

extension ProjectOptions {
    var tint: Color? {
        guard color.count == 7, color.hasPrefix("#"), let rgb = UInt32(color.dropFirst(), radix: 16) else { return nil }
        return Color(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
                     blue: Double(rgb & 255) / 255)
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
    if name.localizedCaseInsensitiveContains("studio") { return "macstudio" }
    if name.localizedCaseInsensitiveContains("ubuntu") { return "server.rack" }
    if name.localizedCaseInsensitiveContains("mini") { return "macmini" }
    if name.localizedCaseInsensitiveContains("linux") { return "server.rack" }
    return "laptopcomputer"
}

struct IssuesLabel: View {
    let message: Message
    var compact = false

    var body: some View {
        let issues = message.issues
        let errors = issues.filter { $0.severity == "error" }.count
        let warnings = issues.count - errors
        let errorTitle = errors == 1 ? "1 error" : "\(errors) errors"
        let warningTitle = warnings == 1 ? "1 warning" : "\(warnings) warnings"
        if compact {
            if errors > 0 {
                Text("\(Image(systemName: "xmark.octagon")) \(errors)")
                    .foregroundStyle(.red).fixedSize()
                    .accessibilityLabel(errorTitle).help(errorTitle)
            }
            if warnings > 0 {
                Text("\(Image(systemName: "exclamationmark.triangle")) \(warnings)")
                    .foregroundStyle(.orange).fixedSize()
                    .accessibilityLabel(warningTitle).help(warningTitle)
            }
        } else if !issues.isEmpty {
            let titles = [errors > 0 ? errorTitle : nil, warnings > 0 ? warningTitle : nil].compactMap { $0 }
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
