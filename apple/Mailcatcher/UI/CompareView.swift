#if os(iOS)
import SwiftUI

struct CompareView: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(\.dismiss) private var dismiss
    let message: Message
    var examples = false
    @State private var references: [String] = []
    @State private var selected = ""
    @State private var pair: Comparison?
    @State private var error: String?
    @State private var reference = ""
    @State private var checked = false
    @State private var showB = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if examples && !references.isEmpty {
                    Picker("Saved example", selection: $selected) {
                        ForEach(references, id: \.self) { id in
                            if let candidate = mailbox.messages.first(where: { $0.id == id }) {
                                Text("\(candidate.title) · \(candidate.capturedAt.formatted())").tag(id)
                            } else { Text("Earlier capture · \(id.suffix(8))").tag(id) }
                        }
                    }
                    .padding()
                    Divider()
                }
                if let pair {
                    comparison(pair)
                } else if let error {
                    ContentUnavailableView("Can’t compare these messages", systemImage: "rectangle.split.2x1", description: Text(error))
                } else { ProgressView() }
            }
            .navigationTitle(examples ? "Compare with Saved Example" : "Compare A/B")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .task {
            do {
                if examples {
                    let saved = mailbox.savedIDs
                    let ids = try await mailbox.projectAction(.list, name: message.project)
                    references = ids.filter { $0 != message.id && saved.contains($0) }.sorted(by: >)
                    guard let first = references.first else {
                        throw ClientError("Open a different email in this project and choose Save as Example first.")
                    }
                    selected = first
                } else {
                    let loaded = try await mailbox.comparison(for: message)
                    pair = loaded
                    reference = loaded.a.reference ?? loaded.b.reference ?? ""
                }
            } catch { self.error = error.localizedDescription }
        }
        .task(id: selected) {
            guard examples, !selected.isEmpty, let client = mailbox.relay ?? mailbox.local else { return }
            error = nil
            pair = nil
            checked = false
            do {
                let example = try await client.message(selected)
                let current = try await mailbox.message(message.id)
                try Task.checkCancellation()
                guard client == (mailbox.relay ?? mailbox.local), mailbox.savedIDs.contains(example.id),
                      example.project == current.project else { throw ClientError("This example is no longer in the project.") }
                pair = Comparison(a: example.checked(for: mailbox.projectOptions?[current.project]), b: current)
                reference = example.reference ?? ""
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func comparison(_ pair: Comparison) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if examples {
                let changes = pair.changes
                Text(changes.isEmpty ? "Subject, content and links match" : "Changed " + changes.joined(separator: ", "))
                    .font(.headline)
            } else {
                Text("\(message.experiment) · \(message.origin)").font(.headline)
            }
            HStack {
                TextField("Expected text (optional)", text: $reference)
                    .textFieldStyle(.roundedBorder).onChange(of: reference) { checked = false }
                Button("Check Both") { checked = true }.buttonStyle(.borderedProminent)
            }
            Picker("Variant", selection: $showB) {
                Text("\(examples ? "Saved" : "A") · \(pair.a.kilobytes)").tag(false)
                Text("\(examples ? "Current" : "B") · \(pair.b.kilobytes)").tag(true)
            }.pickerStyle(.segmented)
            let label = examples ? (showB ? "Current" : "Saved") : (showB ? "B" : "A")
            variant(label, showB ? pair.b : pair.a, pair)
        }.padding()
    }

    private func variant(_ name: String, _ item: Message, _ pair: Comparison) -> some View {
        let checks = pair.checks(for: item, reference: reference)
        return VStack(alignment: .leading, spacing: 8) {
            Text("\(name) · \(item.title)").font(.headline).lineLimit(2)
            Text(item.id).textSelection(.enabled).font(.caption.monospaced()).foregroundStyle(.secondary)
            HStack {
                Text(item.kilobytes)
                Spacer()
                IssuesLabel(message: item)
            }.font(.subheadline)
            if checked {
                Text("\(checks.filter(\.passed).count) of \(checks.count) passed").bold()
                ForEach(checks) { check in
                    Label(check.label, systemImage: check.passed ? "checkmark.circle" : "xmark.circle")
                        .foregroundStyle(check.passed ? Color.green : .red)
                        .font(.callout)
                }
            }
            Divider()
            PreviewImages(message: item, anchor: message.id, active: true) { preview, images in
                MessageBody(message: preview, format: .preview)
                if let images { images }
            }.id(item.id)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
#endif
