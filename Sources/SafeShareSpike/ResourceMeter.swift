import Darwin
import Foundation

/// Measures this process's CPU use and memory.
/// CPU % is per core (100% = one full core), like Activity Monitor's "% CPU".
/// Work Vision does on the Neural Engine or GPU is not counted here; Activity
/// Monitor's Energy tab gives the full picture.
final class ResourceMeter {
    struct Sample {
        let cpuPercent: Double      // since the previous sample
        let cpuAvg60s: Double       // average over the last 60 samples
        let memoryMB: Double        // physical footprint
    }

    private var lastCPU = ResourceMeter.cpuSeconds()
    private var lastWall = Clock.now()
    private var history: [Double] = []

    func sample() -> Sample {
        let cpu = Self.cpuSeconds()
        let wall = Clock.now()
        let elapsed = Clock.ms(from: lastWall, to: wall) / 1000
        let pct = elapsed > 0 ? (cpu - lastCPU) / elapsed * 100 : 0
        lastCPU = cpu
        lastWall = wall
        history.append(pct)
        if history.count > 60 { history.removeFirst(history.count - 60) }
        return Sample(cpuPercent: pct,
                      cpuAvg60s: history.reduce(0, +) / Double(history.count),
                      memoryMB: Self.footprintMB())
    }

    /// User + system CPU time used by this process so far, in seconds.
    static func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        func s(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
        return s(u.ru_utime) + s(u.ru_stime)
    }

    /// Physical memory footprint (what Activity Monitor shows as "Memory").
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }
}
