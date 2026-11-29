import Foundation

/// How many snapshots to keep per period (SPEC §9, step 5).
public struct Retention: Sendable, Equatable {
    public var daily: Int
    public var weekly: Int
    public var monthly: Int

    public init(daily: Int = 7, weekly: Int = 4, monthly: Int = 12) {
        self.daily = daily
        self.weekly = weekly
        self.monthly = monthly
    }

    /// The reference CLI's defaults: a week of dailies, a month of weeklies, a year of monthlies.
    public static let standard = Retention()

    /// Grandfather-father-son rotation. Keeps the newest snapshot overall, plus
    /// the newest in each of the `daily` most recent days, `weekly` most recent
    /// ISO weeks and `monthly` most recent months **that have snapshots**.
    ///
    /// Periods without snapshots don't use up a slot, so a Mac that was off for
    /// a week loses nothing. Counting calendar periods back from today instead
    /// would let a long holiday age every daily out at once.
    public func keep<Key: Hashable>(_ snapshots: [Key: Timestamp]) -> Set<Key> {
        // Ties (two snapshots in the same second) are broken arbitrarily but
        // both orderings keep one of them, which is all retention promises.
        let newestFirst = snapshots.keys.sorted { snapshots[$0]! > snapshots[$1]! }
        var keep = Set(newestFirst.prefix(1))

        func period(_ count: Int, _ label: (Timestamp) -> String) {
            var seen: [String] = []
            for key in newestFirst {
                let p = label(snapshots[key]!)
                guard !seen.contains(p) else { continue }
                if seen.count >= count { break }
                seen.append(p)
                keep.insert(key)
            }
        }
        period(daily) { let c = $0.civil; return "\(c.year)-\(c.month)-\(c.day)" }
        period(weekly) { let w = $0.isoWeek; return "\(w.year)-W\(w.week)" }
        period(monthly) { let c = $0.civil; return "\(c.year)-\(c.month)" }
        return keep
    }
}
