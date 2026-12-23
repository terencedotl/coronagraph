import AppKit
import CryptoKit
import Darwin
import Foundation
import Synchronization
import SystemConfiguration

struct ApplicationIdentity {
    static func executablePath(for pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let count = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard count > 0, count <= buffer.count else { return nil }
        return buffer.withUnsafeBytes { String(decoding: $0.prefix(Int(count)), as: UTF8.self) }
    }

    static func processString(_ buffer: [CChar]) -> String {
        String(decoding: buffer.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    func resolve(path: String?, processName: String?) -> Application {
        if let path, path.hasPrefix("/") {
            let canonical = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
            let parts = (canonical as NSString).pathComponents
            for index in parts.indices where parts[index].hasSuffix(".app") && index + 2 < parts.count
                && parts[index + 1] == "Contents" {
                let appPath = NSString.path(withComponents: Array(parts[...index]))
                guard let bundle = Bundle(path: appPath), let id = bundle.bundleIdentifier,
                      bundle.object(forInfoDictionaryKey: "CFBundlePackageType") as? String == "APPL" else { continue }
                let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                    ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
                    ?? (parts[index] as NSString).deletingPathExtension
                return .bundled(id, name: name)
            }
            let digest = SHA256.hash(data: Data(path.utf8))
            return Application(id: "executable:\(digest)", name: (path as NSString).lastPathComponent)
        }
        if let processName, !processName.isEmpty {
            return Application(id: "process:\(processName)", name: processName)
        }
        return .unknown
    }
}

enum ProcessAncestry {
    struct Process: Equatable {
        let parent: Int32
        let start: Date
        let path: String

        static func read(_ pid: Int32) -> Self? {
            guard pid > 1, let info = ProcessTraffic.processInfo(pid: pid),
                  let path = ApplicationIdentity.executablePath(for: pid) else { return nil }
            // Terminal sessions can pass through the system's root-owned login helper.
            let uid = info.kp_eproc.e_ucred.cr_uid
            guard uid == getuid() || (uid == 0 && path == "/usr/bin/login") else { return nil }
            let start = info.kp_proc.p_starttime
            return Self(parent: info.kp_eproc.e_ppid,
                        start: Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000),
                        path: path)
        }
    }

    private static let agents: Set<String> = ["codex", "claude", "gemini"]
    private static let tools: Set<String> = [
        "curl", "wget", "git", "git-remote-http", "git-remote-https", "ssh", "scp", "rsync",
        "node", "bun", "deno", "ruby", "uv", "pip", "pip3", "npm", "pnpm", "yarn"
    ]

    static func isTool(_ app: Application) -> Bool {
        guard app.bundleIdentifier == nil, app.hasKnownIdentity else { return false }
        let name = app.name.lowercased()
        return tools.contains(name) || (name.hasPrefix("python") &&
            name.dropFirst("python".count).allSatisfy { $0.isNumber || $0 == "." })
    }

    static func initiator(pid: Int32, executor: Application, start: Date,
                          read: (Int32) -> Process? = Process.read) -> Application? {
        guard isTool(executor), let child = read(pid), child.start == start else { return nil }
        let identity = ApplicationIdentity()
        guard identity.resolve(path: child.path, processName: nil).id == executor.id else { return nil }
        var chain = [pid: child]
        var current = child
        while current.parent > 1, chain[current.parent] == nil {
            let parent = current.parent
            guard let process = read(parent), process.start <= current.start else { return nil }
            chain[parent] = process
            let app = identity.resolve(path: process.path, processName: nil)
            if app.bundleIdentifier != nil || agents.contains(app.name.lowercased()) {
                // Recheck the entire chain after walking it to reject exit, exec and reparent races.
                guard chain.allSatisfy({ read($0.key) == $0.value }) else { return nil }
                return app
            }
            current = process
        }
        return nil
    }
}

enum CollectorError: Error {
    case invalidResponse
    case unavailable
    case authentication
}

enum CommandOutput {
    static let maximumBytes = 8_000_000

