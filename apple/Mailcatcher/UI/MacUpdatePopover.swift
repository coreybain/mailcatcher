#if os(macOS)
import SwiftUI

struct SidebarUpdate: View {
    @Environment(MacUpdates.self) private var updates
    @State private var showingNotes = false

    var body: some View {
        if let release = updates.ready {
            Button {
                showingNotes.toggle()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.down.circle").font(.title2)
                    Text("Update ready").fontWeight(.medium).lineLimit(1)
                    Spacer(minLength: 2)
                    Image(systemName: "chevron.up").font(.caption.bold())
                }
                .foregroundStyle(.tint)
                .padding(.leading, 15)
                .padding(.trailing, 10)
                .frame(height: 30)
                .background(.tint.opacity(showingNotes ? 0.16 : 0.10), in: .rect(cornerRadius: 8))
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Update ready, Mailcatcher \(release.version)")
            .accessibilityHint("Shows release notes and restart options")
            .help("What’s new in Mailcatcher \(release.version)")
            .popover(isPresented: $showingNotes, arrowEdge: .bottom) {
                UpdatePopover(release: release)
            }
            .padding(.horizontal, 6)
        }
    }
}

private struct UpdatePopover: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(MacUpdates.self) private var updates
    let release: ReleaseNotes

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 56, height: 56)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Mailcatcher \(release.version)").font(.system(size: 19, weight: .bold))
                    status.foregroundStyle(.secondary)
                }
                .frame(minHeight: 56, alignment: .leading)
                .accessibilityElement(children: .combine)
                Spacer(minLength: 4)
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                .keyboardShortcut(.cancelAction)
                .help("Close")
            }
            if !release.highlights.isEmpty {
                UpdateHighlights(items: release.highlights)
                    .padding(.top, 11)
            }
            Divider().padding(.top, 15).padding(.bottom, 12)
            HStack {
                if let url = release.notesURL { FullNotesLink(url: url).font(.title3) }
                Spacer()
                RestartUpdateButton(version: release.version)
                    .controlSize(.large)
                    .buttonBorderShape(.roundedRectangle(radius: 9))
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 12)
        .frame(width: 368)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var status: Text {
        switch updates.phase {
        case .loading, .checking: Text("Checking for updates…")
        case .installing: Text("Restarting…")
        case .idle: Text("Ready to install")
        }
    }
}

struct UpdateHighlights: View {
    let items: [UpdateHighlight]

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            ForEach(items, id: \.title) { item in
                HStack(spacing: 14) {
                    Image(systemName: symbol(for: item))
                        .font(.system(size: 20))
                        .foregroundStyle(.tint)
                        .frame(width: 42)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: item.title).font(.title3.bold())
                        Text(verbatim: item.detail).foregroundStyle(.primary.opacity(0.75))
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func symbol(for item: UpdateHighlight) -> String {
        guard let symbol = item.symbol,
              NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil else { return "sparkles" }
        return symbol
    }
}

struct FullNotesLink: View {
    let url: URL

    var body: some View {
        Link(destination: url) {
            HStack(spacing: 4) {
                Text("Full notes")
                Image(systemName: "arrow.up.right").font(.caption.bold()).accessibilityHidden(true)
            }
        }
        .help("Open the release notes on GitHub")
    }
}
#endif
