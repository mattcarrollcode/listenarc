import Foundation

/// Fixed membership prevents newly queued episodes from moving a Live Activity
/// backwards. High-water marks retain completed work after presenter cleanup.
struct PreparationBatchProgress {
    let members: Set<String>
    private(set) var units: [String: Int64] = [:]
    var total: Int64 { Int64(max(1, members.count)) * 10_000 }
    var completed: Int64 { min(total - 1, units.values.reduce(0, +)) }

    mutating func update(_ id: String, fraction: Double, ready: Bool) {
        guard members.contains(id), fraction.isFinite else { return }
        let value: Int64 = ready ? 10_000 : min(9_999, max(0, Int64((fraction * 10_000).rounded())))
        units[id] = max(units[id] ?? 0, value)
    }
}
