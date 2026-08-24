import Foundation
import Speech
import FoundationModels

func line(_ s: String) { print(s); fflush(stdout) }

// ---- FoundationModels ----
let model = SystemLanguageModel.default
switch model.availability {
case .available: line("FM.availability = available")
case .unavailable(let r): line("FM.availability = UNAVAILABLE(\(r))")
}
line("FM.isAvailable = \(model.isAvailable)")
line("FM.contextSize = \(model.contextSize)")
line("FM.supportsLocale(current) = \(model.supportsLocale())")
line("FM.supportedLanguages = \(model.supportedLanguages.map(\.maximalIdentifier).sorted())")
let tagging = SystemLanguageModel(useCase: .contentTagging)
line("FM.contentTagging.available = \(tagging.isAvailable) contextSize=\(tagging.contextSize)")

// ---- Speech ----
line("SpeechTranscriber.isAvailable = \(SpeechTranscriber.isAvailable)")
let supported = await SpeechTranscriber.supportedLocales
line("SpeechTranscriber.supportedLocales.count = \(supported.count)")
line("  en variants: \(supported.map(\.identifier).filter { $0.hasPrefix("en") }.sorted())")
let installed = await SpeechTranscriber.installedLocales
line("SpeechTranscriber.installedLocales = \(installed.map(\.identifier).sorted())")
line("AssetInventory.maximumReservedLocales = \(AssetInventory.maximumReservedLocales)")
line("AssetInventory.reservedLocales = \(await AssetInventory.reservedLocales.map(\.identifier))")

let loc = Locale(identifier: "en-US")
let eq = await SpeechTranscriber.supportedLocale(equivalentTo: loc)
line("supportedLocale(equivalentTo en-US) = \(eq?.identifier ?? "nil")")
let t = SpeechTranscriber(locale: eq ?? loc, preset: .timeIndexedProgressiveTranscription)
line("preset.timeIndexedProgressiveTranscription -> tOpts=\(SpeechTranscriber.Preset.timeIndexedProgressiveTranscription.transcriptionOptions) rOpts=\(SpeechTranscriber.Preset.timeIndexedProgressiveTranscription.reportingOptions) aOpts=\(SpeechTranscriber.Preset.timeIndexedProgressiveTranscription.attributeOptions)")
line("AssetInventory.status(for transcriber en-US) = \(await AssetInventory.status(forModules: [t]))")
let fmts = await t.availableCompatibleAudioFormats
line("availableCompatibleAudioFormats = \(fmts.map { "\($0.sampleRate)Hz/\($0.channelCount)ch/\($0.commonFormat.rawValue)" })")
if let best = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [t]) {
  line("bestAvailableAudioFormat = \(best.sampleRate)Hz ch=\(best.channelCount) common=\(best.commonFormat.rawValue) interleaved=\(best.isInterleaved)")
}
line("DONE")