    static func read(_ executable: String, arguments: [String], timeout: TimeInterval = 2) throws -> Data {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ["LANG": "C", "LC_ALL": "C", "PATH": "/usr/bin:/bin"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()

        let timeoutTask = DispatchWorkItem {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timeoutTask)
        defer {
            timeoutTask.cancel()
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }

        var data = Data()
        while let chunk = try output.fileHandleForReading.read(upToCount: 65_536), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= maximumBytes else { throw CollectorError.invalidResponse }
            try Task.checkCancellation()
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CollectorError.unavailable }
        return data
    }
}

enum ProcessTraffic {
    static let columns = "interface,bytes_in,bytes_out"
    static let header = "," + columns + ","
    private static let legacyHeader = ",bytes_in,bytes_out,"

    static func physicalInterfaces() -> Set<String> {
        let interfaces = SCNetworkInterfaceCopyAll() as NSArray
        return Set(interfaces.compactMap { item in
            let interface = item as! SCNetworkInterface
            guard let type = SCNetworkInterfaceGetInterfaceType(interface),
                  type == kSCNetworkInterfaceTypeIEEE80211 || type == kSCNetworkInterfaceTypeEthernet,
                  let name = SCNetworkInterfaceGetBSDName(interface) else { return nil }
            return name as String
        })
    }

    static func snapshot() throws -> CounterSnapshot {
        try Task.checkCancellation()
        // The one-shot fallback has its own cumulative baseline.
        let arguments = ["-n", "-L", "1", "-x", "-J", columns]
        let timestamp = Date.now
        let uptime = ProcessInfo.processInfo.systemUptime
        let data = try CommandOutput.read("/usr/bin/nettop", arguments: arguments)
        guard let csv = String(data: data, encoding: .utf8) else { throw CollectorError.invalidResponse }
        var counters = try parse(csv, identify: identify)
        for (id, counter) in counters where counter.start.map({ $0 > timestamp }) == true {
            counters[id]?.app = .unknown
            counters[id]?.start = nil
            counters[id]?.connections = nil
        }
        return CounterSnapshot(counters: counters, wallTime: timestamp, uptime: uptime,
                               physicalInterfaces: csv.hasPrefix(header) ? physicalInterfaces() : nil)
    }

    static func parse(
        _ csv: String,
        identify: (Int32, String) -> (Application, Date?), strict: Bool = false
    ) throws -> [String: Counter] {
        let lines = csv.split(whereSeparator: \.isNewline)
        guard let first = lines.first, first == header || first == legacyHeader,
              !lines.dropFirst().contains(where: { $0 == header || $0 == legacyHeader }) else {
            throw CollectorError.invalidResponse
        }
        let hasInterface = first == header
        let trailingFields = hasInterface ? 3 : 2
        var counters: [String: Counter] = [:]
        var parent: String?
        for line in lines.dropFirst() {
            var columns = line.split(separator: ",", omittingEmptySubsequences: false)
            if columns.last?.isEmpty == true { columns.removeLast() }
            guard columns.count > trailingFields else {
                if strict { throw CollectorError.invalidResponse }
                parent = nil
                continue
            }
            let identifier = columns.dropLast(trailingFields).joined(separator: ",")
            let interface = hasInterface && !columns[columns.count - 3].isEmpty
                ? String(columns[columns.count - 3]) : nil
            let bytes = UInt64(columns[columns.count - 2]).flatMap { down in
                UInt64(columns[columns.count - 1]).map { Bytes(down: down, up: $0) }
            }
            if identifier.contains("<->") {
                if strict, parent == nil { throw CollectorError.invalidResponse }
                if let parent, let bytes {
                    let existing = counters[parent]?.connections?[identifier]
                    let observedInterface = existing == nil || existing?.interface == interface ? interface : nil
                    counters[parent]?.connections?[identifier] = ConnectionCounter(endpoint: destination(of: identifier),
                        bytes: (existing?.bytes ?? Bytes()) + bytes, interface: observedInterface)
                }
                continue
            }
            parent = nil
            guard let dot = identifier.lastIndex(of: "."),
                  let pid = Int32(identifier[identifier.index(after: dot)...]), pid >= 0,
                  let bytes else {
                if strict { throw CollectorError.invalidResponse }
                continue
            }
            if strict, counters[identifier] != nil { throw CollectorError.invalidResponse }
            let (app, start) = identify(pid, String(identifier[..<dot]))
            let initiator = start.flatMap { ProcessAncestry.initiator(pid: pid, executor: app, start: $0) }
            counters[identifier] = Counter(app: app, bytes: bytes, start: start, connections: [:], initiator: initiator)
            parent = identifier
        }
        guard lines.count <= 1 || !counters.isEmpty else { throw CollectorError.invalidResponse }
        return counters
    }

