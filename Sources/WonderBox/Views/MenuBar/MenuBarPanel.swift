import AppKit
import SwiftUI

/// The menu bar window: a live health summary, one tile per subsystem, the heaviest apps and the
/// quick actions. Every tile opens its page in the main window.
struct MenuBarPanel: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var dockPresence: DockPresenceController
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var preventer: SleepPreventer
    @ObservedObject var optimizer: MemoryOptimizer
    @AppStorage("awakeDuration") private var awakeDuration = AwakeDuration.oneHour.rawValue
    @AppStorage("keepDisplayAwake") private var keepDisplayAwake = false
    @AppStorage("menuTopAppsMetric") private var topAppsMetric = MenuTopAppsMetric.memory
    @State private var panelWindow = PanelWindowBox()
    @State private var isRefreshing = false
    @State private var topAppsTask: Task<Void, Never>?

    private var selectedAwakeDuration: AwakeDuration {
        AwakeDuration(rawValue: awakeDuration) ?? .oneHour
    }

    private var actionMessage: String? {
        model.quickActionMessage ?? optimizer.message
    }

    private var actionMessageIsError: Bool {
        model.quickActionMessage == nil && optimizer.messageIsError
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            MenuHealthHeader(
                metrics: model.metrics,
                systemInfo: model.systemInfo,
                isRefreshing: isRefreshing,
                refresh: { Task { await refreshAll() } },
                open: open
            )

            MenuMetricGrid(metrics: model.metrics, fans: model.fans, temperatures: model.temperatures, open: open)

            MenuTopApps(
                processor: model.processorMonitor,
                optimizer: optimizer,
                metric: $topAppsMetric,
                open: open
            )

            quickActions

            quickCleanEstimateLabel

            if let actionMessage {
                InlineMessage(text: actionMessage, isError: actionMessageIsError) {
                    model.dismissQuickActionMessage()
                }
            }

            footer
        }
        .padding(14)
        .frame(width: 380)
        .background(PanelWindowReader(box: panelWindow))
        .task {
            model.startApplicationServices()
            await runLiveUpdates()
        }
        .onChange(of: topAppsMetric) { _, _ in
            topAppsTask?.cancel()
            topAppsTask = Task { await refreshTopApps(fresh: true) }
        }
        .onDisappear {
            topAppsTask?.cancel()
            topAppsTask = nil
        }
    }

    // MARK: Quick actions

    private var quickActions: some View {
        HStack(spacing: 8) {
            MenuActionButton(
                title: preventer.isActive ? preventer.remainingText : String(localized: "Keep Awake"),
                symbol: preventer.isActive ? "cup.and.saucer.fill" : "cup.and.saucer",
                tint: AppSection.awake.tint,
                isActive: preventer.isActive,
                help: preventer.isActive
                    ? String(localized: "Stop keeping the Mac awake")
                    : String(localized: "Keep the Mac awake for \(selectedAwakeDuration.title). Right-click for other durations."),
                action: toggleAwake
            )
            .contextMenu { awakeMenu }

            MenuActionButton(
                title: optimizer.isOptimizing ? String(localized: "Working…") : String(localized: "Optimize Memory"),
                symbol: "memorychip",
                tint: AppSection.memory.tint,
                isWorking: optimizer.isOptimizing,
                isDisabled: model.isQuickCleaning,
                help: String(localized: "Ask apps to release cached memory"),
                action: { Task { await model.optimizeMemory() } }
            )

            MenuActionButton(
                title: model.isQuickCleaning ? String(localized: "Working…") : String(localized: "Quick Clean"),
                symbol: "sparkles",
                tint: AppSection.cleaner.tint,
                isWorking: model.isQuickCleaning,
                isDisabled: optimizer.isOptimizing || model.isUninstallingApplication || model.isScanningStorage
                    || model.isCleaningStorage || model.isEstimatingQuickClean,
                help: String(localized: "Remove caches and logs that are safe to delete"),
                action: { Task { await model.quickClean() } }
            )
        }
    }

    @ViewBuilder
    private var quickCleanEstimateLabel: some View {
        Group {
            if model.isEstimatingQuickClean {
                Label("Estimating reclaimable caches…", systemImage: "hourglass")
            } else if let estimate = model.quickCleanEstimate {
                Label("Quick Clean · About \(AppFormatters.bytes(estimate)) reclaimable", systemImage: "externaldrive.badge.checkmark")
            } else {
                Label("Cache estimate not available yet", systemImage: "externaldrive")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .help("Estimate includes the default Quick Clean categories; actual reclaimed space may vary")
    }

    @ViewBuilder
    private var awakeMenu: some View {
        ForEach(AwakeDuration.allCases) { duration in
            Button {
                awakeDuration = duration.rawValue
                preventer.enable(duration: duration.seconds, keepDisplayAwake: keepDisplayAwake)
            } label: {
                if duration == selectedAwakeDuration {
                    Label(duration.title, systemImage: "checkmark")
                } else {
                    Text(duration.title)
                }
            }
        }
        Divider()
        Toggle("Keep Display Awake", isOn: $keepDisplayAwake)
        if preventer.isActive {
            Divider()
            Button("Stop Keeping Awake") { preventer.disable() }
        }
    }

    private func toggleAwake() {
        if preventer.isActive {
            preventer.disable()
        } else {
            preventer.enable(duration: selectedAwakeDuration.seconds, keepDisplayAwake: keepDisplayAwake)
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 14) {
            Button {
                open(model.selection ?? .overview)
            } label: {
                Label("Open WonderBox", systemImage: "macwindow")
            }
            .keyboardShortcut("o")
            .help("Open the main window (⌘O)")

            Spacer()

            Button {
                open(.settings)
            } label: {
                Image(systemName: "gearshape")
            }
            .keyboardShortcut(",")
            .help("Settings (⌘,)")
            .accessibilityLabel("Open settings")

            Button {
                NSApp.terminate(nil)
            } label: {
                Image(systemName: "power")
            }
            .keyboardShortcut("q")
            .help("Quit WonderBox (⌘Q)")
            .accessibilityLabel("Quit WonderBox")
        }
        .buttonStyle(.plain)
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 2)
        .padding(.top, 2)
    }

    // MARK: Updates

    /// Samples every two seconds while the panel is on screen and suspends without polling while
    /// it is closed. A reopened panel starts over at tick 0 so fans and app rankings are fresh.
    private func runLiveUpdates() async {
        var tick = 0
        while !Task.isCancelled {
            if !panelWindow.isOnScreen {
                tick = 0
                await WindowVisibilityWaiter.wait { panelWindow.isOnScreen }
                if Task.isCancelled { break }
            }
            // The main window's loop may have just sampled; don't double the sampling rate.
            if Date().timeIntervalSince(model.metrics.snapshot.sampledAt) >= 1.5 {
                await model.metrics.refresh()
            }
            if tick % 2 == 0 { await refreshTopApps(fresh: tick == 0) }
            if tick % 5 == 0 { await model.refreshFans() }
            if tick % 5 == 0 { await model.refreshQuickCleanEstimate() }
            tick += 1
            try? await Task.sleep(for: .seconds(2))
        }
    }

    /// `fresh` takes a second, short CPU sample so percentages aren't averaged over the time the
    /// panel was closed.
    private func refreshTopApps(fresh: Bool) async {
        switch topAppsMetric {
        case .memory:
            await optimizer.refreshApplications()
        case .cpu:
            await model.processorMonitor.refresh()
            if fresh && !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                await model.processorMonitor.refresh()
            }
        }
    }

    private func refreshAll() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        await model.refreshMetrics()
        await model.refreshQuickCleanEstimate(force: true)
        await refreshTopApps(fresh: true)
        await model.refreshFans()
    }

    private func open(_ section: AppSection) {
        model.selection = section
        dockPresence.willShowMainWindow()
        openWindow(id: "main")
    }
}

