import SwiftUI
import WidgetKit
import PingScopeExtensionSupport

struct MediumWidgetView: View {
    let entry: WidgetEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let snapshot = entry.snapshot, !snapshot.hosts.isEmpty {
                let healthByHostID = snapshot.healthByHostID
                let presentation = snapshot.graphPresentation
                WidgetHostKey(presentation: presentation, healthByHostID: healthByHostID)

                HStack(spacing: 8) {
                    if WidgetFamilyRenderPolicy.forFamily(.medium).showsSparkline {
                        WidgetMultiHostLatencyGraph(presentation: presentation)
                            .frame(height: 28)
                    }
                    WidgetStaleBadge(isStale: entry.isStale, label: entry.statusLabel)
                }
            } else if let rows = entry.data?.hostResults, !rows.isEmpty {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(rows.prefix(3), id: \.host.id) { host, result in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(WidgetStatusStyle.color(for: result))
                                    .frame(width: 7, height: 7)

                                Text(host.name)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                            }

                            if let latency = result.latencyMS {
                                Text("\(Int(latency.rounded()))ms")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(.secondary)
                            } else {
                                Text(result.missingLatencyLabel)
                                    .font(.caption2)
                                    .foregroundColor(result.isSuccess ? .secondary : .red)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                Spacer(minLength: 0)
                WidgetStaleBadge(isStale: entry.isStale, label: entry.statusLabel)
            } else {
                Text("No monitoring data")
                WidgetStaleBadge(isStale: entry.isStale, label: entry.statusLabel)
            }
        }
        .opacity(entry.isStale ? 0.6 : 1.0)
        .containerBackground(for: .widget) {
            WidgetStatusStyle.backgroundColor
        }
        .widgetURL(URL(string: "pingscope://open"))
    }
}