    private static func destination(of identifier: String) -> String? {
        let parts = identifier.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, ["tcp4", "udp4", "tcp6", "udp6"].contains(parts[0]),
              let arrow = parts[1].range(of: "<->") else { return nil }
        let remote = parts[1][arrow.upperBound...]
        let ipv6 = parts[0].hasSuffix("6")
        guard let separator = remote.lastIndex(of: ipv6 ? "." : ":"),
              let port = UInt16(remote[remote.index(after: separator)...]), port > 0 else { return nil }
        let host = String(remote[..<separator])
        if ipv6 {
            var address = in6_addr()
            let base = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? ""
            guard inet_pton(AF_INET6, base, &address) == 1 else { return nil }
            return "[\(host)]:\(port)"
        }
        var address = in_addr()
        guard inet_pton(AF_INET, host, &address) == 1 else { return nil }
        return "\(host):\(port)"
    }

    static func reverseName(for endpoint: String) -> String? {
        guard let separator = endpoint.lastIndex(of: ":") else { return nil }
        let host = endpoint[..<separator].trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_flags = AI_NUMERICHOST
        var address: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &address) == 0, let address else { return nil }
        defer { freeaddrinfo(address) }
        var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address.pointee.ai_addr, address.pointee.ai_addrlen,
                          &name, socklen_t(name.count), nil, 0, NI_NAMEREQD) == 0 else { return nil }
        let value = ApplicationIdentity.processString(name)
        return value.isEmpty || value == host ? nil : value
    }

    static func processStart(pid: Int32) -> Date? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_start_tvsec > 0 {
            return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec)
                        + Double(info.pbi_start_tvusec) / 1_000_000)
        }
        // proc_pidinfo can deny access to system daemons running under another user.
        guard let start = processInfo(pid: pid)?.kp_proc.p_starttime else { return nil }
        return Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000)
    }

    fileprivate static func processInfo(pid: Int32) -> kinfo_proc? {
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var process = kinfo_proc()
        var length = MemoryLayout<kinfo_proc>.size
        guard sysctl(&mib, u_int(mib.count), &process, &length, nil, 0) == 0,
              length == MemoryLayout<kinfo_proc>.size, process.kp_proc.p_pid == pid,
              process.kp_proc.p_starttime.tv_sec > 0 else { return nil }
        return process
    }

    private static func identify(pid: Int32, name: String) -> (Application, Date?) {
        guard let before = processStart(pid: pid) else { return (.unknown, nil) }
        let path = ApplicationIdentity.executablePath(for: pid)
        guard before == processStart(pid: pid) else { return (.unknown, nil) }
        return (ApplicationIdentity().resolve(path: path, processName: name), before)
    }

    static func deltaSnapshot(_ report: NettopReport) throws -> CounterSnapshot {
        var applications: [String: Application] = [:]
        let resolver = ApplicationIdentity()
        let counters = try parse(report.csv, identify: { pid, _ in
            guard let before = processStart(pid: pid),
                  before <= report.wallTime,
                  let path = ApplicationIdentity.executablePath(for: pid),
                  before == processStart(pid: pid) else { return (.unknown, nil) }
            let app = applications[path] ?? resolver.resolve(path: path, processName: nil)
            applications[path] = app
            return (app, before)
        }, strict: true)
        return CounterSnapshot(counters: counters, wallTime: report.wallTime, uptime: report.uptime,
                               physicalInterfaces: report.csv.hasPrefix(header) ? physicalInterfaces() : nil)
    }
}

