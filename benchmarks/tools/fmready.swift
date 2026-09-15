import Foundation
import FoundationModels

// Readiness probe. `availability == .available` is NOT proof the model works
// (the iOS Simulator reports available and then fails every call), so this also
// attempts a real guided generation before declaring readiness.
@Generable
struct Probe: Equatable {
    @Guide(description: "true if the passage is a sponsor advertisement")
    var isAdvertisement: Bool
    @Guide(description: "the brand being advertised, or 'none'")
    var brand: String
}

let m = SystemLanguageModel.default
switch m.availability {
case .unavailable(let r):
    print("NOTREADY availability=unavailable(\(r))")
    exit(1)
case .available:
    break
}
let t0 = Date()
do {
    let s = LanguageModelSession(model: m, instructions: "You label podcast transcript passages.")
    let r = try await s.respond(
        to: "Passage: \"This message comes from Mint Mobile. Shop plans at mintmobile.com slash switch.\"",
        generating: Probe.self,
        options: GenerationOptions(samplingMode: .greedy))
    print("READY generation ok in \(String(format: "%.2f", Date().timeIntervalSince(t0)))s -> isAd=\(r.content.isAdvertisement) brand=\(r.content.brand) contextSize=\(m.contextSize)")
    exit(0)
} catch {
    print("AVAILABLE_BUT_GENERATION_FAILED \(error)")
    exit(2)
}
