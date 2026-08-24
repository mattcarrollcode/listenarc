import Foundation
import Darwin

/// SpeechAnalyzer does the heavy lifting in a system XPC service, not in our
/// process. `getrusage(RUSAGE_SELF)` and our own task_info therefore massively
/// understate the real cost. This samples every process we can see and keeps the
/// high-water mark for the daemons that do speech / on-device-model work, so the
/// reported memory figure reflects what the OS actually spends.
/// proc_taskinfo reports CPU in mach absolute time units, NOT nanoseconds.
/// On Apple Silicon the timebase is 125/3 ns per tick, so treating the raw value
/// as nanoseconds understates CPU by ~42x.
let machTimebaseNanosPerTick: Double = {
    var tb = mach_timebase_info_data_t()
    mach_timebase_info(&tb)
    return Double(tb.numer) / Double(tb.denom)
}()

enum SystemSampler {
    /// Daemon name fragments that host on-device speech and generative model work.
    static let interesting = [
        "speech", "siri", "assistant", "corespeech", "ane", "modelcatalog",
        "generativeexperiences", "intelligenceflow", "mediaanalysis", "spotlight"
    ]

    struct ProcSample: Codable {
        let pid: Int32
        let name: String
        let residentBytes: UInt64
        let cpuSeconds: Double
    }

    static func snapshot() -> [ProcSample] {
        var count = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) / MemoryLayout<pid_t>.size + 64)
        count = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids,
                              Int32(pids.count * MemoryLayout<pid_t>.size))
        let n = Int(count) / MemoryLayout<pid_t>.size
        var out: [ProcSample] = []
        for i in 0..<n {
            let pid = pids[i]
            guard pid > 0 else { continue }
            var nameBuf = [CChar](repeating: 0, count: 4096)
            guard proc_name(pid, &nameBuf, UInt32(nameBuf.count)) > 0 else { continue }
            let name = String(cString: nameBuf)
            let lower = name.lowercased()
            guard interesting.contains(where: { lower.contains($0) }) else { continue }
            var ti = proc_taskinfo()
            let sz = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &ti, Int32(MemoryLayout<proc_taskinfo>.size))
            guard sz > 0 else { continue }
            out.append(ProcSample(pid: pid, name: name,
                                  residentBytes: ti.pti_resident_size,
                                  cpuSeconds: Double(ti.pti_total_user + ti.pti_total_system) * machTimebaseNanosPerTick / 1e9))
        }
        return out
    }
}

/// Tracks peak RSS and CPU delta per daemon name across a run.
final class DaemonTracker: @unchecked Sendable {
    struct Stat: Codable {
        var name: String
        var peakResidentBytes: UInt64
        var firstCPUSeconds: Double
        var lastCPUSeconds: Double
        var cpuDeltaSeconds: Double { lastCPUSeconds - firstCPUSeconds }
        enum CodingKeys: String, CodingKey {
            case name, peakResidentBytes, firstCPUSeconds, lastCPUSeconds
        }
    }
    private let lock = NSLock()
    private var stats: [String: Stat] = [:]

    func sample() {
        let snap = SystemSampler.snapshot()
        lock.lock(); defer { lock.unlock() }
        // Aggregate by name across pids (a daemon can respawn mid-run).
        var byName: [String: (rss: UInt64, cpu: Double)] = [:]
        for s in snap {
            var e = byName[s.name] ?? (0, 0)
            e.rss += s.residentBytes
            e.cpu += s.cpuSeconds
            byName[s.name] = e
        }
        for (name, v) in byName {
            if var existing = stats[name] {
                existing.peakResidentBytes = max(existing.peakResidentBytes, v.rss)
                existing.lastCPUSeconds = max(existing.lastCPUSeconds, v.cpu)
                stats[name] = existing
            } else {
                stats[name] = Stat(name: name, peakResidentBytes: v.rss,
                                   firstCPUSeconds: v.cpu, lastCPUSeconds: v.cpu)
            }
        }
    }

    /// Only report daemons that actually did work during the run.
    var active: [Stat] {
        lock.lock(); defer { lock.unlock() }
        return stats.values
            .filter { $0.cpuDeltaSeconds > 0.05 }
            .sorted { $0.cpuDeltaSeconds > $1.cpuDeltaSeconds }
    }
    var all: [Stat] { lock.lock(); defer { lock.unlock() }; return Array(stats.values) }
}
