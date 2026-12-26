#if os(macOS)
import SwiftUI

struct MacReaderSubject: View {
    nonisolated static let bottomPadding: CGFloat = 10
    let message: Message
    let inspect: () -> Void

    @State private var compact = false

    var body: some View {
        HStack(spacing: 12) {
            Text(verbatim: message.title)
                .font(compact ? .title2.bold() : .largeTitle.bold())
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .accessibilityAddTraits(.isHeader)
                .help(message.title)
            MacReaderChecks(message: message, inspect: inspect)
                .frame(maxWidth: compact ? 92 : nil, alignment: .trailing)
                .layoutPriority(1)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, Self.bottomPadding)
        .frame(minHeight: 52)
        .onGeometryChange(for: Bool.self) { $0.size.width < 440 } action: { compact = $0 }
        .background(.background)
        .overlay(alignment: .bottom) { Divider() }
    }
}

private struct MacReaderChecks: View {
    let message: Message
    let inspect: () -> Void

    var body: some View {
        Button(action: inspect) {
            ViewThatFits(in: .horizontal) {
                IssuesLabel(message: message).labelStyle(.titleAndIcon).fixedSize()
                IssuesLabel(message: message).labelStyle(.iconOnly)
            }
            .font(.body.weight(.medium))
            .lineLimit(1)
            .frame(minHeight: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Review email checks")
    }
}

struct MacReaderTitle: View {
    let message: Message
    let collapsed: Bool
    let returnToTop: () -> Void
    let editTags: () -> Void
    let inspect: () -> Void
    @Binding var details: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 10) {
            Button {
                if collapsed { returnToTop() } else { details.toggle() }
            } label: {
                ZStack(alignment: .leading) {
                    MacReaderSender(from: message.from, to: message.to, time: message.capturedAt)
                        .opacity(collapsed ? 0 : 1)
                        .accessibilityHidden(collapsed)
                    Text(verbatim: message.title)
                        .font(.title3.weight(.semibold))
                        .truncationMode(.middle)
                        .opacity(collapsed ? 1 : 0)
                        .accessibilityHidden(!collapsed)
                }
                .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(collapsed ? "Return to the top of the email" : "Show message details")
            .popover(isPresented: $details, arrowEdge: .bottom) {
                MacReaderDetails(message: message, editTags: {
                    details = false
                    editTags()
                }, inspect: {
                    details = false
                    inspect()
                })
            }
            if collapsed {
                MacReaderChecks(message: message, inspect: inspect)
                    .transition(.opacity)
            }
        }
        .lineLimit(1)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: collapsed)
    }
}

private struct MacReaderSender: View {
    let from: String
    let to: String
    let time: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 5) {
                Text(verbatim: MailAddress.compact(from, fallback: String(localized: "No sender")))
                    .font(.title2.weight(.semibold))
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            HStack(spacing: 5) {
                Text("To \(MailAddress.compact(to, fallback: String(localized: "Undisclosed")))")
                    .truncationMode(.middle)
                Text("·").accessibilityHidden(true)
                Text(time, format: .dateTime.hour().minute()).fixedSize()
            }
            .font(.body)
            .foregroundStyle(.secondary)
        }
    }
}

private struct MacReaderDetails: View {
    let message: Message
    let editTags: () -> Void
    let inspect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: message.title).font(.headline).lineLimit(3).textSelection(.enabled)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 9) {
                GridRow {
                    Text("From").gridColumnAlignment(.trailing)
                    Text(verbatim: message.from.isEmpty ? "No sender" : message.from)
                }
                GridRow {
                    Text("To")
                    Text(verbatim: message.to.isEmpty ? "Undisclosed" : message.to)
                }
                GridRow {
                    Text("Received")
                    Text(message.capturedAt, format: .dateTime.day().month().year().hour().minute())
                }
                GridRow {
                    Text("Workstation")
                    Text(verbatim: message.workstation)
                }
                if message.hasRun {
                    GridRow {
                        Text("Run")
                        Text(verbatim: message.runLabel)
                    }
                }
                GridRow {
                    Text("Tags")
                    Button(action: editTags) {
                        Text(verbatim: message.labels.isEmpty ? "Add tags" : message.labels.joined(separator: " · "))
                            .multilineTextAlignment(.leading)
                    }.buttonStyle(.link).help("Edit tags")
                }
                GridRow {
                    Text("Checks")
                    MacReaderChecks(message: message, inspect: inspect)
                }
            }
            .lineLimit(nil)
            .textSelection(.enabled)
        }
        .padding(18)
        .frame(width: 380, alignment: .leading)
        .background(.background.opacity(0.86))
    }
}
#endif
