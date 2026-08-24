import Foundation
import FoundationModels

@Generable struct S_isAd:       Equatable { var isAd: Bool }
@Generable struct S_brand:      Equatable { var brand: String }
@Generable struct S_advertiser: Equatable { var advertiser: String }
@Generable struct S_sponsor:    Equatable { var sponsor: String }
@Generable struct S_isAdvert:   Equatable { var isAdvertisement: Bool }
@Generable struct S_adFlag:     Equatable { var adFlag: Bool }
@Generable struct S_isPromo:    Equatable { var isPromotional: Bool }
@Generable struct S_a:          Equatable { var a: Bool }
@Generable struct S_brandName:  Equatable { var brandName: String }
@Generable struct S_company:    Equatable { var company: String }

let m = SystemLanguageModel.default
let prompt = "Passage: \"This message comes from Mint Mobile. Shop plans at mintmobile.com slash switch.\""
func trial<T: Generable & Equatable>(_ label: String, _ ty: T.Type) async {
    var ok = 0, fail = 0
    for _ in 0..<5 {
        let s = LanguageModelSession(model: m, instructions: "You label podcast transcript passages.")
        do { _ = try await s.respond(to: prompt, generating: ty); ok += 1 } catch { fail += 1 }
    }
    print("  \(label.padding(toLength: 18, withPad: " ", startingAt: 0)) ok=\(ok) fail=\(fail)")
}
await trial("isAd:Bool",            S_isAd.self)
await trial("brand:String",         S_brand.self)
await trial("advertiser:String",    S_advertiser.self)
await trial("sponsor:String",       S_sponsor.self)
await trial("isAdvertisement:Bool", S_isAdvert.self)
await trial("adFlag:Bool",          S_adFlag.self)
await trial("isPromotional:Bool",   S_isPromo.self)
await trial("a:Bool",               S_a.self)
await trial("brandName:String",     S_brandName.self)
await trial("company:String",       S_company.self)
