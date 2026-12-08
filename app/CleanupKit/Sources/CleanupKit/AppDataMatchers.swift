// AppDataMatchers — size, list children, dedupe helpers for inventory.

import Foundation

enum AppDataMatchers {
    private static let fm = FileManager.default

    static func normalize(_ path: String) -> String {
        AppDataLocations.normalize(path)
    }

    static func directorySize(
        at path: String,
        fileCap: Int = 300_000,
        isCancelled: @Sendable () -> Bool = { Task.isCancelled }
    ) -> UInt64 {
        guard !isCancelled() else { return 0 }
        let result = DiskUsageScanner.sumAllocatedBytes(
            root: URL(fileURLWithPath: path),
            budget: DiskScanBudget(maxEntries: fileCap, maxDepth: 96, maxSeconds: 10),
            isCancelled: isCancelled
        )
        return result.allocatedBytes
    }

    static func listImmediateChildren(of root: String) -> [String] {
        guard fm.fileExists(atPath: root),
              let names = try? fm.contentsOfDirectory(atPath: root)
        else { return [] }
        return names.filter { !$0.hasPrefix(".") }.map {
            (root as NSString).appendingPathComponent($0)
        }
    }

    static func makeItem(
        name: String,
        path: String,
        selected: Bool,
        minimumBytes: UInt64,
        appName: String?,
        parentPath: String?,
        displayTitle: String? = nil
    ) -> CleanableItem? {
        guard fm.fileExists(atPath: path) else { return nil }
        guard AppDataLocations.isUnderAllowedRoot(path) else { return nil }
        let size = directorySize(at: path)
        if size < minimumBytes { return nil }
        return CleanableItem(
            name: name,
            path: path,
            bytes: size,
            category: .largeAppData,
            isSelected: selected,
            appName: appName,
            displayTitle: displayTitle,
            parentPath: parentPath
        )
    }

    static func dedupe(_ items: [CleanableItem]) -> [CleanableItem] {
        var seen = Set<String>()
        var out: [CleanableItem] = []
        for item in items.sorted(by: { $0.bytes > $1.bytes }) {
            let key = normalize(item.path)
            // Prefer more specific child over parent when both present
            if seen.contains(where: { $0.hasPrefix(key + "/") }) {
                continue
            }
            if let parent = seen.first(where: { key.hasPrefix($0 + "/") }) {
                // child of already-listed path: keep both if different; only skip exact dups
                _ = parent
            }
            if seen.insert(key).inserted {
                out.append(item)
            }
        }
        return out.sorted { $0.bytes > $1.bytes }
    }
}
