import SwiftUI

enum MenuTileKind: Hashable, Sendable {
    case cpu, gpu, temperature, memory, disk, network, battery, fan

    /// GPU, temperature, battery and fan tiles only appear where the hardware exposes them.
    static func visible(snapshot: MetricSnapshot, temperatures: [TemperatureReading], fans: [FanReading]) -> [MenuTileKind] {
        var result: [MenuTileKind] = [.cpu]
        if snapshot.gpuUsage != nil { result.append(.gpu) }
        if !temperatures.isEmpty { result.append(.temperature) }
        result.append(.memory)
        result.append(.disk)
        result.append(.network)
        if snapshot.battery != nil { result.append(.battery) }
        if !fans.isEmpty { result.append(.fan) }
        return result
    }
}

struct MenuMetricGrid: View {
    @ObservedObject var metrics: MetricsStore
    let fans: [FanReading]
    let temperatures: [TemperatureReading]
    let open: (AppSection) -> Void

    private struct TileRow: Identifiable {
        let first: MenuTileKind
        let second: MenuTileKind?
        var id: MenuTileKind { first }
    }

    private var snapshot: MetricSnapshot { metrics.snapshot }

    var body: some View {
        let kinds = MenuTileKind.visible(snapshot: snapshot, temperatures: temperatures, fans: fans)
        let rows = stride(from: 0, to: kinds.count, by: 2).map { index in
            TileRow(first: kinds[index], second: index + 1 < kinds.count ? kinds[index + 1] : nil)
        }
        VStack(spacing: 8) {
            ForEach(rows) { row in
                if let second = row.second {
                    HStack(spacing: 8) {
                        tile(for: row.first)
                        tile(for: second)
                    }
                } else {
                    tile(for: row.first).environment(\.menuTileIsWide, true)
                }
            }
        }
    }

    @ViewBuilder
    private func tile(for kind: MenuTileKind) -> some View {
        switch kind {
        case .cpu: cpuTile
        case .gpu:
            if let gpu = snapshot.gpuUsage { gpuTile(gpu) }
        case .temperature: temperatureTile
        case .memory: memoryTile
        case .disk: diskTile
        case .network: networkTile
        case .battery:
            if let battery = snapshot.battery { batteryTile(battery) }
        case .fan:
            if let fastest = fans.max(by: { $0.currentRPM < $1.currentRPM }) { fanTile(fastest) }
        }
    }

    private var cpuTile: some View {
        let load = LoadLevel(snapshot.cpuUsage)
        let cores = snapshot.cpuCores.isEmpty ? ProcessInfo.processInfo.activeProcessorCount : snapshot.cpuCores.count
        var detail = String(localized: "\(cores) cores")
        if let average = snapshot.loadAverage.first {
            detail += " · " + String(localized: "Load \(String(format: "%.2f", average))")
        }
        return MenuTile(
            title: "CPU", symbol: "cpu", tint: AppSection.cpu.tint,
            badge: TileBadge(text: load.title, color: load.color),
            value: AppFormatters.percent(snapshot.cpuUsage), detail: detail,
            help: String(localized: "User \(AppFormatters.percent(snapshot.cpuUser)) · System \(AppFormatters.percent(snapshot.cpuSystem))"),
            action: { open(.cpu) }
        ) {
            if snapshot.cpuCores.isEmpty {
                MenuTrend(values: metrics.cpuHistory, tint: AppSection.cpu.tint)
            } else {
                CoreBars(values: snapshot.cpuCores, tint: AppSection.cpu.tint)
            }
        }
    }

    private func gpuTile(_ usage: Double) -> some View {
        let load = LoadLevel(usage)
        let detail = snapshot.gpuStatistics.map { String(localized: "\(AppFormatters.memory($0.memoryInUse)) in use") } ?? load.title
        return MenuTile(
            title: "GPU", symbol: "cube.transparent", tint: AppSection.gpu.tint,
            badge: TileBadge(text: load.title, color: load.color),
            value: AppFormatters.percent(usage), detail: detail,
            help: snapshot.gpuStatistics.map {
                String(localized: "Renderer \(AppFormatters.percent($0.renderer)) · Tiler \(AppFormatters.percent($0.tiler))")
            } ?? "GPU",
            action: { open(.gpu) }
        ) {
            MenuTrend(values: metrics.gpuHistory, tint: AppSection.gpu.tint)
        }
    }

    /// One tile for both sides: SMC exposes many sensors, but only the hottest CPU and GPU reading
    /// is worth a glance. Unavailable sensors render an em dash rather than disappearing.
    private var temperatureTile: some View {
        let cpu = TemperatureReading.summary(temperatures)
        let gpu = TemperatureReading.summary(temperatures, gpu: true)
        let hottest = temperatures.map(\.celsius).max() ?? 0
        return MenuTile(
            title: String(localized: "Temperature"), symbol: "thermometer.medium", tint: AppSection.cpu.tint,
            value: cpu, detail: "GPU " + gpu,
            help: String(localized: "Highest available sensor reading; unavailable sensors show a dash"),
            action: { open(.fan) }
        ) {
            MeterBar(fraction: min(max(hottest / 100, 0), 1), color: AppSection.cpu.tint)
        }
    }

