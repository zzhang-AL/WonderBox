import Foundation
import IOKit

/// Shared IOKit `IOAccelerator` user-client reader used by per-process GPU sampling and WindowServer attribution.
enum GPUAcceleratorInspector {
    /// Parses `"pid 175, WindowServer"` → `175`.
    static func parseCreatorPID(_ creator: String) -> pid_t? {
        guard let pidText = creator.split(separator: ",").first?.split(separator: " ").last,
              let pid = pid_t(pidText), pid > 0 else { return nil }
        return pid
    }

    /// Sums `accumulatedGPUTime` across a user client's `AppUsage` counters, or nil when absent.
    static func accumulatedGPUTime(of entry: io_registry_entry_t) -> UInt64? {
        guard let usage = IORegistryEntryCreateCFProperty(entry, "AppUsage" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [[String: Any]] else { return nil }
        var total: UInt64 = 0
        var found = false
        for counter in usage {
            if let time = (counter["accumulatedGPUTime"] as? NSNumber)?.uint64Value {
                total &+= time
                found = true
            }
        }
        return found ? total : nil
    }

    /// Visits every `IOAccelerator` child that carries `IOUserClientCreator`.
    /// Return `true` from `visitor` to retain ownership of `entry` (caller must `IOObjectRelease`);
    /// return `false` to release it immediately.
    static func enumerateUserClients(_ visitor: (_ entry: io_registry_entry_t, _ creator: String, _ pid: pid_t) -> Bool) {
        var roots: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &roots) == KERN_SUCCESS else {
            return
        }
        defer { IOObjectRelease(roots) }
        var root = IOIteratorNext(roots)
        while root != 0 {
            var children: io_iterator_t = 0
            if IORegistryEntryCreateIterator(root, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &children) == KERN_SUCCESS {
                var child = IOIteratorNext(children)
                while child != 0 {
                    var retained = false
                    if let creator = IORegistryEntryCreateCFProperty(child, "IOUserClientCreator" as CFString, kCFAllocatorDefault, 0)?
                        .takeRetainedValue() as? String,
                       let pid = parseCreatorPID(creator) {
                        retained = visitor(child, creator, pid)
                    }
                    if !retained { IOObjectRelease(child) }
                    child = IOIteratorNext(children)
                }
                IOObjectRelease(children)
            }
            IOObjectRelease(root)
            root = IOIteratorNext(roots)
        }
    }

    /// AGX publishes cumulative nanoseconds per Metal context. This is driver-dependent, not a
    /// promised cross-version API: leave GPU percentages unavailable if AppUsage is absent.
    static func allProcessGPUCounters() -> (contexts: [pid_t: [UInt64: UInt64]], available: Bool) {
        var result: [pid_t: [UInt64: UInt64]] = [:]
        var available = false
        enumerateUserClients { entry, _, pid in
            if let total = accumulatedGPUTime(of: entry) {
                var id: UInt64 = 0
                if IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS {
                    // Context IDs are stable within a registry entry; sum its API counters.
                    available = true
                    result[pid, default: [:]][id] = total
                }
            }
            return false
        }
        return (result, available)
    }
}
