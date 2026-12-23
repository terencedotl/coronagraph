import ActivityKit
import SwiftUI
import WidgetKit

@main
struct MonitorWidgetBundle: WidgetBundle {
    var body: some Widget {
        MonitorWidget()
    }
}

struct MonitorWidget: Widget {
    private let detailsURL = URL(string: "coronagraph://monitor")

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MonitorActivityData.self) { context in
            summary(context)
                .padding()
                .widgetURL(detailsURL)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    value("arrow.down", context.isStale ? "—" : context.state.download)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    value("arrow.up", context.isStale ? "—" : context.state.upload)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    hardware(context)
                }
            } compactLeading: {
                value("arrow.down", context.isStale ? "—" : context.state.download)
                    .accessibilityLabel("下载 \(context.isStale ? NSLocalizedString("数据已过期", comment: "") : context.state.download)")
            } compactTrailing: {
                value("arrow.up", context.isStale ? "—" : context.state.upload)
                    .accessibilityLabel("上传 \(context.isStale ? NSLocalizedString("数据已过期", comment: "") : context.state.upload)")
            } minimal: {
                Image(systemName: "waveform.path")
                    .accessibilityLabel(Text(context.isStale ? NSLocalizedString("Coronagraph 数据已过期", comment: "") : "Coronagraph"))
            }
            .widgetURL(detailsURL)
        }
    }

    private func summary(_ context: ActivityViewContext<MonitorActivityData>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Coronagraph").font(.headline)
            HStack(spacing: 15) {
                value("arrow.down", context.isStale ? "—" : context.state.download)
                value("arrow.up", context.isStale ? "—" : context.state.upload)
            }
            hardware(context)
        }
    }

    @ViewBuilder private func hardware(_ context: ActivityViewContext<MonitorActivityData>) -> some View {
        if context.isStale {
            Text("数据已过期").font(.caption)
        } else {
            HStack(spacing: 14) {
                value("cpu", percent(context.state.cpu))
                    .accessibilityLabel("CPU \(percent(context.state.cpu))")
                value("memorychip", percent(context.state.memory))
                    .accessibilityLabel("内存 \(percent(context.state.memory))")
                value(context.state.batterySymbol ?? "battery.75percent", percent(context.state.battery))
                    .accessibilityLabel("电池 \(percent(context.state.battery))")
            }
        }
    }

    private func value(_ icon: String, _ text: String) -> some View {
        ViewThatFits(in: .horizontal) {
            Label(text, systemImage: icon)
                .fixedSize()
            Image(systemName: icon)
        }
        .font(.caption.monospacedDigit())
    }

    private func percent(_ value: Int?) -> String {
        value.map { "\($0)%" } ?? "—"
    }
}
