#if os(macOS)
import Foundation

struct AssignmentRequest: Encodable, Sendable {
    var name = ""
    var ids: [String] = []
    var selectedOnly = false
    var scope: AssignmentScope?
    var snapshot: String?
    var future = false
    var undo: String?
}

enum AssignmentScope: String, Codable, Sendable {
    case selected, sender, domain, provider
}

struct AssignmentChoice: Decodable, Identifiable, Sendable {
    let scope: AssignmentScope
    let value: String
    let ids: [String]
    let snapshot: String
    let conflict: String?
    let existing: Bool?
    var id: AssignmentScope { scope }
    var allowsRule: Bool { scope != .selected && conflict == nil && existing != true }
}

struct AssignmentMessage: Decodable, Identifiable, Sendable {
    let id: String
    let subject: String
    let sender: String
    let project: String
}

struct AssignmentPreview: Decodable, Sendable {
    var choices: [AssignmentChoice]?
    var messages: [AssignmentMessage]?
    var notice: String?
    var undo: String?
}

struct AssignmentDraft: Identifiable {
    let id = UUID()
    let request: AssignmentRequest
    let client: Client
    let preview: AssignmentPreview
    let subject: String
    let sender: String

    func matches(_ choice: AssignmentChoice) -> [AssignmentMessage] {
        let ids = Set(choice.ids)
        return (preview.messages ?? []).filter { ids.contains($0.id) }
    }

    func applying(_ choice: AssignmentChoice, future: Bool) -> AssignmentRequest {
        var input = request
        input.scope = choice.scope
        input.snapshot = choice.snapshot
        input.future = future && choice.allowsRule
        return input
    }
}
#endif
