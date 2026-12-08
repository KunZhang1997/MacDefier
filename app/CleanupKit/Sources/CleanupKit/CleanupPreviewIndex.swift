import Foundation

/// Immutable scan metadata. Filesystem work happens during preparation, never
/// during row rendering or checkbox changes. Execution still uses live PathGate checks.
struct CleanupPreviewIndex: Sendable {
    struct Location: Sendable {
        let group: Int
        let item: Int
    }

    struct SelectionIdentity: Hashable, Sendable {
        let paths: Set<String>
        let category: CleanupCategory
        let risk: CleanupRisk
        let appName: String?
    }

    struct Prepared: Sendable {
        let groups: [CleanupCategoryGroup]
        let index: CleanupPreviewIndex
    }

    private struct Record: Sendable {
        let id: String
        let path: String
        let components: [Substring]
        let bytes: UInt64
    }

    private(set) var locations: [String: Location] = [:]
    private(set) var paths: [String: [String]] = [:]
    private(set) var identities: [String: SelectionIdentity] = [:]
    private var records: [Record] = []
    private var recordIndexByID: [String: Int] = [:]
    private var parentRecordIndex: [Int] = []
    private var childRecordIndices: [[Int]] = []
    private var fileSnapshots: [String: UninstallFileBoundary.Snapshot] = [:]
    private(set) var totalBytes: UInt64 = 0
    private(set) var selectableCount: Int = 0
    private(set) var lowRiskCount: Int = 0
    private(set) var lowRiskBytes: UInt64 = 0

    /// O(1) 增量选中字节追踪器（无父子嵌套时 O(1)，含嵌套时仅遍历受影响子树，零字符串分配）
    struct SelectionTracker: Sendable {
        private var selectedFlags: [Bool]
        private(set) var selectedCount: Int
        private(set) var selectedBytes: UInt64

        init(index: CleanupPreviewIndex, initialSelectedIDs: Set<String>) {
            let count = index.records.count
            var flags = [Bool](repeating: false, count: count)
            var selCount = 0
            for (i, rec) in index.records.enumerated() where initialSelectedIDs.contains(rec.id) {
                flags[i] = true
                selCount += 1
            }
            self.selectedFlags = flags
            self.selectedCount = selCount
            self.selectedBytes = Self.computeTotal(index: index, flags: flags)
        }

        mutating func setSelected(id: String, selected: Bool, in index: CleanupPreviewIndex) -> Bool {
            guard let idx = index.recordIndexByID[id], idx < selectedFlags.count else { return false }
            guard selectedFlags[idx] != selected else { return false }

            // 检查是否已被某个已选祖先覆盖
            var ancestor = index.parentRecordIndex[idx]
            var coveredByAncestor = false
            while ancestor >= 0 {
                if selectedFlags[ancestor] {
                    coveredByAncestor = true
                    break
                }
                ancestor = index.parentRecordIndex[ancestor]
            }

            selectedFlags[idx] = selected
            selectedCount += selected ? 1 : -1

            if !coveredByAncestor {
                let subSelected = Self.highestSelectedDescendantBytes(of: idx, index: index, flags: selectedFlags)
                let own = index.records[idx].bytes
                if selected {
                    selectedBytes = selectedBytes &- subSelected &+ own
                } else {
                    selectedBytes = selectedBytes &- own &+ subSelected
                }
            }
            return true
        }

        private static func highestSelectedDescendantBytes(
            of idx: Int,
            index: CleanupPreviewIndex,
            flags: [Bool]
        ) -> UInt64 {
            let children = index.childRecordIndices[idx]
            if children.isEmpty { return 0 }
            var total: UInt64 = 0
            var stack = children
            while let cur = stack.popLast() {
                if flags[cur] {
                    total &+= index.records[cur].bytes
                } else {
                    let grand = index.childRecordIndices[cur]
                    if !grand.isEmpty {
                        stack.append(contentsOf: grand)
                    }
                }
            }
            return total
        }

        private static func computeTotal(index: CleanupPreviewIndex, flags: [Bool]) -> UInt64 {
            var total: UInt64 = 0
            var lastKept: String?
            for i in index.records.indices where flags[i] {
                let record = index.records[i]
                if let parent = lastKept, PathGate.hasComponentPrefix(record.path, prefix: parent) {
                    continue
                }
                total &+= record.bytes
                lastKept = record.path
            }
            return total
        }
    }

    func makeSelectionTracker(selectedIDs: Set<String>) -> SelectionTracker {
        SelectionTracker(index: self, initialSelectedIDs: selectedIDs)
    }

