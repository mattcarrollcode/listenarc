import Foundation
import FoundationModels
let m = SystemLanguageModel.default
let body = """
L0: This message comes from Mint Mobile.
L1: Shop plans at mintmobile.com slash switch, taxes and fees extra.
L2: The unemployment rate rose to 4.3 percent in July.
L3: That is the highest reading since 2021.
"""
func run<T: Generable>(_ n: String, _ ty: T.Type, _ instr: String) async {
    let s = LanguageModelSession(model: m, instructions: instr)
    let t0 = Date()
    do { let r = try await s.respond(to: body, generating: ty, options: GenerationOptions(samplingMode: .greedy))
         print("  \(n) OK in \(String(format:"%.2f",Date().timeIntervalSince(t0)))s -> \(r.content)") }
    catch { print("  \(n) FAIL \(("\(error)").prefix(60))") }
}
await run("AdsResult", AdsResult.self, PromptRender.adsInstructions)
await run("ChaptersResult", ChaptersResult.self, PromptRender.chaptersInstructions)
await run("CombinedResult", CombinedResult.self, PromptRender.combinedInstructions)
