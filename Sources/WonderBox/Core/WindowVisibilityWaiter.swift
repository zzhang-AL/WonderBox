import AppKit
import os

/// Suspends a monitoring loop with zero idle wakeups until `isVisible()` turns true or the task
/// is cancelled.
@MainActor
enum WindowVisibilityWaiter {
    private static let notifications: [Notification.Name] = [
        NSWindow.didChangeOcclusionStateNotification,
        NSWindow.didBecomeKeyNotification,
        NSWindow.didDeminiaturizeNotification,
        NSApplication.didUnhideNotification,
        NSApplication.didBecomeActiveNotification
    ]

    private final class WaitHandle: Sendable {
        private final class Box: @unchecked Sendable {
            var continuation: CheckedContinuation<Void, Never>?
            var observers: [NSObjectProtocol] = []
            var finished = false
        }

        private let state = OSAllocatedUnfairLock(initialState: Box())

        func install(continuation: CheckedContinuation<Void, Never>) -> Bool {
            state.withLock { box in
                if box.finished { return false }
                box.continuation = continuation
                return true
            }
        }

        func install(observers: [NSObjectProtocol]) -> Bool {
            state.withLock { box in
                if box.finished { return false }
                box.observers = observers
                return true
            }
        }

        func finish() {
            let (continuation, observers) = state.withLock { box -> (CheckedContinuation<Void, Never>?, [NSObjectProtocol]) in
                guard !box.finished else { return (nil, []) }
                box.finished = true
                let cont = box.continuation
                let obs = box.observers
                box.continuation = nil
                box.observers = []
                return (cont, obs)
            }
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
            continuation?.resume()
        }
    }

    static func wait(untilVisible isVisible: @escaping @MainActor () -> Bool) async {
        guard !Task.isCancelled, !isVisible() else { return }
        let handle = WaitHandle()

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard handle.install(continuation: continuation) else {
                    continuation.resume()
                    return
                }
                if Task.isCancelled || isVisible() {
                    handle.finish()
                    return
                }
                let center = NotificationCenter.default
                let added = notifications.map { name in
                    center.addObserver(forName: name, object: nil, queue: .main) { _ in
                        MainActor.assumeIsolated {
                            if isVisible() { handle.finish() }
                        }
                    }
                }
                if !handle.install(observers: added) {
                    added.forEach(center.removeObserver)
                } else if Task.isCancelled || isVisible() {
                    handle.finish()
                }
            }
        } onCancel: {
            handle.finish()
        }
    }
}