    /// Called on a utility task; a cancelled/superseded scan stops preparation too.
    static func prepare(
        _ result: [CleanupCategoryGroup],
        preserving selections: Set<SelectionIdentity> = []
    ) throws -> Prepared {
        var canonicalPaths: [String: String] = [:]
        func canonical(_ path: String) throws -> String {
            try Task.checkCancellation()
            if let cached = canonicalPaths[path] { return cached }
            let resolved = PathGate.normalize(path)
            canonicalPaths[path] = resolved
            return resolved
        }
        var groups = result
        var seenPaths = Set<String>()
        // Keep the established orphan-first cross-category ownership rule.
        for gi in groups.indices.sorted(by: {
            (groups[$0].category == .orphans ? 0 : 1) < (groups[$1].category == .orphans ? 0 : 1)
        }) {
            var items: [CleanableItem] = []
            for item in groups[gi].items {
                if try seenPaths.insert(canonical(item.path)).inserted { items.append(item) }
            }
            groups[gi].items = items
        }
        groups.removeAll { $0.items.isEmpty && !$0.isPartial }

        var index = CleanupPreviewIndex()
        for gi in groups.indices {
            for ii in groups[gi].items.indices {
                let item = groups[gi].items[ii]
                var uniquePaths = Set<String>()
                var displayPaths: [String] = []
                for path in [item.path] + item.extraPaths {
                    if try uniquePaths.insert(canonical(path)).inserted { displayPaths.append(path) }
                }
                let identity = SelectionIdentity(paths: uniquePaths, category: item.category,
                                                 risk: item.risk, appName: item.appName)
                groups[gi].items[ii].isSelected = item.risk != .skip && selections.contains(identity)
                index.locations[item.id] = Location(group: gi, item: ii)
                index.paths[item.id] = displayPaths
                index.identities[item.id] = identity
                for path in displayPaths where index.fileSnapshots[path] == nil {
                    // Identity only: normal directory content/mtime changes do
                    // not invalidate an otherwise reusable preview.
                    index.fileSnapshots[path] = try? UninstallFileBoundary.snapshot(path)
                }
                let primary = try canonical(item.path)
                index.records.append(Record(id: item.id, path: primary,
                                            components: primary.split(separator: "/"), bytes: item.bytes))
            }
        }
        try Task.checkCancellation()
        index.records.sort { lhs, rhs in
            if lhs.path == rhs.path { return lhs.bytes > rhs.bytes }
            return lhs.components.lexicographicallyPrecedes(rhs.components)
        }
        // 预建父子覆盖关系与 ID→索引表，支持 O(1) 勾选字节增量计算
        let count = index.records.count
        index.recordIndexByID.reserveCapacity(count)
        index.parentRecordIndex = [Int](repeating: -1, count: count)
        index.childRecordIndices = Array(repeating: [], count: count)
        var ancestorStack: [Int] = []
        for i in 0..<count {
            let rec = index.records[i]
            index.recordIndexByID[rec.id] = i
            while let top = ancestorStack.last,
                  !PathGate.hasComponentPrefix(rec.path, prefix: index.records[top].path) {
                ancestorStack.removeLast()
            }
            if let parent = ancestorStack.last {
                index.parentRecordIndex[i] = parent
                index.childRecordIndices[parent].append(i)
            }
            ancestorStack.append(i)
        }
        var selectable = 0
        var lowCount = 0
        var lowBytes: UInt64 = 0
        for g in groups {
            for item in g.items {
                if item.risk != .skip { selectable += 1 }
                if item.isLowRiskBulkEligible {
                    lowCount += 1
                    lowBytes &+= item.bytes
                }
            }
        }
        index.selectableCount = selectable
        index.lowRiskCount = lowCount
        index.lowRiskBytes = lowBytes
        index.totalBytes = index.bytes(selectedIDs: nil)
        return Prepared(groups: groups, index: index)
    }

    func overlapsResources(_ changed: Set<String>) -> Bool {
        guard !changed.isEmpty else { return false }
        return identities.values.contains { identity in
            identity.paths.contains { target in
                changed.contains { ResourceMutationCoordinator.overlaps(target, $0) }
            }
        }
    }

    /// Off-main return validation; execution still performs its own live checks.
    /// Unreadable targets without a scan-time identity remain unknown, rather
    /// than causing repeated refreshes solely because metadata is unavailable.
    func hasUnchangedFilesystemTargets() -> Bool {
        for snapshot in fileSnapshots.values {
            guard !Task.isCancelled, UninstallFileBoundary.stillMatches(snapshot) else { return false }
        }
        for path in Set(paths.values.flatMap { $0 }) where fileSnapshots[path] == nil {
            guard !Task.isCancelled, !UninstallFileBoundary.isMissing(path) else { return false }
        }
        return true
    }

    /// Linear pass over the already ordered path tree; parents cover descendants.
    /// A sibling such as /a-foo must never interrupt the /a subtree.
    func bytes(selectedIDs: Set<String>?) -> UInt64 {
        var lastKept: String?
        var total: UInt64 = 0
        for record in records {
            if let selectedIDs, !selectedIDs.contains(record.id) { continue }
            if let parent = lastKept, PathGate.hasComponentPrefix(record.path, prefix: parent) {
                continue
            }
            total &+= record.bytes
            lastKept = record.path
        }
        return total
    }
}
