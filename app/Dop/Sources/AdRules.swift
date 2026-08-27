import Foundation

/// Results of the transcript-only rule layer. Rules are deliberately pure and
/// named so an engine trace can explain both vetoes and confirmations.
struct AdRuleEvaluation: Equatable, Sendable {
    let counterfactualVeto: Bool
    let interrogativeVeto: Bool
    let selfPromoDemote: Bool
    let entityRepetitionConfirm: Bool

    var vetoReason: String? {
        if counterfactualVeto { return "rule:counterfactualVeto" }
        if interrogativeVeto { return "rule:interrogativeVeto" }
        return nil
    }

    var reasons: [String] {
        var values = [String]()
        if counterfactualVeto { values.append("rule:counterfactualVeto") }
        if interrogativeVeto { values.append("rule:interrogativeVeto") }
        if selfPromoDemote { values.append("rule:selfPromoDemote") }
        if entityRepetitionConfirm { values.append("rule:entityRepetitionConfirm") }
        return values
    }
}

enum AdRules {
    /// Returns true for the reported "that would be sponsored by ..." shape
    /// when the block has no independent CTA. The marker may be on the opener
    /// line or the immediately preceding transcript line.
    static func counterfactualVeto(
        _ lines: [TranscriptSegment],
        markers: [String],
        ifWereWindowCharacters: Int
    ) -> Bool {
        guard !lines.isEmpty else { return false }
        let values = lines.map { AdDetector.normalize($0.text) }
        let hasCTA = lines.contains {
            let signal = AdDetector.evidence($0.text)
            return !signal.ctas.isEmpty || !signal.actionCtas.isEmpty
        }
        guard !hasCTA else { return false }

        for index in lines.indices where AdDetector.containsOpenerLanguage(lines[index].text) {
            if hasCounterfactualMarker(
                values[index], markers: markers,
                ifWereWindowCharacters: ifWereWindowCharacters) { return true }
            if index > lines.startIndex,
               hasCounterfactualMarker(
                values[index - 1], markers: markers,
                ifWereWindowCharacters: ifWereWindowCharacters) {
                return true
            }
        }
        return false
    }

    /// Returns true when sponsorship language occurs in a question and there
    /// is no CTA to indicate that the host is actually reading an ad.
    static func interrogativeVeto(
        _ lines: [TranscriptSegment],
        leads: [String]
    ) -> Bool {
        guard !lines.isEmpty else { return false }
        let hasCTA = lines.contains {
            let signal = AdDetector.evidence($0.text)
            return !signal.ctas.isEmpty || !signal.actionCtas.isEmpty
        }
        guard !hasCTA else { return false }

        for line in lines where AdDetector.containsOpenerLanguage(line.text) {
            let value = AdDetector.normalize(line.text)
            if value.contains("?") || hasInterrogativeLead(value, leads: leads) {
                return true
            }
        }
        return false
    }

    /// Returns true for a show's own promotion. `showTitle` is optional: the
    /// fixed phrases cover the common cases, while callers with metadata can
    /// pass the title to catch title-specific self promotion as well.
    static func selfPromoDemote(
        _ lines: [TranscriptSegment],
        showTitle: String? = nil,
        phrases: [String],
        actionWords: [String]
    ) -> Bool {
        let title = showTitle.map { AdDetector.normalize($0) }
            .flatMap { $0.isEmpty ? nil : $0 }
        return lines.contains { line in
            let value = AdDetector.normalize(line.text)
            if phrases.contains(where: { value.contains(AdDetector.normalize($0)) }) {
                return true
            }
            guard let title else { return false }
            guard value.contains(title) else { return false }
            // A title mention is only self-promotion when paired with a
            // subscription/support invitation; ordinary discussion of the
            // show's name should not be demoted.
            return actionWords.contains {
                let normalized = AdDetector.normalize($0)
                return !normalized.isEmpty && value.contains(normalized)
            }
        }
    }

