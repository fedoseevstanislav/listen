import Foundation
import Testing
@testable import ListenCore

@Suite
struct EnhanceTemplateAndRecipesTests {
    @Test(arguments: [
        (EnhanceTemplate.auto, "headings, bullet structure"),
        (.oneOnOne, "wins, blockers, feedback"),
        (.standup, "today's priorities"),
        (.discovery, "pain points, constraints"),
        (.technical, "architecture decisions, trade-offs"),
    ])
    func templatesProvideTheirOwnInstructions(template: EnhanceTemplate, instruction: String) {
        let prompt = MeetingPromptText.enhance(notes: "Draft", transcript: "Decision", template: template)
        #expect(prompt.contains(instruction))
        #expect(prompt.contains("<notes>\nDraft\n</notes>"))
        #expect(prompt.contains("<transcript>\nDecision\n</transcript>"))
        #expect(!prompt.contains("Preferred spelling"))
    }

    @Test
    func addsPreferredSpellingToBothPrompts() {
        let vocabulary = ["Acme", "АНЕ"]
        let enhance = MeetingPromptText.enhance(notes: "", transcript: "", vocabulary: vocabulary)
        let chat = MeetingPromptText.chat(question: "What changed?", history: [], transcript: "", notes: "",
                                          vocabulary: vocabulary)
        for prompt in [enhance, chat] {
            #expect(prompt.contains("Preferred spelling for names and terms: Acme, АНЕ"))
        }
    }

    @Test
    func matchesSlashPrefixesAndPromotesExactMatch() {
        let recipes = ChatRecipe.builtIns + [
            ChatRecipe(id: "d", slash: "/d", title: "Draft", prompt: "Draft next steps."),
        ]
        #expect(ChatRecipeStore.matching(query: "/", among: recipes).count == 6)
        #expect(ChatRecipeStore.matching(query: "/ACT", among: recipes).map(\.slash) == ["/action-items"])
        #expect(ChatRecipeStore.matching(query: "/d", among: recipes).map(\.slash) == ["/d", "/decisions"])
        #expect(ChatRecipeStore.matching(query: "decisions", among: recipes).isEmpty)
        #expect(ChatRecipeStore.matching(query: "/unknown", among: recipes).isEmpty)
    }

    @Test
    func persistsOnlyCustomRecipesAndCanRemoveThem() throws {
        let fixture = TestPaths()
        defer { fixture.remove() }
        let paths = try fixture.make()
        let store = ChatRecipeStore(paths: paths)
        let recipe = ChatRecipe(id: "handoff", slash: "/handoff", title: "Handoff", prompt: "Summarize the handoff.")
        #expect(try store.load() == ChatRecipe.builtIns)
        try store.save(ChatRecipe.builtIns + [recipe])
        #expect(try ChatRecipeStore(paths: paths).matching(query: "/hand") == [recipe])
        #expect(try store.load() == ChatRecipe.builtIns + [recipe])
        let file = paths.appSupportRoot.appendingPathComponent("recipes.json")
        let saved = try JSONDecoder().decode([ChatRecipe].self, from: Data(contentsOf: file))
        #expect(saved == [recipe])
        try store.save([])
        #expect(try store.load() == ChatRecipe.builtIns)
        #expect(!FileManager.default.fileExists(atPath: paths.exportRoot.path))
    }
}
