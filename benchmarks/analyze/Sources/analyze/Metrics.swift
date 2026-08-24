import Foundation
import Darwin

/// Process-level resource sampling. Everything here is available on iOS too
/// (mach task_info + ProcessInfo.thermalState), so the instrumentation itself
/// does not use any Mac-only affordance.
enum Proc {
    /// Current physical memory footprint in bytes (what Jetsam/`memory_limit` uses on iOS).
    static func physFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
    }

    /// Resident set size, and the high-water mark the kernel tracks for us.
    static func residentSize() -> (current: UInt64, max: UInt64) {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return (0, 0) }
        return (UInt64(info.resident_size), UInt64(info.resident_size_max))
    }

    static func cpuSeconds() -> (user: Double, system: Double) {
        var u = rusage()
        guard getrusage(RUSAGE_SELF, &u) == 0 else { return (0, 0) }
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return (s(u.ru_utime), s(u.ru_stime))
    }

    static func thermalStateName() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
}

/// Samples memory + thermal state on a background task for the life of a run.
final class ResourceSampler: @unchecked Sendable {
    struct Sample: Codable {
        let t: Double
        let physFootprintBytes: UInt64
        let residentBytes: UInt64
        let thermalState: String
        let lowPowerMode: Bool
    }

    private let lock = NSLock()
    private var samples: [Sample] = []
    private var task: Task<Void, Never>?
    private let start = Date()

    func startSampling(every interval: Double = 1.0) {
        task = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                self?.snapshot()
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    func snapshot() {
        let r = Proc.residentSize()
        let s = Sample(t: Date().timeIntervalSince(start),
                       physFootprintBytes: Proc.physFootprint(),
                       residentBytes: r.current,
                       thermalState: Proc.thermalStateName(),
                       lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
        lock.lock(); samples.append(s); lock.unlock()
    }

    func stop() { task?.cancel(); task = nil; snapshot() }

    var summary: (peakPhys: UInt64, peakRSS: UInt64, thermalStates: [String], count: Int) {
        lock.lock(); defer { lock.unlock() }
        return (samples.map(\.physFootprintBytes).max() ?? 0,
                samples.map(\.residentBytes).max() ?? 0,
                Array(Set(samples.map(\.thermalState))).sorted(),
                samples.count)
    }

    var allSamples: [Sample] { lock.lock(); defer { lock.unlock() }; return samples }
}
