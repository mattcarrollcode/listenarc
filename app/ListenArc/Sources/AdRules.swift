import AdDetectionCore

typealias AdRuleEvaluation = AdDetectionCore.AdRuleEvaluation

/// Source-compatible app adapter for the shared pure rule layer.
enum AdRules {
    static func counterfactualVeto(
        _ lines: [TranscriptSegment],
        markers: [String],
        ifWereWindowCharacters: Int
    ) -> Bool {
        AdDetectionCore.AdRules.counterfactualVeto(
            lines.map(\.detectionCoreValue),
            markers: markers,
            ifWereWindowCharacters: ifWereWindowCharacters)
    }

    static func interrogativeVeto(
        _ lines: [TranscriptSegment],
        leads: [String]
    ) -> Bool {
        AdDetectionCore.AdRules.interrogativeVeto(
            lines.map(\.detectionCoreValue), leads: leads)
    }

    static func selfPromoDemote(
        _ lines: [TranscriptSegment],
        showTitle: String? = nil,
        phrases: [String],
        actionWords: [String]
    ) -> Bool {
        AdDetectionCore.AdRules.selfPromoDemote(
            lines.map(\.detectionCoreValue),
            showTitle: showTitle,
            phrases: phrases,
            actionWords: actionWords)
    }

    static func entityRepetitionConfirm(
        _ lines: [TranscriptSegment],
        minimumRepetitions: Int,
        stopwords: Set<String>,
        minimumTokenLength: Int
    ) -> Bool {
        AdDetectionCore.AdRules.entityRepetitionConfirm(
            lines.map(\.detectionCoreValue),
            minimumRepetitions: minimumRepetitions,
            stopwords: stopwords,
            minimumTokenLength: minimumTokenLength)
    }

    static func evaluate(
        _ lines: [TranscriptSegment],
        policy: AdEnginePolicy,
        showTitle: String? = nil
    ) -> AdRuleEvaluation {
        AdDetectionCore.AdRules.evaluate(
            lines.map(\.detectionCoreValue), policy: policy, showTitle: showTitle)
    }

    static func brandTokens(
        _ text: String,
        stopwords: Set<String>,
        minimumTokenLength: Int
    ) -> [String] {
        AdDetectionCore.AdRules.brandTokens(
            text, stopwords: stopwords, minimumTokenLength: minimumTokenLength)
    }
}
