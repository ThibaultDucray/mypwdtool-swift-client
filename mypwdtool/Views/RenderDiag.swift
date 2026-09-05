import Foundation

/// Temporary diagnostic instrumentation (2026-09-05) — added while chasing a "Not Responding"
/// hang reproduced clicking Delete on an entry. Reading `sample` output alone can't tell a
/// bounded-but-slow render cascade apart from a genuine infinite SwiftUI re-render loop; both
/// look identical as static call-tree structure (see EntryListView.staleVaults, which WAS an
/// infinite-loop contributor and got fixed, but the hang persisted after that fix and after a
/// full reboot — so something else is still driving repeated EntryListView/EntryDetailView body
/// evaluations). This logs every body evaluation with a running count + elapsed time since the
/// first one in the current burst (a burst resets after 2s of quiet), so the Console output
/// around the next hang shows exactly how many times body actually ran and over what span.
/// Safe to leave in (a print + a couple of static vars, no measurable cost) — remove once the
/// real cause is found.
enum RenderDiag {
    private static var counts: [String: Int] = [:]
    private static var burstStarts: [String: Date] = [:]

    static func logBodyEval(_ label: String) {
        let now = Date()
        if let start = burstStarts[label], now.timeIntervalSince(start) > 2 {
            counts[label] = 0
            burstStarts[label] = nil
        }
        if burstStarts[label] == nil { burstStarts[label] = now }
        let count = (counts[label] ?? 0) + 1
        counts[label] = count
        let elapsed = now.timeIntervalSince(burstStarts[label]!)
        print("[RenderDiag] \(label) body #\(count) at +\(String(format: "%.3f", elapsed))s")
    }
}