// The next header confirms a complete report; a partial tail is never published.
struct NettopReport: Sendable {
    var csv: String
    var wallTime: Date
    var uptime: TimeInterval
}

struct NettopFramer {
    private var pending = Data()
    private var frame = Data()
    private var stamp: (Date, TimeInterval)?
    private let header = Data(ProcessTraffic.header.utf8)

    mutating func append(_ data: Data, at wallTime: Date, uptime: TimeInterval) throws -> [NettopReport] {
        pending.append(data)
        var reports: [NettopReport] = []
        var cursor = pending.startIndex
        while let newline = pending[cursor...].firstIndex(of: 10) {
            var line = pending[cursor..<newline]
            if line.last == 13 { line = line.dropLast() }
            cursor = pending.index(after: newline)
            if line == header {
                if let stamp {
                    guard let csv = String(data: frame, encoding: .utf8) else { throw CollectorError.invalidResponse }
                    reports.append(NettopReport(csv: csv, wallTime: stamp.0, uptime: stamp.1))
                }
                stamp = (wallTime, uptime)
                frame = header
                frame.append(10)
            } else {
                guard stamp != nil else { throw CollectorError.invalidResponse }
                frame.append(contentsOf: line)
                frame.append(10)
            }
            guard frame.count <= CommandOutput.maximumBytes else { throw CollectorError.invalidResponse }
        }
        pending.removeSubrange(..<cursor)
        guard pending.count + frame.count <= CommandOutput.maximumBytes else { throw CollectorError.invalidResponse }
        return reports
    }
}

struct NettopDeltaTracker {
    private var previous: CounterSnapshot?

    mutating func accept(_ current: CounterSnapshot) throws -> TrafficInterval? {
        defer { previous = current }
        guard let previous else { return nil } // the first delta-mode report is cumulative
        let elapsed = current.uptime - previous.uptime
        let wallElapsed = current.wallTime.timeIntervalSince(previous.wallTime)
        guard elapsed >= 1, elapsed <= TrafficSource.processes.interval * 3,
              wallElapsed > 0, abs(elapsed - wallElapsed) < 1 else { throw CollectorError.unavailable }

        var rows: [String: TrafficRow] = [:]
        var endpoints: [String: [String: Bytes]] = [:]
        for (id, counter) in current.counters where counter.bytes != Bytes() {
            // A departed or newly reused PID cannot establish the identity of the entire delta.
            let old = previous.counters[id]
            let verified = counter.start.map { $0 <= previous.wallTime } == true
                && (old == nil || (old?.start == counter.start && old?.app.id == counter.app.id))
            let app = verified ? counter.app : .unknown
            var row = rows[app.id] ?? TrafficRow(app: app, bytes: Bytes())
            row.bytes = row.bytes + counter.bytes
            if let physical = current.physicalInterfaces {
                var direct = row.direct ?? TrafficBreakdown()
                if verified, app.hasKnownIdentity {
                    let connections = (counter.connections ?? [:]).map { id, connection -> ConnectionCounter in
                        var value = connection
                        if let previous = old?.connections?[id], previous.interface != connection.interface {
                            value.interface = nil
                        }
                        return value
                    }
                    let measured = TrafficBreakdown.measure(connections, physical: physical, budget: counter.bytes)
                    direct.add(measured)
                    if let initiator = counter.stableInitiator(previous: old), measured.bytes != Bytes() {
                        row.initiators[initiator, default: TrafficBreakdown()].add(measured)
                    }
                }
                row.direct = direct
            }
            rows[app.id] = row

            guard verified else { continue }
            var details: [String: Bytes] = [:]
            for connection in counter.connections?.values ?? Dictionary<String, ConnectionCounter>().values {
                guard let endpoint = connection.endpoint else { continue }
                details[endpoint, default: Bytes()] = details[endpoint, default: Bytes()] + connection.bytes
            }
            let total = details.values.reduce(Bytes(), +)
            // Directional mismatch invalidates only that direction's attribution, not the process total.
            for (endpoint, bytes) in details {
                let accepted = Bytes(down: total.down <= counter.bytes.down ? bytes.down : 0,
                                     up: total.up <= counter.bytes.up ? bytes.up : 0)
                if accepted != Bytes() {
                    endpoints[app.id, default: [:]][endpoint, default: Bytes()] =
                        endpoints[app.id, default: [:]][endpoint, default: Bytes()] + accepted
                }
            }
        }
        for (id, details) in endpoints {
            rows[id]?.destinations = details.map { DestinationTraffic(endpoint: $0.key, bytes: $0.value) }
        }
        return TrafficInterval(start: previous.wallTime, end: current.wallTime, elapsed: elapsed,
                               rows: Array(rows.values))
    }
}

