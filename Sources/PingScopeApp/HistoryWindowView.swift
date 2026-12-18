import MapKit
import PingScopeCore
import PingScopeHistoryKit
import SwiftUI

struct HistoryWindowView: View {
    @ObservedObject var model: PingScopeModel
    @State private var reportPresentation: MacHistoryReportPresentation?

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            ScrollView {
                Group {
                    if model.isLoadingHistorySurface, model.historySurfacePresentation == nil {
                        ProgressView("Loading history…")
                            .frame(maxWidth: .infinity, minHeight: 360)
                    } else if let presentation = model.historySurfacePresentation,
                              !presentation.samples.isEmpty {
                        content(presentation)
                    } else {
                        ContentUnavailableView(
                            "No History Yet",
                            systemImage: "chart.xyaxis.line",
                            description: Text("Ping samples for this host and range will appear here as they are collected.")
                        )
                        .frame(maxWidth: .infinity, minHeight: 360)
                    }
                }
                .padding(22)
            }
        }
        .frame(minWidth: 760, minHeight: 580)
        .background(Color(nsColor: .windowBackgroundColor))
        // History is prepared/refreshed by AppDelegate.openHistory() on every
        // window open; the reused window does not re-fire onAppear.
        .sheet(item: $reportPresentation) { report in
            MacHistoryReportSheet(report: report.content)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 14) {
            Picker("Host", selection: Binding(
                get: { model.historySurfaceHostID },
                set: { hostID in
                    model.historySurfaceHostID = hostID
                    model.refreshHistorySurface()
                }
            )) {
                ForEach(model.configuredHosts) { host in
                    Text(host.displayName).tag(host.id as UUID?)
                }
            }
            .frame(width: 210)
            .accessibilityIdentifier("history.hostPicker")

            Picker("Range", selection: Binding(
                get: { model.historySurfaceRange },
                set: { range in
                    model.historySurfaceRange = range
                    model.refreshHistorySurface()
                }
            )) {
                ForEach(HistoryRange.allCases, id: \.self) { range in
                    Text(range.rawValue).tag(range)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("history.rangePicker")

            Spacer()
            if MacHistoryLoadingPresentation.showsToolbarSpinner(
                isLoading: model.isLoadingHistorySurface,
                surface: model.historySurfacePresentation
            ) {
                ProgressView().controlSize(.small)
            }
            Button {
                reportPresentation = MacHistoryReportPresentation.make(
                    host: model.historySurfaceHost,
                    surface: model.historySurfacePresentation
                )
            } label: {
                Label("Report", systemImage: "square.and.arrow.up")
            }
            .disabled(!MacHistoryReportPresentation.isActionEnabled(
                isLoading: model.isLoadingHistorySurface,
                surface: model.historySurfacePresentation
            ))
            .help("Preview and share a History report")
            .accessibilityIdentifier("history.reportButton")

            Button {
                model.refreshHistorySurface()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("Refresh history")
            .accessibilityLabel("Refresh history")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private func content(_ presentation: MacHistorySurfacePresentation) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            if let truncatedText = presentation.truncatedText {
                Label(
                    truncatedText,
                    systemImage: "arrow.up.circle"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            } else if presentation.isCollecting {
                Label("Collecting data for the full selected range", systemImage: "clock.badge")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            HistoryLatencyChart(presentation: presentation)
                .frame(height: 245)
                .accessibilityIdentifier("history.latencyChart")

            metricStrip(presentation.metrics)

            historySection("Locations") {
                if presentation.mapPresentation.points.isEmpty {
                    Label(
                        "No tagged locations in this range. Locations captured on iPhone appear here after iCloud sync.",
                        systemImage: "location.slash"
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(.quaternary.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityIdentifier("history.locationEmptyState")
                } else {
                    MacHistoryMap(presentation: presentation.mapPresentation)
                }
            }

            if let digest = presentation.weeklyDigest {
                historySection("Weekly digest") {
                    HStack(spacing: 0) {
                        metric("Uptime", percent(digest.uptimePercent))
                        metric("Incidents", "\(digest.incidentCount)")
                        metric("Downtime", duration(digest.totalDowntime))
                        metric("Busiest", digest.busiestInterfaceLabel ?? "--")
                    }
                    .padding(.vertical, 12)
                    .background(.quaternary.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))
                }
            }

            if !presentation.incidentLog.incidents.isEmpty {
                historySection("Incidents") {
                    LazyVStack(spacing: 0) {
                        ForEach(presentation.incidentLog.incidents) { incident in
                            HStack(spacing: 10) {
                                Image(systemName: incident.isOngoing ? "exclamationmark.circle.fill" : "checkmark.circle")
                                    .foregroundStyle(incident.isOngoing ? .red : .secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(incident.isOngoing ? "Ongoing outage" : "Recovered outage")
                                        .font(.caption.weight(.semibold))
                                    Text(incident.startDate.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text("\(incident.sampleCount) samples · \(duration(incident.duration))")
                                    .font(.caption.monospacedDigit())
                            }
                            .padding(.vertical, 9)
                            if incident.id != presentation.incidentLog.incidents.last?.id { Divider() }
                        }
                    }
                    .padding(.horizontal, 14)
                    .background(.quaternary.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))
                }
            }

            historySection("Sessions") {
                LazyVStack(spacing: 0) {
                    ForEach(presentation.sessions) { session in
                        HistorySessionRow(session: session)
                        if session.id != presentation.sessions.last?.id { Divider() }
                    }
                }
                .padding(.horizontal, 14)
                .background(.quaternary.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))
            }

            historySection("By network") {
                HistoryNetworkTable(presentation: presentation.networkTable)
            }
        }
    }

    private func metricStrip(_ metrics: HistoryMetrics) -> some View {
        HStack(spacing: 0) {
            metric("Avg", latency(metrics.averageMilliseconds))
            metric("p95", latency(metrics.p95Milliseconds))
            metric("Loss", percent(metrics.lossPercent), tint: metrics.lossPercent > 0 ? .red : .primary)
            metric("Outages", "\(metrics.outageCount)", tint: metrics.outageCount > 0 ? .red : .primary)
            metric("Uptime", percent(metrics.uptimePercent))
        }
        .padding(.vertical, 12)
        .background(.quaternary.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("History metrics")
    }

    private func metric(_ title: String, _ value: String, tint: Color = .primary) -> some View {
        VStack(spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 16, weight: .semibold, design: .monospaced))
                .foregroundStyle(tint)
        }
        .frame(maxWidth: .infinity)
    }

    private func historySection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            content()
        }
    }

    private func latency(_ value: Double?) -> String {
        value.map { "\(Int($0.rounded())) ms" } ?? "--"
    }

    private func percent(_ value: Double) -> String {
        String(format: value.rounded() == value ? "%.0f%%" : "%.1f%%", value)
    }

    private func duration(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval.rounded()))
        if seconds >= 3_600 { return "\(seconds / 3_600)h \((seconds % 3_600) / 60)m" }
        if seconds >= 60 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds)s"
    }
}

