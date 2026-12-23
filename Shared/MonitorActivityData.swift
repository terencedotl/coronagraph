import Foundation

struct ActivitySnapshot: Codable, Hashable, Sendable {
    var cpu: Int?
    var memory: Int?
    var battery: Int?
    var batterySymbol: String?
    var download: String
    var upload: String
    var sampledAt: Date
}

#if PULSE_NATIVE_ACTIVITY
import ActivityKit

@available(macOS 27.3, *)
struct MonitorActivityData: ActivityAttributes {
    typealias ContentState = ActivitySnapshot
}
#endif
