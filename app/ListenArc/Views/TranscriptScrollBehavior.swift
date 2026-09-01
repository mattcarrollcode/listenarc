import Foundation

/// Shared playback and restoration decisions for transcript-reading screens.
enum TranscriptScrollBehavior {
    static func currentLine(
        in document: TranscriptDocument,
        episodeGUID: String,
        playingGUID: String?,
        time: Double
    ) -> Int? {
        guard playingGUID == episodeGUID else { return nil }
        return document.lineIndex(at: time)
    }

    static func shouldShowJump(
        currentLine: Int?,
        visibleLines: Set<Int>,
        episodeGUID: String,
        playingGUID: String?
    ) -> Bool {
        guard playingGUID == episodeGUID, let currentLine else { return false }
        return !visibleLines.contains(currentLine)
    }

    static func restorationIndex(
        in document: TranscriptDocument,
        episodeGUID: String,
        playingGUID: String?,
        playhead: Double,
        didRestore: inout Bool
    ) -> Int? {
        guard !didRestore, !document.isEmpty,
              playingGUID == episodeGUID,
              let index = document.nearestLineIndex(at: playhead) else {
            return nil
        }
        didRestore = true
        return index
    }
}
