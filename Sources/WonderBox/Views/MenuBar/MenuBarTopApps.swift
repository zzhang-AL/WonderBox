import AppKit
import SwiftUI

enum MenuTopAppsMetric: String, CaseIterable, Identifiable {
    case memory, cpu

    var id: Self { self }

    var title: String {
        switch self {
        case .memory: String(localized: "Memory")
        case .cpu: "CPU"
        }
    }

    var section: AppSection {
        switch self {
        case .memory: .memory
        case .cpu: .cpu
        }
    }
}

struct MenuTopApps: View {
    @ObservedObject var processor: ProcessorMonitor
    @ObservedObject var optimizer: MemoryOptimizer
    @Binding var metric: MenuTopAppsMetric
    let open: (AppSection) -> Void

    private struct Row: Identifiable, Equatable {
        var id: URL { location }
        let location: URL
        let name: String
        let value: Double
        let text: String
        let isQuittable: Bool
    }

    private static let limit = 5

    private var rows: [Row] {
        switch metric {
        case .memory:
            optimizer.applications
                .sorted { $0.footprint > $1.footprint }
                .prefix(Self.limit)
                .map { Row(location: $0.location, name: $0.name, value: Double($0.footprint),
                           text: AppFormatters.memory($0.footprint), isQuittable: $0.isQuittable) }
        case .cpu:
            processor.applications
                .filter(\.cpuAvailable)
                .sorted { $0.cpuPercent > $1.cpuPercent }
                .prefix(Self.limit)
                .map { Row(location: $0.location, name: $0.name, value: $0.cpuPercent,
                           text: AppFormatters.decimalPercent($0.cpuPercent), isQuittable: $0.isQuittable) }
        }
    }

    var body: some View {
        let rows = rows
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Top Apps")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("Sort by", selection: $metric) {
                    ForEach(MenuTopAppsMetric.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            }

            if rows.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.mini)
                    Text("Measuring…").font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 44)
            } else {
                let top = max(rows.first?.value ?? 0, .ulpOfOne)
                VStack(spacing: 2) {
                    ForEach(rows) { row in
                        MenuAppRow(
                            name: row.name, location: row.location, text: row.text,
                            share: row.value / top, tint: metric.section.tint, isQuittable: row.isQuittable,
                            open: { open(metric.section) },
                            quit: { force in quit(row.location, name: row.name, force: force) }
                        )
                    }
                }
            }
        }
        .padding(10)
        .background(Color.subtleBackground)
        .clipShape(RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous)
                .stroke(Color.separatorSoft, lineWidth: 1)
        }
    }

    private func quit(_ location: URL, name: String, force: Bool) {
        if force {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = String(localized: "Force Quit \(name)")
            alert.informativeText = String(localized: "Unsaved changes in \(name) will be lost.")
            alert.alertStyle = .warning
            alert.addButton(withTitle: String(localized: "Force Quit"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        Task {
            switch metric {
            case .memory:
                if let usage = optimizer.applications.first(where: { $0.location == location }) {
                    await optimizer.quit(usage, force: force)
                }
            case .cpu:
                if let usage = processor.applications.first(where: { $0.location == location }) {
                    await processor.quit(usage, force: force)
                }
            }
        }
    }
}

private struct MenuAppRow: View {
    let name: String
    let location: URL
    let text: String
    let share: Double
    let tint: Color
    let isQuittable: Bool
    let open: () -> Void
    let quit: (_ force: Bool) -> Void
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: ApplicationIconCache.icon(for: location))
                .resizable()
                .frame(width: 18, height: 18)
            Text(name)
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            Text(text)
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
            Menu {
                actions
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .opacity(isHovering ? 1 : 0)
            .accessibilityLabel(String(localized: "Actions for \(name)"))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(alignment: .leading) {
            GeometryReader { proxy in
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(tint.opacity(isHovering ? 0.16 : 0.09))
                    .frame(width: proxy.size.width * min(1, max(0, share)))
            }
        }
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onTapGesture(perform: open)
        .contextMenu { actions }
        .animation(.easeOut(duration: 0.3), value: share)
    }

    @ViewBuilder
    private var actions: some View {
        if isQuittable {
            Button("Quit") { quit(false) }
            Button("Force Quit…") { quit(true) }
            Divider()
        }
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([location]) }
        Button("Open in WonderBox", action: open)
    }
}