// MARK: - Quick action button

private struct MenuActionButton: View {
    let title: String
    let symbol: String
    let tint: Color
    var isActive = false
    var isWorking = false
    var isDisabled = false
    let help: String
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Group {
                    if isWorking {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: symbol)
                            .font(.system(size: 15, weight: .medium))
                    }
                }
                .frame(height: 18)
                Text(title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(isActive ? Color.white : isDisabled ? Color.secondary : Color.primary)
            .frame(maxWidth: .infinity)
            .frame(height: 50)
            .background {
                RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous)
                    .fill(isActive ? AnyShapeStyle(tint.gradient) : AnyShapeStyle(isHovering ? tint.opacity(0.14) : Color.subtleBackground))
            }
            .overlay {
                RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous)
                    .stroke(isHovering && !isActive ? tint.opacity(0.4) : Color.separatorSoft, lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isWorking || isDisabled)
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovering)
        .help(help)
    }
}

// MARK: - Panel visibility

/// The panel's own window, so the update loop can idle while the menu is closed.
@MainActor
private final class PanelWindowBox {
    weak var window: NSWindow?

    /// Not yet attached means SwiftUI is still putting the panel on screen.
    var isOnScreen: Bool {
        guard let window else { return true }
        return window.isVisible && window.occlusionState.contains(.visible)
    }
}

private struct PanelWindowReader: NSViewRepresentable {
    let box: PanelWindowBox

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.box = box
        return view
    }

    func updateNSView(_ nsView: ReaderView, context: Context) {}

    final class ReaderView: NSView {
        var box: PanelWindowBox?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            box?.window = window
        }
    }
}
