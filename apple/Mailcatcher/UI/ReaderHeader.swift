#if os(iOS)
import SwiftUI

struct ReaderSubject: View {
    nonisolated static let bottomPadding: CGFloat = 16
    let title: String

    var body: some View {
        Text(verbatim: title)
            .font(.title.bold())
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .padding(.bottom, Self.bottomPadding)
            .background(.background)
            .textSelection(.enabled)
            .accessibilityAddTraits(.isHeader)
    }
}

struct ReaderToolbarTitle: View {
    let message: Message
    let collapsed: Bool
    let showDetails: () -> Void
    let returnToTop: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: collapsed ? returnToTop : showDetails) {
            ZStack {
                VStack(spacing: 1) {
                    HStack(spacing: 5) {
                        IssuesLabel(message: message).labelStyle(.iconOnly)
                        Text(verbatim: MailAddress.compact(message.from, fallback: String(localized: "No sender")))
                            .font(.headline)
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    HStack(spacing: 4) {
                        Text("To \(MailAddress.compact(message.to, fallback: String(localized: "Undisclosed")))")
                        Text("·").accessibilityHidden(true)
                        Text(message.capturedAt, format: .dateTime.hour().minute()).fixedSize()
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
                .opacity(collapsed ? 0 : 1)
                .accessibilityHidden(collapsed)

                Text(verbatim: message.title)
                    .font(.headline)
                    .minimumScaleFactor(0.83)
                    .truncationMode(.middle)
                    .opacity(collapsed ? 1 : 0)
                    .accessibilityHidden(!collapsed)
            }
            .lineLimit(1)
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: collapsed)
        }
        .buttonStyle(.plain)
        .accessibilityHint(collapsed ? "Return to the top of the email" : "Show addresses, workstation, tags and checks")
    }
}

struct ReaderDetails: View {
    let message: Message
    let editTags: () -> Void
    let inspect: () -> Void

    var body: some View {
        SheetFrame(title: "Message details") {
            List {
                LabeledContent("From", value: message.from.isEmpty ? "No sender" : message.from)
                LabeledContent("To", value: message.to.isEmpty ? "Undisclosed" : message.to)
                LabeledContent("Received") {
                    Text(message.capturedAt, format: .dateTime.day().month().year().hour().minute())
                }
                LabeledContent("Workstation", value: message.workstation)
                if message.hasRun { LabeledContent("Run", value: message.runLabel) }
                Button(action: editTags) {
                    LabeledContent("Tags", value: message.labels.isEmpty ? "Add tags" : message.labels.joined(separator: " · "))
                }
                Button(action: inspect) {
                    LabeledContent("Checks") { IssuesLabel(message: message) }
                }
            }
            .textSelection(.enabled)
            .listStyle(.plain)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
#endif
