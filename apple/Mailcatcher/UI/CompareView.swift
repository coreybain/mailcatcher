import SwiftUI

struct CompareView: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(\.dismiss) private var dismiss
    let message: Message
    @State private var pair: Comparison?
    @State private var error: String?
    @State private var reference = ""
    @State private var checked = false
    @State private var showB = false

    var body: some View {
        NavigationStack {
            Group {
                if let pair {
                    comparison(pair)
                } else if let error {
                    ContentUnavailableView("Can’t compare these messages", systemImage: "rectangle.split.2x1", description: Text(error))
                } else { ProgressView() }
            }
            .navigationTitle("Compare A/B")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 760, idealWidth: 980, minHeight: 560, idealHeight: 720)
        #endif
        .task {
            do {
                let loaded = try await mailbox.comparison(for: message)
                pair = loaded
                reference = loaded.a.reference ?? loaded.b.reference ?? ""
            } catch { self.error = error.localizedDescription }
        }
    }

    private func comparison(_ pair: Comparison) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(message.experiment) · \(message.origin)").font(.headline)
            HStack {
                TextField("Expected text (optional)", text: $reference)
                    .textFieldStyle(.roundedBorder).onChange(of: reference) { checked = false }
                Button("Check Both") { checked = true }.buttonStyle(.borderedProminent)
            }
            #if os(macOS)
            HStack(alignment: .top, spacing: 16) {
                variant("A", pair.a, pair)
                Divider()
                variant("B", pair.b, pair)
            }
            #else
            Picker("Variant", selection: $showB) {
                Text("A · \(pair.a.kilobytes)").tag(false)
                Text("B · \(pair.b.kilobytes)").tag(true)
            }.pickerStyle(.segmented)
            variant(showB ? "B" : "A", showB ? pair.b : pair.a, pair)
            #endif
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
            MessageBody(message: item, format: .preview)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