// The system PTY relay gives nettop a blocking terminal and observes parent-pipe closure.
final class NettopCollector: Sendable {
    let intervals: AsyncThrowingStream<TrafficInterval, Error>
    private let cancelled = Mutex(false)
    private let completion = DispatchGroup()

    init() {
        let (stream, continuation) = AsyncThrowingStream<TrafficInterval, Error>.makeStream(bufferingPolicy: .bufferingOldest(4))
        intervals = stream
        continuation.onTermination = { [self] _ in cancelled.withLock { $0 = true } }
        completion.enter()
        DispatchQueue.global(qos: .utility).async { [self] in
            defer { completion.leave() }
            do {
                try collect(continuation)
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
    }

    func stop() async {
        cancelled.withLock { $0 = true }
        await withCheckedContinuation { continuation in
            completion.notify(queue: .global(qos: .utility)) { continuation.resume() }
        }
    }

    private var stopped: Bool { cancelled.withLock { $0 } }

    private func collect(_ continuation: AsyncThrowingStream<TrafficInterval, Error>.Continuation) throws {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        process.arguments = ["-q", "/dev/null", "/usr/bin/nettop", "-n", "-x", "-d", "-L", "0",
                             "-s", String(Int(TrafficSource.processes.interval)), "-J", ProcessTraffic.columns]
        process.environment = ["LANG": "C", "LC_ALL": "C", "PATH": "/usr/bin:/bin"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard !stopped else { return }
        try process.run()
        var ownedChild: NettopChild?
        defer {
            Self.reap(process, input: input, child: ownedChild)
            try? output.fileHandleForReading.close()
        }
        guard let relayStart = ProcessTraffic.processStart(pid: process.processIdentifier) else {
            throw CollectorError.unavailable
        }
        let relay = NettopChild(pid: process.processIdentifier, start: relayStart, executable: "/usr/bin/script")
        let fd = output.fileHandleForReading.fileDescriptor
        var framer = NettopFramer()
        var tracker = NettopDeltaTracker()
        var lastReport = ProcessInfo.processInfo.systemUptime
        var lastCheck = lastReport
        var health = NettopHealth()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while !stopped {
            let now = ProcessInfo.processInfo.systemUptime
            guard process.isRunning, now - lastReport <= 8 else { throw CollectorError.unavailable }
            if ownedChild == nil { ownedChild = NettopChild.find(parent: process.processIdentifier) }
            if now - lastCheck >= 5 {
                guard let child = ownedChild, let sample = child.sample(), let relaySample = relay.sample() else {
                    throw CollectorError.unavailable
                }
                let combined = NettopHealth.Sample(cpuSeconds: sample.cpuSeconds + relaySample.cpuSeconds,
                                                   footprint: sample.footprint + relaySample.footprint)
                guard health.accept(combined, at: now) else { throw CollectorError.unavailable }
                lastCheck = now
            }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 500)
            if ready < 0, errno == EINTR { continue }
            guard ready >= 0 else { throw CollectorError.unavailable }
            if ready == 0 { continue }
            let count = Darwin.read(fd, &chunk, chunk.count)
            guard count > 0 else { throw CollectorError.unavailable }
            let reports = try framer.append(Data(chunk.prefix(count)), at: .now,
                                            uptime: ProcessInfo.processInfo.systemUptime)
            for report in reports {
                let snapshot = try ProcessTraffic.deltaSnapshot(report)
                let interval = try tracker.accept(snapshot)
                lastReport = ProcessInfo.processInfo.systemUptime
                if let interval {
                    switch continuation.yield(interval) {
                    case .enqueued: break
                    case .terminated: return
                    case .dropped: throw CollectorError.unavailable
                    @unknown default: throw CollectorError.unavailable
                    }
                }
            }
        }
    }

    private static func reap(_ process: Process, input: Pipe, child: NettopChild?) {
        // Ask the relay to shut down via EOF, retaining the exact child identity for escalation.
        let owned = child ?? NettopChild.find(parent: process.processIdentifier)
        try? input.fileHandleForWriting.close()
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(350))
        while process.isRunning, ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.025) }
        if let remaining = owned ?? NettopChild.find(parent: process.processIdentifier), remaining.isCurrent {
            kill(remaining.pid, SIGKILL)
        }
        let finalDeadline = ContinuousClock.now.advanced(by: .milliseconds(350))
        while process.isRunning, ContinuousClock.now < finalDeadline { Thread.sleep(forTimeInterval: 0.025) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
    }
}

