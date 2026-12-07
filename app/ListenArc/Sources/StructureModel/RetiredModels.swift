import Foundation

/// Builds before the structure model installed a ModernBERT ad model in
/// Documents and compiled it into Caches. Nothing reads those files now, so
/// delete them rather than leave ~300 MB behind in the user's backups.
nonisolated enum RetiredModels {
    static func removeIfPresent(fileManager: FileManager = .default) {
        let documents = URL.documentsDirectory
        var paths = [
            documents.appending(path: "models"),
            documents.appending(path: "models.previous"),
            URL.cachesDirectory.appending(path: "ModernBERTCompiled"),
        ]
        let names = (try? fileManager.contentsOfDirectory(atPath: documents.path)) ?? []
        paths += names.filter { $0.hasPrefix("models.unsupported-") }.map { documents.appending(path: $0) }
        let present = paths.filter { fileManager.fileExists(atPath: $0.path) }
        guard !present.isEmpty else { return }
        var failed = 0
        for url in present where (try? fileManager.removeItem(at: url)) == nil { failed += 1 }
        Diagnostics.emit("retired_models.remove", outcome: failed == 0 ? "succeeded" : "failed",
                         fields: ["count": "\(present.count)", "failed": "\(failed)"])
    }
}
