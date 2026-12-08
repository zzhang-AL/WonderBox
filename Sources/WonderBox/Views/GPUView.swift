import AppKit
import SwiftUI

struct GPUView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        GPUContent(metrics: model.metrics, monitor: model.processorMonitor,
                   compositor: model.compositor, probe: model.compositorProbe)
    }
}

private struct GPURowState: Equatable, Sendable {
    let usage: ApplicationProcessorUsage
    let compositing: Double?
    let isReading: Bool
    let snapshot: Date?
}

private enum GPUSort: String, CaseIterable, Identifiable {
    case usage, memory
    var id: Self { self }
    var title: String {
        switch self {
        case .usage: String(localized: "GPU Time")
        case .memory: String(localized: "Video Memory")
        }
    }
}

private struct GPUContent: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var metrics: MetricsStore
    @ObservedObject var monitor: ProcessorMonitor
    @ObservedObject var compositor: CompositorMonitor
    @ObservedObject var probe: CompositorProbe
    @State private var search = ""
    @State private var sort = GPUSort.usage
    @State private var forceQuitTarget: ApplicationProcessorUsage?
    @State private var showForceQuitConfirmation = false

    private var applications: [ApplicationProcessorUsage] {
        let active = monitor.applications.filter {
            ($0.gpuPercent ?? 0) >= 0.05 || $0.gpuMemory.total >= 1_048_576 || $0.isCompositor
                || compositor.contribution(for: $0.location) != nil
        }
        let ranked = active.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }.sorted { left, right in
            // Apps loading WindowServer go first: that cost is invisible everywhere else.
            let l = compositor.contribution(for: left.location)?.value ?? 0
            let r = compositor.contribution(for: right.location)?.value ?? 0
            if (l >= 5) != (r >= 5) { return l >= 5 }
            if l >= 5, l != r { return l > r }
            switch sort {
            case .usage: return (left.gpuPercent ?? -1, left.gpuMemory.total) > (right.gpuPercent ?? -1, right.gpuMemory.total)
            case .memory: return (left.gpuMemory.total, left.gpuPercent ?? -1) > (right.gpuMemory.total, right.gpuPercent ?? -1)
            }
        }
        return search.isEmpty ? Array(ranked.prefix(20)) : ranked
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PageHeader(title: "GPU", subtitle: String(localized: "Per-app GPU time, video memory and the window compositing each app causes"))

                CompositorAlertBanner(compositor: compositor, probe: probe)

                ProcessorHistoryCard(kind: .gpu,
                                     value: metrics.snapshot.gpuUsage.map(AppFormatters.percent) ?? "—",
                                     detail: model.systemInfo.graphicsName,
                                     history: metrics.processorHistory)

                statistics
                applicationsPanel
                CompositorPanel(compositor: compositor, probe: probe)
            }
            .padding(28)
            .frame(maxWidth: 1_050, alignment: .leading)
        }
        .task { await monitor.prime() }
        .sectionRefresh(.gpu, busy: metrics.isRefreshing || monitor.isRefreshing) {
            await model.refreshMetrics()
            await monitor.prime()
        }
        .forceQuitConfirmation(isPresented: $showForceQuitConfirmation, target: forceQuitTarget) { target in
            Task { await monitor.quit(target, force: true) }
        }
    }

    private var statistics: some View {
        let gpu = metrics.snapshot.gpuStatistics
        let total = monitor.totalGraphicsMemory
        let top = compositor.sortedContributions.first
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 215), spacing: 14)], spacing: 14) {
            MetricCard(
                title: String(localized: "Video Memory"),
                value: AppFormatters.memory(total),
                detail: String(localized: "Used by apps · \(AppFormatters.percent(Double(total) / Double(max(metrics.snapshot.memory.total, 1)))) of memory"),
                symbol: "memorychip",
                tint: AppSection.gpu.tint
            )
            MetricCard(
                title: String(localized: "Driver Memory"),
                value: gpu.map { AppFormatters.memory($0.memoryInUse) } ?? "—",
                detail: gpu.map { String(localized: "\(AppFormatters.memory($0.memoryAllocated)) allocated") } ?? "",
                symbol: "square.stack.3d.up",
                tint: Color(hex: 0x3178F6)
            )
            MetricCard(
                title: "WindowServer",
                value: AppFormatters.decimalPercent(compositor.compositorGPU),
                detail: top.map { String(localized: "Mostly from \($0.app.name) +\(AppFormatters.decimalPercent($0.value))") }
                    ?? String(localized: "Idles around \(AppFormatters.decimalPercent(compositor.floor))"),
                symbol: "macwindow.on.rectangle",
                tint: compositor.compositorGPU - compositor.floor >= 20 ? .critical : Color(hex: 0xF18B43)
            )
            MetricCard(
                title: String(localized: "Renderer"),
                value: gpu.map { AppFormatters.percent($0.renderer) } ?? "—",
                detail: gpu.map { String(localized: "Tiler \(AppFormatters.percent($0.tiler))") } ?? "",
                symbol: "square.grid.3x3",
                tint: Color(hex: 0x13A58D)
            )
        }
    }

    private var applicationsPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Top GPU Users").font(.headline)
                Spacer()
                Picker("Sort by", selection: $sort) {
                    ForEach(GPUSort.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Button { Task { await monitor.refresh() } } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Recount")
                .accessibilityLabel("Refresh process usage")
                .disabled(monitor.isRefreshing)
            }
            TextField("Search apps", text: $search)
                .textFieldStyle(.roundedBorder)

            if !monitor.gpuCountersAvailable && !monitor.applications.isEmpty {
                InlineMessage(text: String(localized: "This GPU driver does not expose per-process usage; unavailable values are shown as —."))
            }
            if let message = monitor.privilegedMessage {
                InlineMessage(text: message, isError: true)
            }
            if monitor.applications.isEmpty {
                ProgressView("Measuring process usage…").frame(maxWidth: .infinity, minHeight: 100)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(applications) { usage in
                        EquatableRow(value: GPURowState(usage: usage, compositing: compositor.contribution(for: usage.location)?.value,
                                                        isReading: monitor.isReadingPrivilegedMemory,
                                                        snapshot: monitor.privilegedSnapshotDate)) {
                            row(usage)
                        }
                        .equatable()
                        Divider().padding(.leading, 42)
                    }
                }
            }
            Text("Video memory is the unified memory the GPU driver charges to each app — Metal buffers, textures and window surfaces it owns. Apps that animate through Core Animation are rendered inside WindowServer, so their cost shows as compositing load rather than their own GPU time.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .appPanel()
    }

    private func row(_ usage: ApplicationProcessorUsage) -> some View {
        let contribution = compositor.contribution(for: usage.location)
        return HStack(spacing: 12) {
            if usage.isCompositor {
                // WindowServer has no app icon; the generic executable icon says nothing.
                Image(systemName: "macwindow.on.rectangle")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color(hex: 0xF18B43))
                    .frame(width: 30, height: 30)
                    .background(Color(hex: 0xF18B43).opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            } else {
                Image(nsImage: ApplicationIconCache.icon(for: usage.location))
                    .resizable().scaledToFit().frame(width: 30, height: 30)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(usage.name).font(.subheadline.weight(.medium)).lineLimit(1)
                    if usage.isCompositor {
                        StatusPill(text: String(localized: "Compositor"), color: Color(hex: 0xF18B43))
                            .help("WindowServer composites every window. Much of its GPU time is caused by other apps; see Window Compositing below.")
                    }
                }
                HStack(spacing: 4) {
                    Text("\(usage.processCount) processes")
                    if let contribution {
                        Text("·")
                        Text("compositing +\(AppFormatters.decimalPercent(contribution.value))")
                            .foregroundStyle(contribution.value >= 15 ? Color.critical : Color(hex: 0xF18B43))
                            .fontWeight(.semibold)
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            ProgressView(value: min(1, (usage.gpuPercent ?? 0) / 100))
                .tint(AppSection.gpu.tint)
                .controlSize(.small).frame(width: 90).accessibilityHidden(true)
            Text(usage.gpuPercent.map(AppFormatters.decimalPercent) ?? "—")
                .font(.system(.body, design: .rounded, weight: .semibold))
                .monospacedDigit().frame(width: 60, alignment: .trailing)
            memoryCell(usage)
                .frame(width: 96, alignment: .trailing)
            if usage.isQuittable {
                QuitMenu(quit: { Task { await monitor.quit(usage, force: false) } },
                         forceQuit: { forceQuitTarget = usage; showForceQuitConfirmation = true })
            } else { Color.clear.frame(width: 88) }
        }
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func memoryCell(_ usage: ApplicationProcessorUsage) -> some View {
        if usage.gpuMemoryNeedsAuthorization && usage.gpuMemory.total == 0 {
            Button("Read…") { Task { await monitor.readPrivilegedGraphicsMemory() } }
                .buttonStyle(.link)
                .disabled(monitor.isReadingPrivilegedMemory)
                .help("System processes such as WindowServer need administrator rights to read once")
        } else {
            HStack(spacing: 3) {
                if usage.gpuMemoryFromSnapshot {
                    Image(systemName: "camera.shutter.button").font(.caption2).foregroundStyle(.secondary)
                        .help(String(localized: "From the administrator snapshot taken at \(monitor.privilegedSnapshotDate?.formatted(date: .omitted, time: .shortened) ?? "—"); not updated live"))
                }
                Text(usage.gpuMemory.total > 0 ? AppFormatters.memory(usage.gpuMemory.total) : "—")
                    .font(.system(.body, design: .rounded, weight: .semibold))
                    .monospacedDigit()
            }
            .help(usage.gpuMemory.purgeable > 0 ? String(localized: "Plus \(AppFormatters.memory(usage.gpuMemory.purgeable)) purgeable") : "")
        }
    }
}
