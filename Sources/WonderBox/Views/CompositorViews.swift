import AppKit
import SwiftUI

/// Names the app behind a WindowServer spike as soon as it is detected.
struct CompositorAlertBanner: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var compositor: CompositorMonitor
    @ObservedObject var probe: CompositorProbe
    @State private var unexplainedDismissedAt: Date?

    var body: some View {
        if let finding = compositor.alert, let contribution = compositor.contributions[finding.app.id] {
            banner(color: contribution.value >= 15 ? .critical : .warning) {
                Image(nsImage: ApplicationIconCache.icon(for: URL(fileURLWithPath: finding.app.path)))
                    .resizable().scaledToFit().frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(finding.app.name) is using about \(AppFormatters.decimalPercent(contribution.value)) GPU through WindowServer")
                        .font(.subheadline.weight(.semibold))
                    Text("WindowServer went from \(AppFormatters.decimalPercent(finding.before)) to \(AppFormatters.decimalPercent(finding.after)) after it \(finding.kind.title). Activity Monitor shows this as WindowServer.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if let running = NSRunningApplication(processIdentifier: finding.app.pid) {
                    Button("Hide") { running.hide() }
                }
                Button("Verify") { probe.start([finding.app], monitor: compositor) }
                    .disabled(probe.isRunning)
                    .help("Hide the app for a few seconds and measure how much WindowServer drops")
                dismissButton { compositor.alert = nil }
            }
        } else if compositor.unexplained > 0, !recentlyDismissed {
            banner(color: .warning) {
                Image(systemName: "questionmark.circle.fill")
                    .font(.system(size: 24)).foregroundStyle(Color.warning)
                VStack(alignment: .leading, spacing: 3) {
                    Text("WindowServer has \(AppFormatters.decimalPercent(compositor.unexplained)) GPU load from an unknown app")
                        .font(.subheadline.weight(.semibold))
                    Text("Probably an app that was already running. A quick check measures which apps redraw the most, then briefly hides the top suspects to confirm.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button("Quick Check") {
                    model.selection = .gpu
                    probe.start(CompositorProbe.candidates(rankedBy: compositor), monitor: compositor)
                }
                .disabled(probe.isRunning)
                dismissButton { unexplainedDismissedAt = Date() }
            }
        }
    }

    private var recentlyDismissed: Bool {
        unexplainedDismissedAt.map { Date().timeIntervalSince($0) < 120 } ?? false
    }

    private func banner<Content: View>(color: Color, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) { content() }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(color.opacity(0.09))
            .clipShape(RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous).stroke(color.opacity(0.3), lineWidth: 1)
            }
    }

    private func dismissButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: "xmark") }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Dismiss message")
            .accessibilityLabel("Dismiss message")
    }
}

