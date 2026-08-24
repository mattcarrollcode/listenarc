import Foundation
import FoundationModels

@Generable struct JustBool: Equatable { var a: Bool }
@Generable struct StrInt: Equatable { var s: String; var i: Int }
@Generable struct BoolPlus: Equatable { var s: String; var a: Bool }
@Generable struct OptBool: Equatable { var a: Bool? }
@Generable enum Cat: String, Equatable { case x, y }
@Generable struct JustEnum: Equatable { var c: Cat }
@Generable struct ArrInt: Equatable { @Guide(description:"ids", .maximumCount(3)) var ids: [Int] }

let m = SystemLanguageModel.default
func t<T: Generable & Equatable>(_ n: String, _ ty: T.Type) async {
    let s = LanguageModelSession(model: m, instructions: "You label text.")
    do { let r = try await s.respond(to: "Consider: 'buy now at example.com'", generating: ty)
         print("  \(n.padding(toLength:12,withPad:" ",startingAt:0)) OK   \(r.content)") }
    catch { print("  \(n.padding(toLength:12,withPad:" ",startingAt:0)) FAIL \(("\(error)").prefix(45))") }
}
print("--- primitive/shape matrix")
await t("JustBool", JustBool.self)
await t("StrInt",   StrInt.self)
await t("BoolPlus", BoolPlus.self)
await t("OptBool",  OptBool.self)
await t("JustEnum", JustEnum.self)
await t("ArrInt",   ArrInt.self)
