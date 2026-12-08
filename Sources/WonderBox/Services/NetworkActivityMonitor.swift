import AppKit
import Foundation
import os

struct ApplicationNetworkUsage: Identifiable, Equatable, Sendable {
    var id: URL { location }
    let location: URL
    let name: String
    let processCount: Int
    let downPerSecond: UInt64
    let upPerSecond: UInt64
    /// Bytes since the Network page started measuring.
    let received: UInt64
    let sent: UInt64
    let isQuittable: Bool
}

struct NetworkTraffic: Equatable, Sendable {
    var received: UInt64 = 0
    var sent: UInt64 = 0
}

/// Incremental parser for `nettop -P -d -x -J bytes_in,bytes_out -L 0`, which prints one block per
/// interval: a ",bytes_in,bytes_out," header, then "name.pid,in,out," lines with per-interval deltas.
/// The first block holds totals since each socket opened rather than deltas, so it is dropped.
/// Output comes through a pseudo-terminal, so lines end in "\r\n".
final class NettopStreamParser: Sendable {
    private struct State {
        var buffer = Data()
        var block: [pid_t: NetworkTraffic] = [:]
        var headersSeen = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Feeds raw output; returns blocks completed by it.
    func feed(_ data: Data) -> [[pid_t: NetworkTraffic]] {
        state.withLock { box in
            box.buffer.append(data)
            var completed: [[pid_t: NetworkTraffic]] = []
            while let newline = box.buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = String(decoding: box.buffer[box.buffer.startIndex..<newline], as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
                box.buffer.removeSubrange(box.buffer.startIndex...newline)
                if Self.isHeader(line) {
                    if box.headersSeen > 1 { completed.append(box.block) }
                    box.headersSeen += 1
                    box.block = [:]
                } else if let entry = Self.parse(line) {
                    box.block[entry.pid, default: NetworkTraffic()].received &+= entry.traffic.received
                    box.block[entry.pid, default: NetworkTraffic()].sent &+= entry.traffic.sent
                }
            }
            return completed
        }
    }

    static func isHeader(_ line: String) -> Bool {
        line.hasSuffix(",bytes_in,bytes_out,") || line.hasPrefix(",bytes_in")
    }

    /// "Google Chrome H.77072,1960,1802," → pid 77072. Names are truncated and may contain dots or
    /// commas, so fields are taken from the right.
    static func parse(_ line: String) -> (pid: pid_t, traffic: NetworkTraffic)? {
        var fields = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        if fields.last == "" { fields.removeLast() }
        guard fields.count >= 3,
              let sent = UInt64(fields[fields.count - 1]),
              let received = UInt64(fields[fields.count - 2]) else { return nil }
        let name = fields[..<(fields.count - 2)].joined(separator: ",")
        guard let dot = name.lastIndex(of: "."), let pid = pid_t(name[name.index(after: dot)...]), pid > 0 else { return nil }
        return (pid, NetworkTraffic(received: received, sent: sent))
    }
}

/// Resolves PIDs to app metadata and computes per-second rates off the main actor.
private final class NettopAggregator: Sendable {
    private struct State {
        var totals: [String: NetworkTraffic] = [:]
        var pidPaths: [pid_t: String] = [:]
        var lastBlockTime: TimeInterval?
    }

    private let defaultInterval: TimeInterval
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(defaultInterval: TimeInterval) {
        self.defaultInterval = defaultInterval
    }

