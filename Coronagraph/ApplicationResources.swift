import Darwin
import Foundation
import IOKit

struct ApplicationResourceUsage: Identifiable, Sendable, Encodable {
    var app: Application
    var cpuPercent: Double?
    var cpuSeconds: Double?
    var memoryBytes: UInt64?
    var cpuMilliwatts: Double?
    var cpuJoules: Double?
    var memoryPeakBytes: UInt64?
    var gpuActivity: Double?
    var gpuShare: Double?

    var id: String { app.id }
}

struct ResourceReading: Sendable {
    var rows: [ApplicationResourceUsage]
    var timestamp: Date
    var elapsed: TimeInterval
}

struct MemoryAverageHistory: Sendable, Encodable {
    var minuteRows: [ApplicationResourceUsage] = []
    var dailyRows: [ApplicationResourceUsage] = []
    var excludedDailyRecords = false
}

struct ProcessResources: Sendable {
    struct Identity: Hashable, Sendable {
        var pid: Int32
        var start: UInt64
    }

    var app: Application
    var cpuTicks: UInt64
    var memoryBytes: UInt64
    var cpuEnergyNanojoules: UInt64
}

struct ApplicationResourceTracker {
    private var previous: [ProcessResources.Identity: ProcessResources] = [:]
    private var sampledAt: TimeInterval?

    mutating func accept(_ samples: [ProcessResources.Identity: ProcessResources],
                         at uptime: TimeInterval, timestamp: Date,
                         nanosecondsPerTick: Double) -> ResourceReading {
        let elapsed = sampledAt.map { uptime - $0 } ?? 0
        let hasInterval = elapsed >= 1 && elapsed <= 6
        let hasEnergy = samples.values.contains { $0.cpuEnergyNanojoules > 0 }
        var apps: [String: ApplicationResourceUsage] = [:]

        for (process, sample) in samples {
            var usage = apps[sample.app.id] ?? ApplicationResourceUsage(app: sample.app)
            usage.memoryBytes = (usage.memoryBytes ?? 0) + sample.memoryBytes
            if hasInterval, let prior = previous[process], prior.app.id == sample.app.id {
                if sample.cpuTicks >= prior.cpuTicks {
                    let delta = Double(sample.cpuTicks - prior.cpuTicks) * nanosecondsPerTick
                    usage.cpuPercent = (usage.cpuPercent ?? 0) + delta / (elapsed * 10_000_000)
                }
                if hasEnergy, sample.cpuEnergyNanojoules >= prior.cpuEnergyNanojoules {
                    let delta = Double(sample.cpuEnergyNanojoules - prior.cpuEnergyNanojoules)
                    usage.cpuMilliwatts = (usage.cpuMilliwatts ?? 0) + delta / (elapsed * 1_000_000)
                }
            }
            apps[sample.app.id] = usage
        }

        previous = samples
        sampledAt = uptime
        return ResourceReading(rows: Array(apps.values), timestamp: timestamp, elapsed: hasInterval ? elapsed : 0)
    }
}

// The driver counter is cumulative and does not expose an authoritative time unit.
struct GPUActivityTracker {
    struct Client: Hashable {
        let registryID: UInt64
        let process: ProcessResources.Identity
        let appID: String
        let counterCount: Int
    }

    private var previous: [Client: UInt64] = [:]

    mutating func accept(_ samples: [Client: UInt64], validInterval: Bool) -> [ProcessResources.Identity: Double] {
        defer { previous = samples }
        guard validInterval else { return [:] }
        var deltas: [ProcessResources.Identity: Double] = [:]
        for (client, value) in samples {
            guard let old = previous[client], value >= old else { continue }
            deltas[client.process, default: 0] += Double(value - old)
        }
        return deltas
    }

    static func addShares(_ rows: [ApplicationResourceUsage]) -> [ApplicationResourceUsage] {
        let total = rows.compactMap(\.gpuActivity).reduce(0, +)
        return rows.map {
            var row = $0
            row.gpuShare = total > 0 ? row.gpuActivity.map { 100 * $0 / total } : nil
            return row
        }
    }

