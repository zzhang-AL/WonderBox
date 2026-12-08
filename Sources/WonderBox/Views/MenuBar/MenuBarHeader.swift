import SwiftUI

enum MenuFormatting {
    /// "119 GB" → ("119", "GB"), "16%" → ("16", "%"), so the number can be set larger than its unit.
    static func split(_ text: String) -> (value: String, unit: String) {
        if text.hasSuffix("%") { return (String(text.dropLast()), "%") }
        if let space = text.lastIndex(where: { $0 == " " || $0 == "\u{00A0}" }) {
            return (String(text[..<space]), String(text[text.index(after: space)...]))
        }
        return (text, "")
    }

    /// "Apple M4 Pro" → "M4 Pro"; the vendor adds nothing in a chip.
    static func chipName(_ processor: String) -> String {
        processor.hasPrefix("Apple ") ? String(processor.dropFirst(6)) : processor
    }

    static func mean(_ values: some Collection<Double>) -> Double {
        values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
    }
}

struct MenuHealthHeader: View {
    @ObservedObject var metrics: MetricsStore
    let systemInfo: SystemInformation
    let isRefreshing: Bool
    let refresh: () -> Void
    let open: (AppSection) -> Void

    private var health: SystemHealth {
        SystemHealth(snapshot: metrics.snapshot, recentCPU: MenuFormatting.mean(metrics.cpuHistory.suffix(5)))
    }

    var body: some View {
        let health = health
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Button { open(.overview) } label: {
                    HealthRing(score: health.score, color: health.grade.color)
                }
                .buttonStyle(.plain)
                .help(health.issues.isEmpty
                      ? String(localized: "No issues found")
                      : health.issues.map(\.title).joined(separator: "\n"))
                .accessibilityLabel(String(localized: "Health score \(health.score), \(health.grade.title)"))

                VStack(alignment: .leading, spacing: 2) {
                    Text(health.grade.title)
                        .font(.system(size: 18, weight: .semibold, design: .rounded))
                    Text(health.issues.first?.title ?? String(localized: "Everything looks normal"))
                        .font(.caption)
                        .foregroundStyle(issueColor(health))
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button(action: refresh) {
                    Group {
                        if isRefreshing {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .keyboardShortcut("r")
                .disabled(isRefreshing)
                .help("Refresh Status (⌘R)")
                .accessibilityLabel("Refresh menu bar status")
            }

            ViewThatFits(in: .horizontal) {
                chips(includeSystem: true)
                chips(includeSystem: false)
            }
        }
    }

    /// A good score can still carry a minor issue; it reads as a warning, not as good news.
    private func issueColor(_ health: SystemHealth) -> Color {
        guard !health.issues.isEmpty else { return .secondary }
        return health.grade == .poor ? .critical : .warning
    }

    private func chips(includeSystem: Bool) -> some View {
        HStack(spacing: 6) {
            InfoChip(text: MenuFormatting.chipName(systemInfo.processorName))
            InfoChip(text: AppFormatters.memory(metrics.snapshot.memory.total))
            if includeSystem {
                InfoChip(text: systemInfo.operatingSystem)
            }
            InfoChip(text: String(localized: "Up \(AppFormatters.duration(metrics.snapshot.uptime))"))
        }
        .fixedSize()
    }
}

private struct HealthRing: View {
    let score: Int
    let color: Color

    var body: some View {
        ZStack {
            Circle()
                .stroke(color.opacity(0.15), lineWidth: 4)
            Circle()
                .trim(from: 0, to: CGFloat(score) / 100)
                .stroke(color, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text("\(score)")
                .font(.system(size: 16, weight: .bold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
        }
        .frame(width: 46, height: 46)
        .animation(.easeOut(duration: 0.4), value: score)
    }
}

private struct InfoChip: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.subtleBackground)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}
