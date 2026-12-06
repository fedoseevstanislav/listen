import Foundation

public enum EnhanceTemplate: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto, oneOnOne, standup, discovery, technical

    public var id: Self { self }

    public var displayName: String {
        switch self {
        case .auto: "Auto"
        case .oneOnOne: "1-on-1"
        case .standup: "Standup"
        case .discovery: "Discovery / Client"
        case .technical: "Technical Review"
        }
    }

    var instructions: String {
        switch self {
        case .auto: "Preserve the user's headings, bullet structure, ordering, and intent."
        case .oneOnOne: "Organize the notes around check-in, wins, blockers, feedback, and next steps."
        case .standup: "Organize the notes around updates, blockers, and today's priorities."
        case .discovery: "Organize the notes around goals, pain points, constraints, and agreed next steps."
        case .technical: "Organize the notes around architecture decisions, trade-offs, risks, and owners."
        }
    }
}

public struct ChatRecipe: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let slash: String
    public let title: String
    public let prompt: String
    public let isBuiltIn: Bool

    public init(id: String, slash: String, title: String, prompt: String, isBuiltIn: Bool = false) {
        self.id = id
        self.slash = slash
        self.title = title
        self.prompt = prompt
        self.isBuiltIn = isBuiltIn
    }

    public static let builtIns: [ChatRecipe] = [
        .builtIn("followup", title: "Follow-up Email",
                 prompt: "Draft a concise follow-up email with decisions and agreed next steps."),
        .builtIn("decisions", title: "Decisions Made",
                 prompt: "List the decisions made and the stated reasons for them."),
        .builtIn("action-items", title: "Action Items",
                 prompt: "List agreed action items with their owners and deadlines when stated."),
        .builtIn("summary", title: "Executive Summary",
                 prompt: "Write a brief executive summary of this meeting and its outcomes."),
        .builtIn("risks", title: "Risks & Open Questions",
                 prompt: "List the risks and open questions raised in this meeting."),
    ]

    private static func builtIn(_ name: String, title: String, prompt: String) -> Self {
        Self(id: name, slash: "/" + name, title: title, prompt: prompt, isBuiltIn: true)
    }
}

public struct ChatRecipeStore: Sendable {
    private let paths: StoragePaths

    public init(paths: StoragePaths) { self.paths = paths }

    public func load() throws -> [ChatRecipe] {
        let url = try paths.validatedDirectory(paths.appSupportRoot.appendingPathComponent("recipes.json"))
        guard let data = try DurableFile.readIfPresent(url) else { return ChatRecipe.builtIns }
        let custom = try JSONDecoder().decode([ChatRecipe].self, from: data)
        return ChatRecipe.builtIns + custom.filter { !$0.isBuiltIn }
    }

    public func save(_ recipes: [ChatRecipe]) throws {
        let url = try paths.validatedDirectory(paths.appSupportRoot.appendingPathComponent("recipes.json"))
        try FileManager.default.createDirectory(at: paths.appSupportRoot, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try DurableFile.replace(url, with: JSONEncoder().encode(recipes.filter { !$0.isBuiltIn }))
    }

    public func matching(query: String) throws -> [ChatRecipe] {
        try Self.matching(query: query, among: load())
    }

    public static func matching(query: String, among recipes: [ChatRecipe]) -> [ChatRecipe] {
        let prefix = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard prefix.hasPrefix("/") else { return [] }
        let matches = recipes.filter { $0.slash.lowercased().hasPrefix(prefix) }
        return matches.filter { $0.slash.lowercased() == prefix } + matches.filter { $0.slash.lowercased() != prefix }
    }
}