/// WindowServer load broken down by the apps causing it, with the quick check and a change log.
struct CompositorPanel: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var compositor: CompositorMonitor
    @ObservedObject var probe: CompositorProbe
    /// Refreshed on a timer while visible rather than per render: listing windows is not free.
    @State private var candidates: [CompositorApp] = []
    @State private var canScan = RedrawSampler.hasPermission

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Window Compositing", systemImage: "macwindow.on.rectangle").font(.headline)
                Spacer()
                StatusPill(text: "WindowServer \(AppFormatters.decimalPercent(compositor.compositorGPU))",
                           color: compositor.compositorGPU - compositor.floor >= 20 ? .critical : Color(hex: 0xF18B43),
                           symbol: "gauge.with.dots.needle.33percent")
            }
            Text("WindowServer draws every window and runs Core Animation's renderer. An app that animates nonstop, redraws too often or uses large translucent windows can show 0% GPU itself while WindowServer climbs. When an app launches, comes forward, hides or quits, any jump in WindowServer is credited to it here.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 18, alignment: .top)], alignment: .leading, spacing: 18) {
                breakdown
                quickCheck
            }
            Divider()
            changes
        }
        .appPanel()
        .task {
            while !Task.isCancelled {
                if !model.hasVisibleWindow {
                    await WindowVisibilityWaiter.wait { model.hasVisibleWindow }
                    if Task.isCancelled { break }
                }
                if !probe.isRunning { candidates = CompositorProbe.candidates(rankedBy: compositor) }
                canScan = RedrawSampler.hasPermission
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    // MARK: Breakdown

    private var breakdown: some View {
        let parts = compositor.sortedContributions
        let total = max(compositor.compositorGPU, compositor.floor + compositor.totalAttributed + compositor.unexplained, 1)
        return VStack(alignment: .leading, spacing: 10) {
            Text("Where it comes from").font(.subheadline.weight(.semibold))
            GeometryReader { proxy in
                HStack(spacing: 1) {
                    segment(compositor.floor, of: total, width: proxy.size.width, color: Color.secondary.opacity(0.35))
                    ForEach(parts) { part in
                        segment(part.value, of: total, width: proxy.size.width, color: part.value >= 15 ? .critical : Color(hex: 0xF18B43))
                    }
                    segment(compositor.unexplained, of: total, width: proxy.size.width, color: Color.warning.opacity(0.55))
                    Spacer(minLength: 0)
                }
            }
            .frame(height: 12)
            .background(Color.subtleBackground)
            .clipShape(Capsule())

            legend(color: Color.secondary.opacity(0.35), title: String(localized: "Baseline"), value: compositor.floor)
            ForEach(parts) { part in
                HStack(spacing: 8) {
                    Image(nsImage: ApplicationIconCache.icon(for: URL(fileURLWithPath: part.app.path)))
                        .resizable().scaledToFit().frame(width: 18, height: 18)
                    Text(part.app.name).lineLimit(1)
                    Spacer()
                    Text("+\(AppFormatters.decimalPercent(part.value))")
                        .monospacedDigit().fontWeight(.semibold)
                        .foregroundStyle(part.value >= 15 ? Color.critical : Color(hex: 0xF18B43))
                    if let running = NSRunningApplication(processIdentifier: part.app.pid) {
                        Button("Hide") { running.hide() }.controlSize(.small)
                    }
                }
                .font(.subheadline)
                .help(source(part))
            }
            if compositor.unexplained > 0 {
                legend(color: Color.warning.opacity(0.55), title: String(localized: "Unknown source"), value: compositor.unexplained)
            }
            if parts.isEmpty && compositor.unexplained == 0 {
                Text("No app is adding noticeable load right now.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func source(_ part: CompositorAttribution.Contribution) -> String {
        let time = part.date.formatted(date: .omitted, time: .standard)
        switch part.source {
        case .event(let kind): return String(localized: "Measured when it \(kind.title) at \(time)")
        case .probe: return String(localized: "Measured by the quick check at \(time)")
        }
    }

    private func segment(_ value: Double, of total: Double, width: CGFloat, color: Color) -> some View {
        color.frame(width: max(width * value / total, value > 0 ? 2 : 0))
    }

    private func legend(color: Color, title: String, value: Double) -> some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 3).fill(color).frame(width: 18, height: 10)
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(AppFormatters.decimalPercent(value)).monospacedDigit().foregroundStyle(.secondary)
        }
        .font(.subheadline)
    }

    // MARK: Quick check

    private var quickCheck: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Quick check").font(.subheadline.weight(.semibold))
            Text(canScan
                 ? "First measures how much each app redraws, without hiding anything. Then it hides only the top suspects for about three seconds each and measures how much WindowServer drops. Each app comes back right away."
                 : "Hides apps with visible windows one at a time for about three seconds, most suspicious first, and measures how much WindowServer drops. Each app comes back right away; the check stops once one app explains most of the load.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !canScan {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "rectangle.dashed.badge.record").foregroundStyle(.secondary)
                    Text("Allow Screen Recording to find the source by measuring redraws instead of hiding every app. WonderBox only reads which areas changed; nothing is recorded or saved.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Allow…") {
                        RedrawSampler.requestPermission()
                        canScan = RedrawSampler.hasPermission
                    }
                    .controlSize(.small)
                }
            }
            HStack {
                if probe.isRunning {
                    Button("Cancel", role: .cancel) { probe.cancel() }
                } else {
                    Button {
                        probe.start(CompositorProbe.candidates(rankedBy: compositor), monitor: compositor)
                    } label: {
                        Label("Start Quick Check", systemImage: "eye.slash")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(candidates.isEmpty || compositor.compositorPID == nil)
                    Text("Up to \(CompositorProbe.estimatedSeconds(for: candidates.count, scanning: canScan && candidates.count > 1)) seconds")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            switch probe.phase {
            case .running(let step, let progress):
                ProgressView(value: progress) { Text(step).font(.caption) }
            case .cancelled:
                Text("Cancelled; every window is back.").font(.caption).foregroundStyle(.secondary)
            case .finished(let date):
                results(at: date)
            case .idle:
                if !candidates.isEmpty {
                    Text("Order: \(candidates.map(\.name).joined(separator: " → "))")
                        .font(.caption).foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func results(at date: Date) -> some View {
        let scale = max(probe.results.map(\.compositorDrop).max() ?? 0, 1)
        return VStack(alignment: .leading, spacing: 8) {
            Text("WindowServer \(AppFormatters.decimalPercent(probe.baseline)) before · \(date.formatted(date: .omitted, time: .standard))")
                .font(.caption).foregroundStyle(.secondary)
            if probe.baseline < 5 {
                Text("WindowServer was nearly idle, so the result says little. Run it again while the GPU is busy.")
                    .font(.caption).foregroundStyle(Color.warning)
            }
            if let message = probe.scanMessage {
                Text(message).font(.caption).foregroundStyle(Color.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let redraw = probe.redraw {
                redrawRanking(redraw)
                if probe.results.isEmpty {
                    Text("No app redraws enough to explain WindowServer's load, so no app was hidden.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Confirmed by hiding").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        .padding(.top, 4)
                }
            }
            ForEach(probe.results) { result in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Image(nsImage: ApplicationIconCache.icon(for: URL(fileURLWithPath: result.app.path)))
                            .resizable().scaledToFit().frame(width: 18, height: 18)
                        Text(result.app.name).lineLimit(1)
                        Spacer()
                        if result.compositorDrop >= probe.noise {
                            Text("−\(AppFormatters.decimalPercent(result.compositorDrop))").monospacedDigit().fontWeight(.semibold)
                        } else {
                            Text("No clear effect").foregroundStyle(.tertiary)
                        }
                    }
                    .font(.subheadline)
                    if result.compositorDrop >= probe.noise {
                        GeometryReader { proxy in
                            Capsule().fill(Color(hex: 0xF18B43)).frame(width: proxy.size.width * result.compositorDrop / scale)
                        }
                        .frame(height: 4)
                    }
                }
            }
            if !probe.isExplained {
                displaySetup
            }
        }
    }

    private func redrawRanking(_ redraw: RedrawSampler.Result) -> some View {
        let shown = redraw.shares.prefix(5).filter { $0.screensPerSecond >= 0.01 }
        let scale = max(shown.first?.screensPerSecond ?? 0, .ulpOfOne)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Redraw by app").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                if let overhead = probe.scanOverhead, overhead >= probe.noise {
                    Text("The scan itself added about \(AppFormatters.decimalPercent(overhead))")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
            }
            if shown.isEmpty {
                Text("No app window changed during the scan.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(shown) { share in
                HStack(spacing: 8) {
                    Image(nsImage: ApplicationIconCache.icon(for: URL(fileURLWithPath: share.app.path)))
                        .resizable().scaledToFit().frame(width: 16, height: 16)
                    Text(share.app.name).lineLimit(1)
                    Spacer()
                    Text("\(String(format: "%.1f", share.screensPerSecond)) screens/s · \(Int(share.framesPerSecond.rounded())) fps")
                        .monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.caption)
                .background(alignment: .leading) {
                    GeometryReader { proxy in
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color(hex: 0x7A67D8).opacity(0.12))
                            .frame(width: proxy.size.width * share.screensPerSecond / scale)
                    }
                }
                .help("Redrawn area per second, measured in full screens, and frames that changed per second (capture runs at up to 60 fps)")
            }
        }
    }

    /// Shown when no app explains the load: the display setup costs WindowServer work every frame.
    private var displaySetup: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Display setup").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.top, 4)
            if probe.displayNotes.isEmpty {
                Text("Nothing unusual: no external display, high refresh rate or heavily scaled resolution. The load may come from system UI or menu bar items, which the check does not hide.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(probe.displayNotes, id: \.self) { note in
                    Label(note, systemImage: "display").font(.caption).foregroundStyle(.secondary)
                }
                Text("Try the same workload without that setting to see if WindowServer drops.")
                    .font(.caption).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Changes

    private var changes: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recent changes").font(.subheadline.weight(.semibold))
            if compositor.findings.isEmpty {
                Text("No noticeable jumps yet. Open or switch to the app you suspect.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(compositor.findings.prefix(8)) { finding in
                HStack(spacing: 10) {
                    Text(finding.date, format: .dateTime.hour().minute().second())
                        .font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                        .frame(width: 64, alignment: .leading)
                    Text("\(finding.app.name) \(finding.kind.title)").lineLimit(1)
                    if finding.ambiguous {
                        Image(systemName: "arrow.triangle.branch").font(.caption).foregroundStyle(.tertiary)
                            .help("Another app changed at the same time; the step may be shared")
                    }
                    Spacer()
                    Text("\(AppFormatters.decimalPercent(finding.before)) → \(AppFormatters.decimalPercent(finding.after))")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Text((finding.delta >= 0 ? "+" : "−") + AppFormatters.decimalPercent(abs(finding.delta)))
                        .monospacedDigit().fontWeight(.semibold)
                        .foregroundStyle(finding.delta >= 0 ? Color(hex: 0xF18B43) : Color.healthy)
                        .frame(width: 56, alignment: .trailing)
                }
                .font(.subheadline)
            }
        }
    }
}