    private var memoryTile: some View {
        let memory = snapshot.memory
        return MenuTile(
            title: String(localized: "Memory"), symbol: "memorychip", tint: AppSection.memory.tint,
            badge: TileBadge(text: String(localized: "Pressure \(memory.pressure.title)"), color: memory.pressure.color),
            value: AppFormatters.percent(memory.usedFraction),
            detail: "\(AppFormatters.memory(memory.used)) / \(AppFormatters.memory(memory.total))",
            help: String(localized: "App \(AppFormatters.memory(memory.app)) · Wired \(AppFormatters.memory(memory.wired)) · Compressed \(AppFormatters.memory(memory.compressed)) · Swap \(AppFormatters.memory(memory.swapUsed))"),
            action: { open(.memory) }
        ) {
            // History starts as zeros; memory is never really zero, so skip the placeholder run.
            MenuTrend(values: Array(metrics.memoryHistory.drop(while: { $0 == 0 })), tint: AppSection.memory.tint)
        }
    }

    private var diskTile: some View {
        let fraction = snapshot.diskFraction
        let free = snapshot.diskTotal - min(snapshot.diskTotal, snapshot.diskUsed)
        let color: Color = fraction > 0.9 ? .critical : fraction > 0.8 ? .warning : AppSection.storage.tint
        return MenuTile(
            title: String(localized: "Free Space"), symbol: "internaldrive", tint: AppSection.storage.tint,
            badge: TileBadge(text: String(localized: "\(AppFormatters.percent(fraction)) used"), color: fraction > 0.8 ? color : .secondary),
            value: AppFormatters.bytes(free),
            detail: String(localized: "\(AppFormatters.bytes(snapshot.diskUsed)) of \(AppFormatters.bytes(snapshot.diskTotal)) used"),
            help: String(localized: "Available space includes purgeable files macOS can remove on demand"),
            action: { open(.storage) }
        ) {
            MeterBar(fraction: fraction, color: color)
        }
    }

