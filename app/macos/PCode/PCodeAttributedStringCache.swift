import Foundation

/// Width-independent row text (parsed Markdown, tool and note strings) by item ID, so
/// remounting a row or rewrapping at a new width only re-runs layout. The transcript drops an
/// entry when its item changes and all of them when the look does.
@MainActor
final class PCodeAttributedStringCache {
    /// What the cache may hold, in UTF-16 units plus a per-entry overhead (`entryOverhead`):
    /// room for every row of a long transcript, so a width change re-lays out text without
    /// re-parsing it, while bounding a huge one.
    static let costLimit = 1_500_000
    static let entryOverhead = 64

    /// True during a sweep over rows nobody sees: it fills free room but evicts nothing.
    var isMeasuringOffscreen = false
    private(set) var cost = 0

    private var entries: [String: (value: NSAttributedString, seq: UInt64)] = [:]
    /// Insertion order for eviction; an entry whose `seq` no longer matches the cache is stale.
    private var order: [(id: String, seq: UInt64)] = []
    private var orderHead = 0
    private var seq: UInt64 = 0
    /// The newest row too big for the budget (`cost`), held outside it so a giant
    /// answer on screen is parsed once rather than on every remount and rewrap. The next
    /// oversized row replaces it.
    private var oversized: (id: String, value: NSAttributedString)?

    private static func cost(of value: NSAttributedString) -> Int {
        value.length + entryOverhead
    }

    func value(for id: String) -> NSAttributedString? {
        if let oversized, oversized.id == id { return oversized.value }
        return entries[id]?.value
    }

    func store(_ value: NSAttributedString, for id: String) {
        let valueCost = Self.cost(of: value)
        // One string bigger than the whole budget would evict everything else, then itself:
        // it gets the single oversized slot instead.
        guard valueCost <= Self.costLimit / 4 else {
            remove(for: id)
            // A sweep over rows nobody sees doesn't take the slot from one being read.
            if !isMeasuringOffscreen || oversized == nil { oversized = (id, value) }
            return
        }
        if oversized?.id == id { oversized = nil }
        if let old = entries[id] {
            cost -= Self.cost(of: old.value)
        } else if isMeasuringOffscreen, cost + valueCost > Self.costLimit {
            // A sweep over the whole transcript fills free room only; evicting would drop the
            // rows near the viewport for rows nobody is looking at.
            return
        }
        seq &+= 1
        entries[id] = (value, seq)
        order.append((id, seq))
        cost += valueCost
        while cost > Self.costLimit, orderHead < order.count {
            let oldest = order[orderHead]
            orderHead += 1
            guard let entry = entries[oldest.id], entry.seq == oldest.seq else { continue }
            entries.removeValue(forKey: oldest.id)
            cost -= Self.cost(of: entry.value)
        }
        compactOrderIfNeeded()
    }

    func remove(for id: String) {
        if oversized?.id == id { oversized = nil }
        if let old = entries.removeValue(forKey: id) {
            cost -= Self.cost(of: old.value)
            compactOrderIfNeeded()
        }
    }

    func removeAll(keepingCapacity: Bool) {
        entries.removeAll(keepingCapacity: keepingCapacity)
        order.removeAll(keepingCapacity: keepingCapacity)
        orderHead = 0
        cost = 0
        oversized = nil
    }

    /// Let go of every value but those of `ids`, and of the storage the rest used.
    func removeAll(except ids: Set<String>) {
        let kept = ids.compactMap { id in entries[id].map { (id, $0.value) } }
        let keptOversized = oversized.flatMap { ids.contains($0.id) ? $0 : nil }
        removeAll(keepingCapacity: false)
        for (id, value) in kept { store(value, for: id) }
        oversized = keptOversized
    }

    /// Drop stale order entries once they outnumber live ones, keeping the order list linear in the cache.
    private func compactOrderIfNeeded() {
        let stale = order.count - entries.count
        guard stale > 1024, stale > entries.count else { return }
        order = order[orderHead...].filter { entry in
            entries[entry.id]?.seq == entry.seq
        }
        orderHead = 0
    }
}