    static func read(processes: [ProcessResources.Identity: ProcessResources]) -> [Client: UInt64] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else {
            return [:]
        }
        defer { IOObjectRelease(iterator) }
        let identities = Dictionary(processes.keys.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var samples: [Client: UInt64] = [:]
        while case let accelerator = IOIteratorNext(iterator), accelerator != 0 {
            defer { IOObjectRelease(accelerator) }
            var children: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &children) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(children) }
            while case let entry = IOIteratorNext(children), entry != 0 {
                defer { IOObjectRelease(entry) }
                guard IOObjectConformsTo(entry, "AGXDeviceUserClient") != 0 else { continue }
                guard let creator = IORegistryEntryCreateCFProperty(entry, "IOUserClientCreator" as CFString,
                            kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
                      creator.hasPrefix("pid "),
                      let pid = Int32(creator.dropFirst(4).prefix { $0.isNumber }),
                      let process = identities[pid],
                      let appID = processes[process]?.app.id,
                      let usage = IORegistryEntryCreateCFProperty(entry, "AppUsage" as CFString,
                            kCFAllocatorDefault, 0)?.takeRetainedValue() as? [[String: Any]],
                      !usage.isEmpty else { continue }
                let counts = usage.compactMap { ($0["accumulatedGPUTime"] as? NSNumber)?.uint64Value }
                guard counts.count == usage.count else { continue }
                var registryID: UInt64 = 0
                guard IORegistryEntryGetRegistryEntryID(entry, &registryID) == KERN_SUCCESS else { continue }
                samples[Client(registryID: registryID, process: process, appID: appID, counterCount: counts.count)] =
                    counts.reduce(0) { sum, value in
                        let (result, overflow) = sum.addingReportingOverflow(value)
                        return overflow ? .max : result
                    }
            }
        }
        return samples
    }
}

actor ApplicationResourceReader {
    private let nanosecondsPerTick: Double
    private var tracker = ApplicationResourceTracker()
    private var gpuTracker = GPUActivityTracker()
    private var applicationsByPath: [String: Application] = [:]
    private var cacheRefreshedAt: TimeInterval?
    init() {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        nanosecondsPerTick = Double(timebase.numer) / Double(max(1, timebase.denom))
    }

    func reset() {
        tracker = ApplicationResourceTracker()
        gpuTracker = GPUActivityTracker()
        applicationsByPath.removeAll()
        cacheRefreshedAt = nil
    }

    func sample() -> ResourceReading? {
        let uptime = Double(mach_continuous_time()) * nanosecondsPerTick / 1_000_000_000
        let timestamp = Date.now
        if cacheRefreshedAt.map({ uptime - $0 >= 60 }) ?? true {
            applicationsByPath.removeAll()
            cacheRefreshedAt = uptime
        }

        let estimatedCount = proc_listallpids(nil, 0)
        guard estimatedCount > 0 else { return unavailable() }
        var pids = [Int32](repeating: 0, count: Int(estimatedCount) + 128)
        var count = pids.withUnsafeMutableBytes { buffer in
            proc_listallpids(buffer.baseAddress, Int32(buffer.count))
        }
        if count >= pids.count {
            pids = [Int32](repeating: 0, count: pids.count * 2)
            count = pids.withUnsafeMutableBytes { buffer in
                proc_listallpids(buffer.baseAddress, Int32(buffer.count))
            }
        }
        guard count > 0, count < pids.count else { return unavailable() }

        var samples: [ProcessResources.Identity: ProcessResources] = [:]
        var currentPaths: [String: Application] = [:]
        let resolver = ApplicationIdentity()
        for pid in pids.prefix(Int(count)) where pid > 0 {
            var info = rusage_info_v6()
            let status = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V6, $0)
                }
            }
            guard status == 0, info.ri_proc_start_abstime > 0, info.ri_proc_exit_abstime == 0 else { continue }

            let app: Application
            if let path = ApplicationIdentity.executablePath(for: pid) {
                app = currentPaths[path] ?? applicationsByPath[path] ?? resolver.resolve(path: path, processName: nil)
                currentPaths[path] = app
            } else {
                var name = [CChar](repeating: 0, count: 256)
                let foundName = proc_name(pid, &name, UInt32(name.count)) > 0
                app = foundName ? resolver.resolve(path: nil, processName: ApplicationIdentity.processString(name)) : .unknown
            }

            let identity = ProcessResources.Identity(pid: pid, start: info.ri_proc_start_abstime)
            samples[identity] = ProcessResources(app: app, cpuTicks: info.ri_user_time + info.ri_system_time,
                                                 memoryBytes: info.ri_phys_footprint,
                                                 cpuEnergyNanojoules: info.ri_energy_nj)
        }
        guard !samples.isEmpty else { return unavailable() }

        applicationsByPath = currentPaths
        var reading = tracker.accept(samples, at: uptime, timestamp: timestamp, nanosecondsPerTick: nanosecondsPerTick)
        let gpu = gpuTracker.accept(GPUActivityTracker.read(processes: samples), validInterval: reading.elapsed > 0)
        let byApp = gpu.reduce(into: [String: Double]()) { values, entry in
            guard let app = samples[entry.key]?.app else { return }
            values[app.id, default: 0] += entry.value
        }
        for index in reading.rows.indices { reading.rows[index].gpuActivity = byApp[reading.rows[index].id] }
        reading.rows = GPUActivityTracker.addShares(reading.rows)
        return reading
    }

    private func unavailable() -> ResourceReading? {
        reset()
        return nil
    }
}