    private var networkTile: some View {
        let tunnel = snapshot.networkInterfaces.contains { $0.isTunnel && $0.downPerSecond + $0.upPerSecond > 0 }
        let top = max(metrics.downloadHistory.max() ?? 0, metrics.uploadHistory.max() ?? 0, 1_024)
        return MenuTile(
            title: String(localized: "Network"), symbol: "arrow.up.arrow.down", tint: AppSection.network.tint,
            badge: tunnel ? TileBadge(text: "VPN", color: AppSection.network.tint) : nil,
            value: AppFormatters.rate(snapshot.networkDownPerSecond),
            detail: String(localized: "Upload \(AppFormatters.rate(snapshot.networkUpPerSecond))"),
            help: String(localized: "Since boot: received \(AppFormatters.bytes(snapshot.networkReceivedTotal)) · sent \(AppFormatters.bytes(snapshot.networkSentTotal))"),
            action: { open(.network) }
        ) {
            ZStack {
                MenuTrend(values: metrics.downloadHistory, maximum: top, tint: AppSection.network.tint)
                Sparkline(values: metrics.uploadHistory, maximum: top)
                    .stroke(Color(hex: 0xF18B43), style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
            }
        }
    }

    private func batteryTile(_ battery: BatteryDetails) -> some View {
        let color: Color = battery.level < 0.2 && !battery.isPluggedIn ? .critical : AppSection.battery.tint
        var detail = battery.state
        if let minutes = battery.minutesRemaining, !battery.isFullyCharged {
            detail += " · " + String(localized: "\(AppFormatters.duration(TimeInterval(minutes * 60))) remaining")
        } else if let power = battery.systemPower {
            detail += " · " + AppFormatters.watts(power)
        }
        var help: [String] = []
        if let cycles = battery.cycleCount { help.append(String(localized: "\(cycles) cycles")) }
        if let power = battery.systemPower { help.append(String(localized: "System power \(AppFormatters.watts(power))")) }
        if let watts = battery.adapterWatts { help.append(String(localized: "\(watts) W adapter")) }
        if let temperature = battery.temperature { help.append(String(format: "%.1f °C", temperature)) }
        return MenuTile(
            title: String(localized: "Battery"),
            symbol: battery.isCharging ? "battery.100percent.bolt" : "battery.75percent",
            tint: AppSection.battery.tint,
            badge: battery.health.map {
                TileBadge(text: String(localized: "Health \(AppFormatters.percent($0))"), color: $0 < 0.8 ? .warning : .secondary)
            },
            value: AppFormatters.percent(battery.level), detail: detail,
            help: help.isEmpty ? battery.state : help.joined(separator: " · "),
            action: { open(.battery) }
        ) {
            MeterBar(fraction: battery.level, color: color)
        }
    }

    /// Thermal state still counts toward the health score on fanless Macs; this tile is about the fans.
    private func fanTile(_ fastest: FanReading) -> some View {
        let state = snapshot.thermalState
        let span = fastest.maximumRPM - fastest.minimumRPM
        let fraction = span > 0 ? (fastest.currentRPM - fastest.minimumRPM) / span : 0
        var detail = String(localized: "Thermal state \(state.title)")
        if let hottest = temperatures.map(\.celsius).max() {
            detail += " · " + String(format: "%.0f °C", hottest)
        }
        return MenuTile(
            title: fans.count == 1 ? AppSection.fan.title : String(localized: "\(fans.count) fans"),
            symbol: "fan", tint: AppSection.fan.tint,
            badge: state == .nominal ? nil : TileBadge(text: state.title, color: state.color),
            value: "\(Int(fastest.currentRPM.rounded())) RPM", detail: detail,
            help: String(localized: "Fastest fan; range \(Int(fastest.minimumRPM.rounded()))–\(Int(fastest.maximumRPM.rounded())) RPM"),
            action: { open(.fan) }
        ) {
            MeterBar(fraction: fraction, color: state == .nominal ? AppSection.fan.tint : state.color)
        }
    }
}

private struct TileBadge {
    let text: String
    let color: Color
}

private struct MenuTile<Visual: View>: View {
    let title: String
    let symbol: String
    let tint: Color
    var badge: TileBadge?
    let value: String
    let detail: String
    let help: String
    let action: () -> Void
    @ViewBuilder let visual: () -> Visual
    @Environment(\.menuTileIsWide) private var isWide
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Group {
                if isWide {
                    // A tile alone in the last row: one line instead of a tall, mostly empty card.
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            header
                            valueText(size: 18)
                        }
                        .frame(width: 128, alignment: .leading)
                        VStack(alignment: .leading, spacing: 7) {
                            visual()
                                .frame(height: 14)
                                .frame(maxWidth: .infinity)
                            detailText
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 5) {
                            header
                            Spacer(minLength: 4)
                            accessory
                        }
                        .frame(height: 16)
                        valueText(size: 22)
                        visual()
                            .frame(height: 22)
                            .frame(maxWidth: .infinity)
                        detailText
                    }
                }
            }
            .overlay(alignment: .topTrailing) {
                if isWide { accessory }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isHovering ? Color.primary.opacity(0.07) : Color.subtleBackground)
            .clipShape(RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous)
                    .stroke(isHovering ? tint.opacity(0.45) : Color.separatorSoft, lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovering)
        .help(help)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: "\(title), \(value), \(detail)"))
    }

    private var header: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    /// The badge, or an "opens in the main window" arrow while hovered.
    @ViewBuilder
    private var accessory: some View {
        if isHovering {
            Image(systemName: "arrow.up.forward")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.tertiary)
        } else if let badge {
            Text(badge.text)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(badge.color)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(badge.color.opacity(0.12))
                .clipShape(Capsule())
        }
    }

    private func valueText(size: CGFloat) -> some View {
        let parts = MenuFormatting.split(value)
        return HStack(alignment: .firstTextBaseline, spacing: 2) {
            Text(parts.value)
                .font(.system(size: size, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
            Text(parts.unit)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }

    private var detailText: some View {
        Text(detail)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
    }
}

private struct MenuTileIsWideKey: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    var menuTileIsWide: Bool {
        get { self[MenuTileIsWideKey.self] }
        set { self[MenuTileIsWideKey.self] = newValue }
    }
}

/// A line over a soft fill, the shape most rolling histories here use.
private struct MenuTrend: View {
    let values: [Double]
    var maximum: Double? = 1
    let tint: Color

    var body: some View {
        if values.count < 2 {
            Capsule().fill(Color.primary.opacity(0.06)).frame(height: 2)
                .frame(maxHeight: .infinity, alignment: .bottom)
        } else {
            ZStack {
                SparklineArea(values: values, maximum: maximum)
                    .fill(LinearGradient(colors: [tint.opacity(0.28), tint.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                Sparkline(values: values, maximum: maximum)
                    .stroke(tint, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }
        }
    }
}

/// One bar per logical core, efficiency cores first.
private struct CoreBars: View {
    let values: [Double]
    let tint: Color

    var body: some View {
        GeometryReader { proxy in
            HStack(alignment: .bottom, spacing: values.count > 16 ? 1 : 2) {
                ForEach(values.indices, id: \.self) { index in
                    let value = min(1, max(0, values[index]))
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(value > 0.85 ? Color.warning : tint.opacity(0.35 + value * 0.65))
                        .frame(height: max(2, proxy.size.height * value))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }
            }
        }
        .animation(.easeOut(duration: 0.3), value: values)
        .accessibilityHidden(true)
    }
}

private struct MeterBar: View {
    let fraction: Double
    let color: Color

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule().fill(color.gradient)
                    .frame(width: max(6, proxy.size.width * min(1, max(0, fraction))))
            }
        }
        .frame(height: 6)
        .frame(maxHeight: .infinity)
        .animation(.easeOut(duration: 0.3), value: fraction)
    }
}