    /// Returns true when one brand-like token recurs at least
    /// `minimumRepetitions` times in the span. A policy-supplied stopword list
    /// keeps common function words from looking like entities.
    static func entityRepetitionConfirm(
        _ lines: [TranscriptSegment],
        minimumRepetitions: Int,
        stopwords: Set<String>,
        minimumTokenLength: Int
    ) -> Bool {
        guard minimumRepetitions > 0, minimumTokenLength > 0 else { return false }
        var counts: [String: Int] = [:]
        for line in lines {
            for token in brandTokens(
                line.text, stopwords: stopwords, minimumTokenLength: minimumTokenLength) {
                counts[token, default: 0] += 1
            }
        }
        return counts.values.contains { $0 >= minimumRepetitions }
    }

    /// Returns all rule results with policy switches applied. This is the one
    /// engine-facing entry point; the named methods above remain useful to
    /// focused tests and audit tooling.
    static func evaluate(
        _ lines: [TranscriptSegment],
        policy: AdEnginePolicy,
        showTitle: String? = nil
    ) -> AdRuleEvaluation {
        AdRuleEvaluation(
            counterfactualVeto: policy.rules.counterfactualVeto && counterfactualVeto(
                lines,
                markers: policy.rules.counterfactualMarkers,
                ifWereWindowCharacters: policy.rules.counterfactualWindowCharacters),
            interrogativeVeto: policy.rules.interrogativeVeto && interrogativeVeto(
                lines, leads: policy.rules.interrogativeLeads),
            selfPromoDemote: policy.rules.selfPromoDemote &&
                selfPromoDemote(lines, showTitle: showTitle,
                                phrases: policy.rules.selfPromotionPhrases,
                                actionWords: policy.rules.selfPromotionActionWords),
            entityRepetitionConfirm: policy.rules.entityRepetitionConfirm &&
                entityRepetitionConfirm(
                    lines,
                    minimumRepetitions: policy.rules.entityRepetitionMinimum,
                    stopwords: Set(policy.brandStopwords),
                    minimumTokenLength: policy.rules.entityMinimumTokenLength)
        )
    }

    /// Normalized entity tokens used by both the rule and the engine's
    /// rolling persistence feature. Only tokens that could plausibly name a
    /// sponsor are retained; numbers and ordinary stopwords are discarded.
    static func brandTokens(
        _ text: String,
        stopwords: Set<String>,
        minimumTokenLength: Int
    ) -> [String] {
        let normalized = AdDetector.normalize(text)
        let pieces = normalized.split { character in
            !(character.isLetter || character.isNumber || character == "-" || character == ".")
        }
        return pieces.compactMap { raw in
            var value = String(raw).trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
            if value.hasSuffix("'s") { value.removeLast(2) }
            guard value.count >= minimumTokenLength,
                  !value.allSatisfy(\.isNumber),
                  !stopwords.contains(value),
                  !value.contains("@") else { return nil }
            return value
        }
    }

    private static func hasCounterfactualMarker(
        _ value: String,
        markers: [String],
        ifWereWindowCharacters: Int
    ) -> Bool {
        if markers.contains(where: {
            let marker = AdDetector.normalize($0)
            return !marker.isEmpty && value.contains(marker)
        }) { return true }
        // Keep this bounded to the same sentence-like line. A transcript
        // line is already short; the bound prevents an unrelated "if ... were"
        // far away in a stitched line from vetoing an opener.
        guard ifWereWindowCharacters > 0,
              let ifRange = value.range(of: #"\bif\b"#, options: .regularExpression) else {
            return false
        }
        let suffix = String(value[ifRange.lowerBound...])
        guard suffix.count <= ifWereWindowCharacters else { return false }
        return suffix.range(of: #"\bwere\b"#, options: .regularExpression) != nil
    }

    private static func hasInterrogativeLead(_ value: String, leads: [String]) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return leads.contains { lead in
            let normalized = AdDetector.normalize(lead)
            return trimmed == normalized || trimmed.hasPrefix(normalized + " ")
        }
    }
}
