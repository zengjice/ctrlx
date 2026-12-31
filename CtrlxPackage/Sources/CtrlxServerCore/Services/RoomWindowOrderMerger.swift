import Foundation

package enum RoomWindowOrderMerger {
    /// Reorder one native window's subset without moving tabs owned by another scene.
    package static func mergingWindowOrder(_ subset: [String], into all: [String]) -> [String]? {
        let members = Set(subset)
        guard members.count == subset.count, members.isSubset(of: Set(all)) else { return nil }
        var replacement = subset.makeIterator()
        return all.map { members.contains($0) ? (replacement.next() ?? $0) : $0 }
    }
}
