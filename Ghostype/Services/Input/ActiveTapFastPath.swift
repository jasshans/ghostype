import CoreGraphics
import Foundation

/// File overview:
/// Keeps Ghostype's consuming (`.defaultTap`) event taps off the main thread.
///
/// Why: macOS holds every key-down until each active tap's callback returns. The accept tap stays
/// enabled for the whole typing burst (see `InputMonitor.acceptTapIdleDisableSeconds`), so when its
/// callback lived on the main run loop every ordinary letter waited behind whatever the main thread
/// was doing — accessibility reads in slow hosts, overlay layout, streaming updates. Users saw their
/// own characters appear in "slow motion" system-wide. Now the taps run on a dedicated thread and
/// ordinary keys are answered there instantly; only keys Ghostype may actually consume (accept,
/// full-accept, cycle, global toggle, or anything while an emoji/macro capture is open) visit the
/// main actor, and even those give up after `mainThreadBudget` instead of freezing the keyboard.

/// All types here are `nonisolated`: the project defaults to MainActor isolation, and these run on
/// the tap thread, where a MainActor-isolated call would trap.

/// Thread-safe copy of the few settings the active taps need to classify a key without the main actor.
nonisolated struct ActiveTapFastPathSnapshot: Equatable, Sendable {
    var acceptKeyCode: CGKeyCode = 48
    var fullAcceptKeyCode: CGKeyCode = CGKeyCode(UInt16.max)
    var toggleKeyCode: CGKeyCode = CGKeyCode(UInt16.max)
    var captureActive = false

    static let tabKeyCode: CGKeyCode = 48
    static let spaceKeyCode: CGKeyCode = 49

    /// Whether the accept tap must ask the main actor about this key. Tab and Control+Option+Space
    /// are always routed so a binding change that has not reached the snapshot yet still works.
    func acceptTapNeedsMainActor(keyCode: CGKeyCode, flags: CGEventFlags) -> Bool {
        if captureActive { return true }
        if keyCode == acceptKeyCode || keyCode == fullAcceptKeyCode || keyCode == Self.tabKeyCode {
            return true
        }
        if keyCode == Self.spaceKeyCode, flags.contains(.maskControl), flags.contains(.maskAlternate) {
            return true
        }
        return false
    }

    /// Whether the toggle tap must ask the main actor about this key.
    func toggleTapNeedsMainActor(keyCode: CGKeyCode) -> Bool {
        toggleKeyCode != CGKeyCode(UInt16.max) && keyCode == toggleKeyCode
    }
}

/// Lock-protected holder for `ActiveTapFastPathSnapshot`, written on main and read on the tap thread.
nonisolated final class ActiveTapFastPathState: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot = ActiveTapFastPathSnapshot()

    func update(_ newValue: ActiveTapFastPathSnapshot) {
        lock.lock()
        snapshot = newValue
        lock.unlock()
    }

    func read() -> ActiveTapFastPathSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }
}

/// How a gated main-actor decision ended. `timedOut` is distinct from `answered(false)`: the
/// decision never ran, so the key passed through unexamined. Callers log that case, because a Tab
/// declined this way looks exactly like a Tab Ghostype chose not to accept, and without a log line
/// the two are indistinguishable after the fact.
nonisolated enum ActiveTapGateOutcome: Equatable, Sendable {
    case answered(Bool)
    case timedOut
}

/// Runs a main-actor decision for a tap callback with a time budget.
///
/// If the main thread does not pick the work up in time, the key passes through unchanged and the
/// late block is cancelled before it runs, so a slow app never freezes typing and a timed-out Tab is
/// never both delivered to the host and accepted.
nonisolated enum ActiveTapMainActorGate {
    static let mainThreadBudget: TimeInterval = 0.25

    /// Returns the block's answer, or `.timedOut` when the budget runs out before the main
    /// thread starts the block. A block that already started is waited out: its side effects
    /// (an insertion) must match the key's fate.
    static func run(
        budget: TimeInterval = mainThreadBudget,
        _ body: @escaping @MainActor () -> Bool
    ) -> ActiveTapGateOutcome {
        if Thread.isMainThread {
            return .answered(MainActor.assumeIsolated { body() })
        }
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var started = false
            var abandoned = false
            var result = false
        }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            box.lock.lock()
            if box.abandoned {
                box.lock.unlock()
                return
            }
            box.started = true
            box.lock.unlock()
            let value = MainActor.assumeIsolated { body() }
            box.lock.lock()
            box.result = value
            box.lock.unlock()
            done.signal()
        }
        if done.wait(timeout: .now() + budget) == .success {
            box.lock.lock()
            defer { box.lock.unlock() }
            return .answered(box.result)
        }
        box.lock.lock()
        if !box.started {
            box.abandoned = true
            box.lock.unlock()
            return .timedOut
        }
        box.lock.unlock()
        // Already running: its side effects (an insertion) must match the key's fate, so wait it out.
        done.wait()
        box.lock.lock()
        defer { box.lock.unlock() }
        return .answered(box.result)
    }
}

/// One background thread with its own run loop that hosts the consuming event taps.
nonisolated final class ActiveTapThread: @unchecked Sendable {
    static let shared = ActiveTapThread()

    private let ready = DispatchSemaphore(value: 0)
    private var loop: CFRunLoop?

    private init() {
        let thread = Thread { [weak self] in
            self?.loop = CFRunLoopGetCurrent()
            self?.ready.signal()
            // Keep the loop alive even before any tap source is added.
            let port = Port()
            RunLoop.current.add(port, forMode: .default)
            while true { CFRunLoopRun() }
        }
        thread.name = "com.ghostype.active-event-taps"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
    }

    var runLoop: CFRunLoop {
        loop ?? CFRunLoopGetMain()
    }
}
