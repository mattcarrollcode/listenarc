import Foundation
import FoundationModels

@Generable struct OneBool: Equatable { var isAd: Bool }
@Generable struct OneString: Equatable { var label: String }
@Generable struct OneInt: Equatable { @Guide(description:"0-100", .range(0...100)) var score: Int }

let m = SystemLanguageModel.default
print("availability=\(m.availability)")

func t<T: Generable & Equatable>(_ name: String, _ type: T.Type, _ prompt: String) async {
    let s = LanguageModelSession(model: m, instructions: "You label text.")
    do { let r = try await s.respond(to: prompt, generating: type)
         print("[\(name)] OK -> \(r.content)") }
    catch { print("[\(name)] FAIL \(("\(error)").prefix(70))") }
}
await t("OneBool",   OneBool.self,   "Is 'buy now at example.com' an ad?")
await t("OneString", OneString.self, "Label this: 'buy now at example.com'")
await t("OneInt",    OneInt.self,    "Score 0-100 how promotional: 'buy now at example.com'")

// Dynamic schema path (no macro)
do {
    let sch = GenerationSchema(type: OneBool.self, properties: [
        GenerationSchema.Property(name: "isAd", description: "true if advertisement", type: Bool.self)
    ])
    let s = LanguageModelSession(model: m, instructions: "You label text.")
    let r = try await s.respond(to: "Is 'buy now at example.com' an ad?", schema: sch)
    print("[dynamicSchema] OK -> \(r.content)")
} catch { print("[dynamicSchema] FAIL \(("\(error)").prefix(70))") }

// Streaming guided
do {
    let s = LanguageModelSession(model: m, instructions: "You label text.")
    var last: OneBool.PartiallyGenerated?
    for try await p in s.streamResponse(to: "Is 'buy now at example.com' an ad?", generating: OneBool.self) {
        last = p.content
    }
    print("[stream] OK -> \(String(describing: last))")
} catch { print("[stream] FAIL \(("\(error)").prefix(70))") }

// includeSchemaInPrompt: false
do {
    let s = LanguageModelSession(model: m, instructions: "You label text.")
    let r = try await s.respond(to: "Is 'buy now at example.com' an ad?", generating: OneBool.self, includeSchemaInPrompt: false)
    print("[noSchemaInPrompt] OK -> \(r.content)")
} catch { print("[noSchemaInPrompt] FAIL \(("\(error)").prefix(70))") }
