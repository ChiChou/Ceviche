import Foundation

/// Three-way merge of groups (stacks) changed on two devices since they last agreed. A photo's group alone can't be
/// merged photo by photo: one device grouping 1, 2, 3 while the other grouped 3, 4 would leave a group without its
/// cover, or a group of one. So the merge works on which photos are together: each pair takes the side that changed it,
/// and since a pair is only together or not, the two sides never disagree on one. Groups that grew on both sides join
/// into one, as grouping photos already in a group does here. When one side took a group apart that the other added
/// to, the later side's groups are kept for those photos. Like `DevelopmentMerge`, it gives the same result whichever
/// side is "ours".
enum GroupMerge {
    /// Each photo's group, by cover ID, on one side. A photo missing is in no group.
    typealias Groups = [String: String]

    /// The groups of `photos` after the merge, by cover; nil for a photo in none. `oursClock` and `theirsClock` date
    /// each side's photos (which side changed later), and `earliest` names a group's cover when neither side gives one.
    static func merge(photos: Set<String>, base: Groups, ours: Groups, theirs: Groups,
                      oursClock: [String: Date], theirsClock: [String: Date], earliest: ([String]) -> String) -> [String: String?] {
        var result: [String: String?] = [:]
        for component in components(photos, [base, ours, theirs]) {
            let theirsWin = theirsLater(component, ours, theirs, oursClock, theirsClock)
            var groups: [[String]]
            switch merged(component, base, ours, theirs) {
            case .groups(let merged): groups = merged
            case .conflict: groups = grouping(component, theirsWin ? theirs : ours)
            }
            for photo in component { result[photo] = .some(nil) }
            for group in groups where group.count >= 2 {
                let cover = cover(Set(group), base, ours, theirs, theirsWin: theirsWin) ?? earliest(group)
                for photo in group { result[photo] = cover }
            }
        }
        return result
    }

    /// Photos linked by being in one group on any side, each set sorted.
    static func components(_ photos: Set<String>, _ sides: [Groups]) -> [[String]] {
        var parent = Dictionary(uniqueKeysWithValues: photos.map { ($0, $0) })
        func root(_ photo: String) -> String {
            var photo = photo
            while let up = parent[photo], up != photo { parent[photo] = parent[up]; photo = up }
            return photo
        }
        for side in sides {
            var first: [String: String] = [:]
            for (photo, group) in side.sorted(by: { $0.key < $1.key }) where photos.contains(photo) {
                if let other = first[group] { parent[root(photo)] = root(other) } else { first[group] = photo }
            }
        }
        return Dictionary(grouping: photos, by: root).values.map { $0.sorted() }.sorted { $0[0] < $1[0] }
    }

    enum Outcome { case groups([[String]]), conflict }
    /// Pair by pair, then whole groups: a merged pairing that isn't whole groups is fine while it only adds pairs
    /// (groups grown on both sides join), and a conflict once it also drops a pair the base had.
    static func merged(_ photos: [String], _ base: Groups, _ ours: Groups, _ theirs: Groups) -> Outcome {
        func together(_ side: Groups, _ a: String, _ b: String) -> Bool { side[a].map { $0 == side[b] } ?? false }
        var linked: [String: Set<String>] = [:]
        var dropped = false
        for (i, a) in photos.enumerated() {
            for b in photos[(i + 1)...] {
                let was = together(base, a, b), o = together(ours, a, b), t = together(theirs, a, b)
                let now = o == t ? o : (o == was ? t : o)
                if was && !now { dropped = true }
                if now { linked[a, default: []].insert(b); linked[b, default: []].insert(a) }
            }
        }
        var seen: Set<String> = [], groups: [[String]] = []
        for photo in photos where !seen.contains(photo) {
            var group: [String] = [], queue = [photo]
            seen.insert(photo)
            while let next = queue.popLast() {
                group.append(next)
                for other in linked[next] ?? [] where !seen.contains(other) { seen.insert(other); queue.append(other) }
            }
            if dropped, group.contains(where: { (linked[$0]?.count ?? 0) != group.count - 1 }) { return .conflict }
            groups.append(group.sorted())
        }
        return .groups(groups)
    }

    static func grouping(_ photos: [String], _ side: Groups) -> [[String]] {
        Dictionary(grouping: photos.filter { side[$0] != nil }, by: { side[$0]! }).values.map { $0.sorted() }
    }

    /// The side whose photos changed last; equal times settle on the content, the same way on every device.
    static func theirsLater(_ photos: [String], _ ours: Groups, _ theirs: Groups, _ oursClock: [String: Date], _ theirsClock: [String: Date]) -> Bool {
        let o = photos.compactMap { oursClock[$0] }.max() ?? .distantPast, t = photos.compactMap { theirsClock[$0] }.max() ?? .distantPast
        if o != t { return t > o }
        func key(_ side: Groups) -> String { photos.map { $0 + "=" + (side[$0] ?? "") }.joined(separator: ",") }
        return key(theirs) > key(ours)
    }

    /// The cover each side gives `group`, merged like any other setting; nil when none of them is in the group.
    static func cover(_ group: Set<String>, _ base: Groups, _ ours: Groups, _ theirs: Groups, theirsWin: Bool) -> String? {
        func of(_ side: Groups) -> String? {
            let covers = Set(group.compactMap { side[$0] }).intersection(group)
            return covers.count == 1 ? covers.first : nil
        }
        let b = of(base), o = of(ours), t = of(theirs)
        let picked = o == t ? o : (o == b ? t : (t == b ? o : (theirsWin ? t : o)))
        return picked ?? (theirsWin ? t ?? o : o ?? t)
    }
}
