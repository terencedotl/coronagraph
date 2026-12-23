import AppKit
import Darwin
import IOKit
import IOKit.ps

final class SystemSampler: @unchecked Sendable {
    private var cpuTicks: [UInt32]?
    private var accelerator: io_service_t = 0
    private var nextAcceleratorSearch: TimeInterval = 0
    private let host = mach_host_self()

    deinit {
        if accelerator != 0 { IOObjectRelease(accelerator) }
        mach_port_deallocate(mach_task_self_, host)
    }

    func read() -> (Hardware, CounterSnapshot?) {
        var hardware = Hardware()
        hardware.cpu = readCPU()
        hardware.memoryUsed = readMemory(total: hardware.memoryTotal)
        hardware.memoryPressure = readMemoryPressure()
        hardware.swapUsed = readSwap()
        hardware.gpu = readGPU()
        hardware.battery = readBattery()
        return (hardware, readInterfaces())
    }

    func reset() {
        cpuTicks = nil
        nextAcceleratorSearch = 0
    }

    private func readCPU() -> Int? {
        var load = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: load) / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &load) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { cpuTicks = nil; return nil }

        let current = [load.cpu_ticks.0, load.cpu_ticks.1, load.cpu_ticks.2, load.cpu_ticks.3]
        let previous = cpuTicks
        cpuTicks = current
        guard let previous else { return nil }
        let deltas = zip(current, previous).map { UInt64($0 &- $1) }
        let total = deltas.reduce(0, +)
        guard total > 0 else { return nil }
        let idle = deltas[Int(CPU_STATE_IDLE)]
        return Int((100 * Double(total - idle) / Double(total)).rounded())
    }

    private func readMemory(total: UInt64) -> UInt64? {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let applicationPages = stats.internal_page_count - min(stats.internal_page_count, stats.purgeable_count)
        let pages = UInt64(applicationPages) + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)
        var pageSize: vm_size_t = 0
        guard host_page_size(host, &pageSize) == KERN_SUCCESS else { return nil }
        return min(total, pages * UInt64(pageSize))
    }

    private func readMemoryPressure() -> MemoryPressure? {
        var level: UInt32 = 0
        var size = MemoryLayout.size(ofValue: level)
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0,
              size == MemoryLayout.size(ofValue: level) else { return nil }
        switch UInt(level) {
        case DispatchSource.MemoryPressureEvent.normal.rawValue: return .normal
        case DispatchSource.MemoryPressureEvent.warning.rawValue: return .warning
        case DispatchSource.MemoryPressureEvent.critical.rawValue: return .critical
        default: return nil
        }
    }

    private func readSwap() -> UInt64? {
        var usage = xsw_usage()
        var size = MemoryLayout.size(ofValue: usage)
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0,
              size == MemoryLayout.size(ofValue: usage) else { return nil }
        return usage.xsu_used
    }

    private func readGPU() -> Int? {
        if accelerator != 0 {
            if let value = utilization(of: accelerator) { return value }
            IOObjectRelease(accelerator)
            accelerator = 0
        }

        let uptime = ProcessInfo.processInfo.systemUptime
        guard uptime >= nextAcceleratorSearch else { return nil }
        nextAcceleratorSearch = uptime + 30

        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator)
            == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }

        while case let service = IOIteratorNext(iterator), service != 0 {
            if let value = utilization(of: service) {
                accelerator = service
                return value
            }
            IOObjectRelease(service)
        }
        return nil
    }

    private func utilization(of service: io_service_t) -> Int? {
        // The driver supplies this counter when it supports device-wide utilization.
        guard let properties = IORegistryEntryCreateCFProperty(
            service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? [String: Any],
              let value = properties["Device Utilization %"] as? Int,
              (0...100).contains(value) else { return nil }
        return value
    }

    private func readBattery() -> Battery? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() else { return nil }
        for source in sources as NSArray {
            guard let values = IOPSGetPowerSourceDescription(info, source as CFTypeRef)?
                .takeUnretainedValue() as? [String: Any],
                values[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                let current = values[kIOPSCurrentCapacityKey] as? Int,
                let maximum = values[kIOPSMaxCapacityKey] as? Int, maximum > 0 else { continue }
            let percent = min(100, max(0, Int((100 * Double(current) / Double(maximum)).rounded())))
            let powerSource: Battery.PowerSource = switch values[kIOPSPowerSourceStateKey] as? String {
            case kIOPSACPowerValue: .adapter
            case kIOPSBatteryPowerValue: .battery
            default: .unknown
            }
            return Battery(percent: percent, powerSource: powerSource,
                           isCharging: values[kIOPSIsChargingKey] as? Bool, isFull: current >= maximum,
                           minutesToFull: values[kIOPSTimeToFullChargeKey] as? Int,
                           minutesToEmpty: values[kIOPSTimeToEmptyKey] as? Int)
        }
        return nil
    }

    private func readInterfaces() -> CounterSnapshot? {
        let physical = Set(ProcessTraffic.physicalInterfaces().map { if_nametoindex($0) })

        var mib = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var length = 0
        guard sysctl(&mib, u_int(mib.count), nil, &length, nil, 0) == 0, length > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: length)
        guard sysctl(&mib, u_int(mib.count), &buffer, &length, nil, 0) == 0 else { return nil }

        return buffer.withUnsafeBytes { data in
            var result: [String: Counter] = [:]
            var offset = 0
            while offset + 4 <= length {
                let size = Int(data.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                guard size >= 4, offset + size <= length else { return nil }
                if data[offset + 3] == UInt8(RTM_IFINFO2), size >= MemoryLayout<if_msghdr2>.size {
                    let info = data.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    let flags = IFF_UP | IFF_RUNNING
                    if physical.contains(UInt32(info.ifm_index)), info.ifm_flags & flags == flags {
                        result[String(info.ifm_index)] = Counter(
                            app: .all, bytes: Bytes(down: info.ifm_data.ifi_ibytes, up: info.ifm_data.ifi_obytes)
                        )
                    }
                }
                offset += size
            }
            return CounterSnapshot(counters: result)
        }
    }
}
