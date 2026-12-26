import SwiftUI
import UniformTypeIdentifiers

struct TagEditor: View {
    @Environment(Mailbox.self) private var mailbox
    @Environment(\.dismiss) private var dismiss
    let message: Message
    @State private var tags: [String]
    @State private var input = ""
    @State private var saving = false
    @State private var error: String?

    init(message: Message) {
        self.message = message
        _tags = State(initialValue: message.labels)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        TextField("Tag name", text: $input).onSubmit(add)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                        Button("Add", systemImage: "plus.circle.fill", action: add)
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                            .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    ForEach(tags, id: \.self) { label in
                        HStack {
                            Label(label, systemImage: "tag")
                            Spacer()
                            Button("Remove \(label)", systemImage: "xmark.circle.fill") { tags.removeAll { $0 == label } }
                                .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text(message.title)
                } footer: {
                    Text("Tags are saved separately from the original email. Use variant-a and variant-b to compare captures in one experiment.")
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            .disabled(saving)
            .navigationTitle("Edit Tags")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        add()
                        saving = true
                        Task {
                            do { try await mailbox.saveTags(tags, for: message.id); dismiss() }
                            catch { self.error = error.localizedDescription; saving = false }
                        }
                    }.disabled(saving)
                }
            }
        }
        #if os(macOS)
        .frame(width: 440, height: 380)
        #endif
    }

    private func add() {
        for value in input.split(separator: ",") {
            let tag = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !tag.isEmpty && !tags.contains(tag) { tags.append(tag) }
        }
        input = ""
    }
}

struct MessageLinks: View {
    @Environment(\.openURL) private var openURL
    let message: Message
    @State private var destination: URL?
    @State private var mapping = ""
    @State private var failed = false

    private var key: String {
        let identity = [message.project, message.workstation].joined(separator: "\u{0}")
        return "preview." + Data(identity.utf8).base64EncodedString()
    }
    var body: some View {
        SheetFrame(title: "Links") {
            Form {
                if message.addresses.contains(where: { LinkTarget.webURL($0).map(LinkTarget.isLoopback) == true }) {
                    Section {
                        TextField("https://preview.example.com", text: $mapping)
                            .addressInput()
                            .onChange(of: mapping) { _, value in
                                if value.isEmpty { UserDefaults.standard.removeObject(forKey: key) }
                                else if LinkTarget.preview("http://localhost", at: value) != nil {
                                    UserDefaults.standard.set(value, forKey: key)
                                }
                            }
                        if !mapping.isEmpty && LinkTarget.preview("http://localhost", at: mapping) == nil {
                            Text("Enter an HTTPS origin without a path, query or fragment.").foregroundStyle(.orange)
                        }
                    } header: {
                        Text("Preview for \(message.project) on \(message.workstation)")
                    } footer: {
                        Text("A localhost link opens on this device. Set a trusted preview address to open the same path and query on your remote server.")
                    }
                }
                ForEach(message.addresses, id: \.self) { address in
                    Section {
                        Text(verbatim: address).font(.callout.monospaced()).textSelection(.enabled)
                        CopyButton(title: "Copy Original", value: address)
                        if let original = LinkTarget.webURL(address) {
                            Button("Open Original…", systemImage: "arrow.up.right.square") { destination = original }
                        }
                        if let mapped = LinkTarget.preview(address, at: mapping) {
                            Button("Open Preview…", systemImage: "safari") { destination = mapped }
                        }
                    }
                }
                if failed { Text("Couldn’t open this link.").foregroundStyle(.red) }
            }.formStyle(.grouped)
        }
        .onAppear { mapping = UserDefaults.standard.string(forKey: key) ?? "" }
        .alert("Open in your browser?", isPresented: Binding(get: { destination != nil }, set: { if !$0 { destination = nil } }), presenting: destination) { url in
            Button("Open") { openURL(url) { accepted in failed = !accepted } }
            Button("Cancel", role: .cancel) {}
        } message: { url in
            Text(verbatim: url.absoluteString)
        }
    }
}

struct MailFile: FileDocument {
    static let readableContentTypes: [UTType] = [.data]
    let data: Data
    init(_ data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

struct AttachmentList: View {
    let message: Message
    @State private var exporting = false
    @State private var filename = ""
    @State private var document: MailFile?
    @State private var error: String?

    var body: some View {
        SheetFrame(title: "Save Files") {
            List {
                Section("Original message") {
                    Button("Save .eml", systemImage: "envelope") {
                        save(message.sourceBytes ?? Data(message.source.utf8), name: "message.eml")
                    }
                }
                if !message.files.isEmpty {
                    Section("Attachments") {
                        ForEach(Array(message.files.enumerated()), id: \.offset) { _, file in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(file.fileName).font(.headline)
                                    Text("\(file.type) · \(file.size.formatted(.byteCount(style: .file)))").font(.callout)
                                    if !file.cid.isEmpty { Text("CID  \(file.cid)").font(.caption).textSelection(.enabled) }
                                }
                                Spacer()
                                Button("Save", systemImage: "square.and.arrow.down") {
                                    if let data = file.data { save(data, name: file.fileName) }
                                }.disabled(file.data == nil)
                            }
                        }
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
        }.fileExporter(isPresented: $exporting, document: document, contentType: .data, defaultFilename: filename) { result in
            if case .failure(let failure) = result { error = failure.localizedDescription }
        }
    }

    private func save(_ data: Data, name: String) {
        filename = name
        document = MailFile(data)
        exporting = true
    }
}