struct NettopChild {
    let pid: Int32
    let start: Date
    var executable = "/usr/bin/nettop"

    static func find(parent: Int32) -> Self? {
        var pids = [Int32](repeating: 0, count: 8)
        let count = pids.withUnsafeMutableBytes { proc_listchildpids(parent, $0.baseAddress, Int32($0.count)) }
        for pid in pids.prefix(max(0, Int(count))) where pid > 0 {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_ppid == UInt32(parent),
                  let start = ProcessTraffic.processStart(pid: pid),
                  ApplicationIdentity.executablePath(for: pid) == "/usr/bin/nettop",
                  ProcessTraffic.processStart(pid: pid) == start else { continue }
            return Self(pid: pid, start: start)
        }
        return nil
    }

    var isCurrent: Bool {
        ProcessTraffic.processStart(pid: pid) == start
            && ApplicationIdentity.executablePath(for: pid) == executable
            && ProcessTraffic.processStart(pid: pid) == start
    }

    func sample() -> NettopHealth.Sample? {
        guard isCurrent else { return nil }
        var info = rusage_info_v6()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
        }
        guard result == 0, info.ri_proc_exit_abstime == 0,
              ProcessTraffic.processStart(pid: pid) == start else { return nil }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let seconds = (Double(info.ri_user_time) + Double(info.ri_system_time))
            * Double(timebase.numer) / Double(max(1, timebase.denom)) / 1_000_000_000
        return .init(cpuSeconds: seconds, footprint: info.ri_phys_footprint)
    }
}

struct NettopHealth {
    struct Sample { var cpuSeconds: Double; var footprint: UInt64 }
    private var previous: (Sample, TimeInterval)?
    private var excessive = 0

    mutating func accept(_ sample: Sample, at uptime: TimeInterval) -> Bool {
        defer { previous = (sample, uptime) }
        guard sample.footprint <= 256 * 1024 * 1024 else { return false }
        guard let (old, when) = previous, uptime > when else { return true }
        guard sample.cpuSeconds >= old.cpuSeconds else { return false }
        let utilization = (sample.cpuSeconds - old.cpuSeconds) / (uptime - when)
        excessive = utilization > 0.8 ? excessive + 1 : 0
        return excessive < 2
    }
}
