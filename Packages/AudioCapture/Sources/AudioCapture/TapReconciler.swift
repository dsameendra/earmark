import Foundation

/// When to act on a changed process list (plan 4.3). Pure: time comes in as a value.
///
/// Changes are collected until they stop for `debounce` (never longer than `maximumWait`), rebuilds are kept
/// `minimumInterval` apart and at most `perWindow` happen within `window`. A change that has to wait is never dropped.
struct TapReconciler: Sendable, Equatable {
    var debounce: Duration = .milliseconds(300)
    var maximumWait: Duration = .seconds(2)
    var minimumInterval: Duration = .seconds(2)
    var window: Duration = .seconds(60)
    var perWindow = 10

    private var firstChange: Duration?
    private var lastChange: Duration = .zero
    private var rebuilds: [Duration] = []

    /// When the collected changes should be looked at; nil when there are none.
    var deadline: Duration? {
        guard let firstChange else { return nil }
        let settled: Duration = lastChange + debounce
        let latest: Duration = firstChange + maximumWait
        var due = min(settled, latest)
        if let last = rebuilds.last { due = max(due, last + minimumInterval) }
        if rebuilds.count >= perWindow { due = max(due, rebuilds[rebuilds.count - perWindow] + window) }
        return due
    }

    mutating func changed(at now: Duration) {
        if firstChange == nil { firstChange = now }
        lastChange = now
    }

    /// True once, when the collected changes are due.
    mutating func take(at now: Duration) -> Bool {
        guard let deadline, now >= deadline else { return false }
        firstChange = nil
        return true
    }

    /// The tap was rebuilt or updated.
    mutating func rebuilt(at now: Duration) {
        rebuilds.append(now)
        if rebuilds.count > perWindow { rebuilds.removeFirst(rebuilds.count - perWindow) }
    }
}
