import Foundation
import FoundationModels

@Generable struct AdCheck: Equatable {
    @Guide(description: "true if the passage is a sponsor advertisement") var isAd: Bool
    @Guide(description: "the brand being advertised, or 'none'") var brand: String
}

let cases: [(String,String)] = [
 ("hello",       "Hello."),
 ("neutral",     "The unemployment rate rose to 4.3 percent in July, the highest since 2021."),
 ("mintmobile",  "This message comes from Mint Mobile. Shop plans at mintmobile.com slash switch."),
 ("progressive", "This message comes from Progressive Insurance. Visit progressive.com."),
 ("weightloss",  "That's why weight loss by Hims now offers access to the FDA approved Wegovy pill and pen."),
 ("politics",    "Department of Energy officials admitted they had canceled hundreds of grants based on whether projects were in blue states."),
]
let m = SystemLanguageModel.default
print("availability=\(m.availability) contextSize=\(m.contextSize)")

// A) plain string response, no schema
for (n,t) in cases {
    let s = LanguageModelSession(model: m, instructions: "You label podcast transcript passages.")
    do { let r = try await s.respond(to: "Is this an advertisement? Answer yes or no.\n\n\(t)")
         print("[plain/\(n)] OK -> \(r.content.prefix(60).replacingOccurrences(of: "\n", with: " "))") }
    catch { print("[plain/\(n)] FAIL \(("\(error)").prefix(80))") }
}
// B) guided generation
for (n,t) in cases {
    let s = LanguageModelSession(model: m, instructions: "You label podcast transcript passages.")
    do { let r = try await s.respond(to: "Passage: \"\(t)\"", generating: AdCheck.self)
         print("[guided/\(n)] OK -> isAd=\(r.content.isAd) brand=\(r.content.brand)") }
    catch { print("[guided/\(n)] FAIL \(("\(error)").prefix(80))") }
}
// C) no instructions at all
for (n,t) in cases.prefix(3) {
    let s = LanguageModelSession(model: m)
    do { let r = try await s.respond(to: "Passage: \"\(t)\"", generating: AdCheck.self)
         print("[noinstr/\(n)] OK -> isAd=\(r.content.isAd)") }
    catch { print("[noinstr/\(n)] FAIL \(("\(error)").prefix(80))") }
}