private struct MacHistoryMap: View {
    let presentation: HistoryMapPresentation

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Map(initialPosition: .automatic) {
                if presentation.route.count > 1 {
                    MapPolyline(coordinates: presentation.route.map {
                        CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
                    })
                    .stroke(.blue.opacity(0.7), lineWidth: 3)
                }
                ForEach(presentation.points) { point in
                    Annotation(
                        HistoryMapPointDetailPresentation(point: point).accessibilitySummary,
                        coordinate: CLLocationCoordinate2D(
                            latitude: point.latitude,
                            longitude: point.longitude
                        )
                    ) {
                        Circle()
                            .fill(color(for: point.quality))
                            .stroke(.white, lineWidth: 2)
                            .frame(width: 13, height: 13)
                            .shadow(radius: 2)
                    }
                }
            }
            .mapStyle(.standard(elevation: .flat))
            .frame(height: 300)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .accessibilityIdentifier("history.locationMap")

            HStack {
                Text("\(presentation.points.count) located samples")
                if !presentation.summary.networkLabels.isEmpty {
                    Text(presentation.summary.networkLabels.joined(separator: " · "))
                }
                Spacer()
                if let best = presentation.summary.bestLatencyMilliseconds,
                   let worst = presentation.summary.worstLatencyMilliseconds {
                    Text("Best \(Int(best.rounded())) ms · Worst \(Int(worst.rounded())) ms")
                        .monospacedDigit()
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func color(for quality: HistoryMapQuality) -> Color {
        switch quality {
        case .fast: .green
        case .moderate: .yellow
        case .slow: .orange
        case .failure: .red
        }
    }
}

private struct HistoryLatencyChart: View {
    let presentation: MacHistorySurfacePresentation

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Latency").font(.headline)
                Spacer()
                Text("\(presentation.range.rawValue) · \(presentation.samples.count) samples")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            GeometryReader { geometry in
                // Gap-aware segments and timestamped failure markers from the
                // shared presentation model: one continuous path and
                // index-positioned markers misplot data across pauses and
                // uneven bucket spacing.
                let graph = presentation.graphPresentation
                let allPoints = graph.averageLineSegments.flatMap { $0 }
                let maximum = max(allPoints.map(\.latencyMilliseconds).max() ?? 1, 1)
                let span = max(presentation.endingAt.timeIntervalSince(presentation.cutoff), 1)
                let xPosition: (Date) -> CGFloat = { timestamp in
                    geometry.size.width * timestamp.timeIntervalSince(presentation.cutoff) / span
                }
                let projectedSegments: [[CGPoint]] = graph.averageLineSegments.map { segment in
                    segment.map {
                        CGPoint(
                            x: xPosition($0.timestamp),
                            y: geometry.size.height - 18 - (geometry.size.height - 30) * $0.latencyMilliseconds / maximum
                        )
                    }
                }
                let drawnSegments: [(line: Path, area: Path, points: [CGPoint])] = projectedSegments.compactMap { points in
                    guard points.count > 1 else { return nil }
                    let line = Path(LatencyCurve.smoothedPath(points: points, closed: false))
                    return (line, areaPath(from: line, points: points, height: geometry.size.height), points)
                }
                let singlePointSegments: [CGPoint] = projectedSegments.compactMap { points in
                    points.count == 1 ? points.first : nil
                }
                ZStack {
                    RoundedRectangle(cornerRadius: 12).fill(.quaternary.opacity(0.18))
                    // One full-plot gradient per layer; paths only mask it so
                    // each gap segment keeps the same global colour mapping
                    // instead of restarting green→orange at its own bounding box.
                    ZStack {
                        LinearGradient(
                            colors: [.green.opacity(0.28), .yellow.opacity(0.10), .clear],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .mask {
                            ZStack {
                                ForEach(drawnSegments.indices, id: \.self) { index in
                                    drawnSegments[index].area.fill(Color.white)
                                }
                            }
                        }
                        LinearGradient(
                            colors: [.green, .yellow, .orange],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .mask {
                            ZStack {
                                ForEach(drawnSegments.indices, id: \.self) { index in
                                    drawnSegments[index].line.stroke(
                                        Color.white,
                                        style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round)
                                    )
                                }
                            }
                        }
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    ForEach(Array(singlePointSegments.enumerated()), id: \.offset) { _, point in
                        Circle()
                            .fill(Color.green.opacity(0.8))
                            .frame(width: 4, height: 4)
                            .position(point)
                    }
                    ForEach(Array(graph.failureMarkers.enumerated()), id: \.offset) { _, marker in
                        Capsule()
                            .fill(.red)
                            .frame(width: 3, height: 14)
                            .position(
                                x: xPosition(marker.timestamp),
                                y: geometry.size.height - 10
                            )
                    }
                }
            }
        }
    }

    private func areaPath(from line: Path, points: [CGPoint], height: CGFloat) -> Path {
        var path = line
        path.addLine(to: CGPoint(x: points.last!.x, y: height))
        path.addLine(to: CGPoint(x: points.first!.x, y: height))
        path.closeSubpath()
        return path
    }
}

private struct HistorySessionRow: View {
    let session: HistorySession

    var body: some View {
        HStack(spacing: 12) {
            Circle().fill(Color(statusColor: session.status.statusColor)).frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 3) {
                Text("\(session.startDate.formatted(date: .abbreviated, time: .shortened)) – \(session.endDate.formatted(date: .omitted, time: .shortened))")
                    .font(.caption.weight(.semibold))
                Text("\(session.samples.count) samples")
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            Spacer()
            HistoryMiniSparkline(samples: session.sparklineSamples, color: Color(statusColor: session.status.statusColor))
                .frame(width: 100, height: 28)
            Text("Avg \(session.metrics.averageMilliseconds.map { "\(Int($0.rounded())) ms" } ?? "--")")
                .font(.caption.monospacedDigit())
            if session.hasOutage {
                Label("\(session.metrics.outageCount)", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold)).foregroundStyle(.red)
            }
        }
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }
}

private struct HistoryMiniSparkline: View {
    let samples: [PingResult]
    let color: Color

