import PingScopeCore
import PingScopeHistoryKit
import SwiftUI

struct AllHostStatusRow: View {
    let summary: HostStatusSummary
    let graphSeries: HostLatencyGraphSeries?
    var sparklineWidth = AllHostStatusRow.minimumSparklineWidth

    static let minimumSparklineWidth: CGFloat = 58
    static let maximumSparklineWidth: CGFloat = 240

    /// A share of the row, not whatever the host name leaves over: the width
    /// must be the same in every row or the sparklines start at different x.
    static func sparklineWidth(rowWidth: CGFloat) -> CGFloat {
        min(max((rowWidth * 0.3).rounded(), minimumSparklineWidth), maximumSparklineWidth)
    }

    var body: some View {
        let graphData = LatencyGraphData(samples: graphSeries?.samples ?? [])
        return HStack(spacing: 10) {
            Circle()
                .fill(identityColor)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(summary.name)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text.endpointCaption(summary.endpoint, underliningAddress: hostAddress)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .copyableAddress(hostAddress)
            }
            Spacer(minLength: 8)
            LatencySparkline(graphData: graphData, color: sparklineColor)
                .frame(width: sparklineWidth, height: 20)
                .opacity(graphData.hasLatencyData ? 1 : 0.18)
            VStack(alignment: .trailing, spacing: 1) {
                Text(summary.latencyText)
                    .font(.system(size: 15, weight: .semibold, design: .monospaced))
                    .foregroundStyle(identityColor)
                    .lineLimit(1)
            }
            .frame(width: 50, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(summary.accessibilityLabel)
        .help(summary.accessibilityLabel)
    }

    /// The summary only carries a formatted "METHOD address" endpoint string;
    /// prefer the series' raw host address and fall back to the last token.
    private var hostAddress: String {
        graphSeries?.host.address
            ?? summary.endpoint.split(separator: " ").last.map(String.init)
            ?? ""
    }

    private var sparklineColor: Color {
        identityColor
    }

    private var identityColor: Color {
        resolvedColor.swiftUIColor
    }

    var resolvedColor: ResolvedHostDisplayColor {
        graphSeries?.resolvedColor ?? summary.resolvedColor
    }
}

struct StarlinkTelemetrySummary: View {
    let presentation: StarlinkTelemetryPresentation

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Starlink")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            LazyVGrid(columns: [
                GridItem(.flexible(), alignment: .leading),
                GridItem(.flexible(), alignment: .leading),
                GridItem(.flexible(), alignment: .leading)
            ], alignment: .leading, spacing: 8) {
                item("State", presentation.state)
                item("Drop", presentation.dropRate)
                item("Obstructed", presentation.obstruction)
                item("Down", presentation.downlinkThroughput)
                item("Up", presentation.uplinkThroughput)
                item("Uptime", presentation.uptime)
            }
            if let alerts = presentation.alerts {
                Text(alerts)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            }
        }
        .padding(10)
        .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
    }

    private func item(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.monospacedDigit())
                .lineLimit(1)
        }
    }
}
