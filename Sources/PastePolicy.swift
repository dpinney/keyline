import Foundation

/// A paste request is scoped to the process the user selected. Never redirect
/// a request to whichever app happens to be in the foreground later.
struct DirectPastePolicy {
    let destination: Int32?
    let owner: Int32
    let changeCount: Int

    func permits(frontmost: Int32?, stillRunning: Bool, permitted: Bool, secure: Bool,
                 excluded: Bool, currentChangeCount: Int) -> Bool {
        guard let destination, destination > 0, owner != destination else { return false }
        return destination == frontmost && stillRunning && permitted && !secure && !excluded
            && currentChangeCount == changeCount
    }
}

enum PasteQueuePolicy {
    /// Only the explicit queue is considered. Never substitute recent history
    /// for missing rows or silently truncate a queued item's body.
    static func textEntries(ids: [UUID], clips: [HistoryClip], days: Int, now: Date,
                            limit: Int) -> [HistoryClip] {
        guard !ids.isEmpty, limit > 0 else { return [] }
        let byID = Dictionary(clips.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Share the same eligibility rules as keyboard history. Reject NUL
        // before applying the limit so it cannot displace a later valid row.
        let selected = ids.compactMap { byID[$0] }.filter { $0.text.utf8.count <= 2048 && !$0.text.utf8.contains(0) }
        return Array(ClipboardRules.keyboard(selected, days: days, now: now).prefix(limit))
    }
}