    func aggregate(_ block: [pid_t: NetworkTraffic], at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [ApplicationNetworkUsage] {
        // Resolve unknown PIDs outside the state lock so kernel/bundle queries never block readers.
        let cachedPaths = state.withLock { $0.pidPaths }
        var resolvedPaths: [pid_t: String] = [:]
        for pid in block.keys where cachedPaths[pid] == nil {
            if let executable = ProcessMemoryInspector.executablePath(of: pid) {
                resolvedPaths[pid] = ProcessMemoryInspector.applicationPath(forProcess: pid, executablePath: executable)
            }
        }

        let newlyResolved = resolvedPaths
        let (groups, totalsSnapshot, elapsed) = state.withLock { box -> ([String: (traffic: NetworkTraffic, count: Int)], [String: NetworkTraffic], TimeInterval) in
            for (pid, path) in newlyResolved { box.pidPaths[pid] = path }
            let elapsed: TimeInterval
            if let previous = box.lastBlockTime, now > previous {
                elapsed = max(0.5, now - previous)
            } else {
                elapsed = defaultInterval
            }
            box.lastBlockTime = now

            var groups: [String: (traffic: NetworkTraffic, count: Int)] = [:]
            for (pid, traffic) in block {
                guard let path = box.pidPaths[pid] else { continue }
                groups[path, default: (NetworkTraffic(), 0)].traffic.received &+= traffic.received
                groups[path, default: (NetworkTraffic(), 0)].traffic.sent &+= traffic.sent
                groups[path, default: (NetworkTraffic(), 0)].count += 1
            }
            for (path, group) in groups {
                box.totals[path, default: NetworkTraffic()].received &+= group.traffic.received
                box.totals[path, default: NetworkTraffic()].sent &+= group.traffic.sent
            }
            box.pidPaths = box.pidPaths.filter { block[$0.key] != nil }
            return (groups, box.totals, elapsed)
        }

        return totalsSnapshot.compactMap { path, total -> ApplicationNetworkUsage? in
            guard total.received > 0 || total.sent > 0 else { return nil }
            let current = groups[path]
            let metadata = ApplicationMetadataCache.metadata(for: path)
            return ApplicationNetworkUsage(
                location: metadata.location,
                name: metadata.name,
                processCount: current?.count ?? 0,
                downPerSecond: UInt64((Double(current?.traffic.received ?? 0) / elapsed).rounded()),
                upPerSecond: UInt64((Double(current?.traffic.sent ?? 0) / elapsed).rounded()),
                received: total.received,
                sent: total.sent,
                isQuittable: metadata.isQuittable
            )
        }
    }
}

/// Per-application network rates. `nettop` is the only public way to get per-process byte counts;
/// it runs as one streaming child process, and only while someone is looking at the Network page.
@MainActor
final class NetworkActivityMonitor: ObservableObject {
    @Published private(set) var applications: [ApplicationNetworkUsage] = []
    @Published private(set) var isRunning = false
    @Published private(set) var isUnavailable = false

    private var process: Process?
    private var output: FileHandle?
    private var demand = 0
    private var sessionID = UUID()
    private let interval = 3

    deinit {
        output?.readabilityHandler = nil
        process?.terminate()
    }

    func acquire() {
        demand += 1
        if demand == 1 { start() }
    }

    func release() {
        demand = max(0, demand - 1)
        if demand == 0 { stop() }
    }

    private func start() {
        let nettop = URL(fileURLWithPath: "/usr/bin/nettop")
        guard FileManager.default.isExecutableFile(atPath: nettop.path) else {
            isUnavailable = true
            return
        }
        // nettop fully buffers its output into a pipe (nothing arrives for minutes); a
        // pseudo-terminal makes it flush every line.
        var primary: Int32 = -1, secondary: Int32 = -1
        guard openpty(&primary, &secondary, nil, nil, nil) == 0 else {
            isUnavailable = true
            return
        }
        let output = FileHandle(fileDescriptor: primary, closeOnDealloc: true)
        let terminal = FileHandle(fileDescriptor: secondary, closeOnDealloc: true)
        let process = Process()
        process.executableURL = nettop
        process.arguments = ["-P", "-d", "-x", "-L", "0", "-s", String(interval), "-J", "bytes_in,bytes_out"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = terminal
        process.standardError = FileHandle.nullDevice

        let currentSession = UUID()
        sessionID = currentSession
        let parser = NettopStreamParser()
        let aggregator = NettopAggregator(defaultInterval: TimeInterval(interval))

        output.readabilityHandler = { [weak self] handle in
            // Use throwing read rather than `availableData` so closing the PTY (EIO) cannot raise an Obj-C exception.
            let data: Data
            do {
                guard let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty else {
                    handle.readabilityHandler = nil
                    return
                }
                data = chunk
            } catch {
                handle.readabilityHandler = nil
                return
            }
            for block in parser.feed(data) {
                let updated = aggregator.aggregate(block)
                Task { @MainActor in self?.publish(updated, for: currentSession) }
            }
        }
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor in self?.processEnded(for: currentSession) }
        }
        do {
            try process.run()
            // The child holds its own copy of the terminal; ours would keep the pty open after it exits.
            try? terminal.close()
            self.process = process
            self.output = output
            isRunning = true
            isUnavailable = false
        } catch {
            output.readabilityHandler = nil
            isUnavailable = true
        }
    }

    private func stop() {
        sessionID = UUID()
        output?.readabilityHandler = nil
        output = nil
        process?.terminate()
        process = nil
        isRunning = false
        applications = []
    }

    private func processEnded(for session: UUID) {
        guard session == sessionID else { return }
        output?.readabilityHandler = nil
        output = nil
        process = nil
        isRunning = false
        if demand > 0 { isUnavailable = true }
    }

    private func publish(_ updated: [ApplicationNetworkUsage], for session: UUID) {
        guard isRunning, session == sessionID else { return }
        applications = updated
    }

    func quit(_ usage: ApplicationNetworkUsage, force: Bool) {
        guard usage.isQuittable else { return }
        for app in ProcessMemoryInspector.runningApplications(at: usage.location) {
            _ = force ? app.forceTerminate() : app.terminate()
        }
    }
}