    var body: some View {
        GeometryReader { geometry in
            let values = samples.compactMap { $0.latency?.milliseconds }
            if values.count > 1 {
                let maximum = max(values.max() ?? 1, 1)
                let points = values.enumerated().map { index, value in
                    CGPoint(
                        x: geometry.size.width * CGFloat(index) / CGFloat(values.count - 1),
                        y: geometry.size.height - geometry.size.height * value / maximum
                    )
                }
                Path(LatencyCurve.smoothedPath(points: points, closed: false))
                    .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            }
        }
    }
}

private struct HistoryNetworkTable: View {
    let presentation: MacHistoryNetworkTablePresentation

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 9) {
            GridRow {
                header("Network"); header("Interface"); header("Samples")
                header("Avg"); header("p95"); header("Loss"); header("Uptime")
            }
            Divider().gridCellColumns(7)
            ForEach(presentation.rows) { row in
                GridRow {
                    HStack(spacing: 6) {
                        Image(systemName: row.systemImage).foregroundStyle(.secondary).frame(width: 16)
                        Text(row.label).lineLimit(1)
                        if row.hasVPN {
                            Text("VPN").font(.system(size: 9, weight: .bold)).foregroundStyle(.purple)
                        }
                    }
                    Text(row.interfaceLabel); Text("\(row.sampleCount)")
                    Text(row.averageText); Text(row.p95Text); Text(row.lossText); Text(row.uptimeText)
                }
                .font(.system(size: 11, weight: .medium, design: .monospaced))
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("History by network")
        .accessibilityIdentifier("history.networkTable")
    }

    private func header(_ text: String) -> some View {
        Text(text).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
    }
}
