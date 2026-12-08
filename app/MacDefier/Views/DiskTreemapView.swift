import CleanupKit
import SwiftUI

/// Cached once per navigation. Hovering and window resizing never re-sort the scanned filesystem.
struct DiskMapPresentation {
    static let empty = DiskMapPresentation(
        entries: [],
        entriesByID: [:],
        zeroCount: 0,
        denominatorBytes: 0,
        unaccountedBytes: 0
    )

    private static let maxVisualNestingDepth = 3

    private static let atomicPackageExtensions: Set<String> = [
        "app", "framework", "bundle", "plugin", "kext", "systemextension", "appex",
        "dsym", "xcodeproj", "xcworkspace", "playground", "photoslibrary", "tvlibrary",
        "musiclibrary", "key", "pages", "numbers", "rtfd", "savedstate", "qlgenerator",
        "mdimporter", "prefpane", "saver", "wdgt", "xpc"
    ]

    private static let atomicDirectoryNames: Set<String> = [
        ".git", "node_modules"
    ]

    let entries: [DiskMapEntry]
    let entriesByID: [String: DiskMapEntry]
    let zeroCount: Int
    let denominatorBytes: UInt64
    let unaccountedBytes: UInt64

    private init(
        entries: [DiskMapEntry],
        entriesByID: [String: DiskMapEntry],
        zeroCount: Int,
        denominatorBytes: UInt64,
        unaccountedBytes: UInt64
    ) {
        self.entries = entries
        self.entriesByID = entriesByID
        self.zeroCount = zeroCount
        self.denominatorBytes = denominatorBytes
        self.unaccountedBytes = unaccountedBytes
    }

    init(parent: DiskUsageNode, children: [DiskUsageNode], snapshot: DiskUsageSnapshot, unaccountedVolumeBytes: UInt64 = 0) {
        let positive = children.filter { $0.allocatedBytes > 0 }
        zeroCount = children.count - positive.count

        var lookup: [String: DiskMapEntry] = [:]
        var nextHueCounter = 0
        var built = Self.buildContainerEntries(
            containerID: parent.path,
            containerPath: parent.path,
            outerAllocatedBytes: parent.allocatedBytes,
            hasOmittedSmall: parent.hasOmittedSmallChildren,
            positiveCandidates: positive,
            snapshot: snapshot,
            unaccountedVolumeBytes: unaccountedVolumeBytes,
            depth: 0,
            inheritedHue: nil,
            assignDistinctChildHues: true,
            hueCounter: &nextHueCounter,
            parentContext: nil,
            lookup: &lookup
        )

        if unaccountedVolumeBytes > 0 {
            let sysEntry = DiskMapEntry(
                id: "__system_unaccounted__",
                node: nil,
                collapsedTargetNode: nil,
                containerPath: parent.path,
                displayTitle: nil,
                parentContext: nil,
                weight: Double(unaccountedVolumeBytes),
                groupedCount: 0,
                isMetadata: false,
                isSystemUnaccounted: true,
                usesSmallFilesTitle: false,
                isPartial: false,
                hueIndex: DiskMapPalette.neutralHueIndex,
                usesNeutralWrapperFrame: false,
                depth: 0,
                preview: [],
                childrenEntries: []
            )
            built.append(sysEntry)
            lookup[sysEntry.id] = sysEntry
        }

        entries = built
        entriesByID = lookup
        unaccountedBytes = unaccountedVolumeBytes
        denominatorBytes = parent.allocatedBytes &+ unaccountedVolumeBytes
    }

    static func isAtomicOverviewDirectory(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        if atomicDirectoryNames.contains(name) { return true }
        let ext = url.pathExtension.lowercased()
        return !ext.isEmpty && atomicPackageExtensions.contains(ext)
    }

    private struct CollapsedChain {
        let targetNode: DiskUsageNode?
        let displayTitle: String?
        let effectivePath: String
        let effectiveHasOmittedSmall: Bool
        let positiveChildren: [DiskUsageNode]
    }

    /// Collapses single-dominant-child wrapper chains (such as `/Users` -> `/Users/<you>`
    /// or `/private` -> `/private/var`) up to 2 hops while preserving minor sibling bytes.
    private static func resolveContainerChain(for outerNode: DiskUsageNode, snapshot: DiskUsageSnapshot) -> CollapsedChain {
        let initialChildren = snapshot.children(of: outerNode.path).filter { $0.allocatedBytes > 0 }
        guard !initialChildren.isEmpty, !isAtomicOverviewDirectory(outerNode.path) else {
            return CollapsedChain(
                targetNode: nil,
                displayTitle: nil,
                effectivePath: outerNode.path,
                effectiveHasOmittedSmall: outerNode.hasOmittedSmallChildren,
                positiveChildren: initialChildren
            )
        }

        var current = outerNode
        var currentChildren = initialChildren
        var chainNames = [outerNode.name]
        var carriedMinorSiblings: [DiskUsageNode] = []
        var collapsedTarget: DiskUsageNode?

        for _ in 0..<2 {
            guard let dominant = currentChildren.first,
                  dominant.isDirectory,
                  !dominant.isSymbolicLink,
                  !isAtomicOverviewDirectory(dominant.path),
                  current.allocatedBytes > 0,
                  Double(dominant.allocatedBytes) >= Double(current.allocatedBytes) * 0.95 else {
                break
            }
            let nextChildren = snapshot.children(of: dominant.path).filter { $0.allocatedBytes > 0 }
            guard !nextChildren.isEmpty else { break }

            carriedMinorSiblings.append(contentsOf: currentChildren.dropFirst())
            chainNames.append(dominant.name)
            current = dominant
            currentChildren = nextChildren
            collapsedTarget = dominant
        }

        guard let collapsedTarget else {
            return CollapsedChain(
                targetNode: nil,
                displayTitle: nil,
                effectivePath: outerNode.path,
                effectiveHasOmittedSmall: outerNode.hasOmittedSmallChildren,
                positiveChildren: initialChildren
            )
        }

        var merged = currentChildren + carriedMinorSiblings
        merged.sort {
            if $0.allocatedBytes != $1.allocatedBytes { return $0.allocatedBytes > $1.allocatedBytes }
            return $0.path < $1.path
        }
        return CollapsedChain(
            targetNode: collapsedTarget,
            displayTitle: chainNames.joined(separator: " / "),
            effectivePath: collapsedTarget.path,
            effectiveHasOmittedSmall: outerNode.hasOmittedSmallChildren || collapsedTarget.hasOmittedSmallChildren,
            positiveChildren: merged
        )
    }

    private static func buildContainerEntries(
        containerID: String,
        containerPath: String,
        outerAllocatedBytes: UInt64,
        hasOmittedSmall: Bool,
        positiveCandidates: [DiskUsageNode],
        snapshot: DiskUsageSnapshot,
        unaccountedVolumeBytes: UInt64,
        depth: Int,
        inheritedHue: Int?,
        assignDistinctChildHues: Bool,
        hueCounter: inout Int,
        parentContext: String?,
        lookup: inout [String: DiskMapEntry]
    ) -> [DiskMapEntry] {
        let total: Double = positiveCandidates.reduce(into: 0.0) { $0 += Double($1.allocatedBytes) }
        let basis = max(total, Double(outerAllocatedBytes)) + Double(unaccountedVolumeBytes)

        let maxVisible: Int
        let minFraction: Double
        switch depth {
        case 0:
            maxVisible = 56
            minFraction = 0.0022
        case 1:
            maxVisible = 32
            minFraction = 0.0045
        case 2:
            maxVisible = 20
            minFraction = 0.009
        default:
            maxVisible = 14
            minFraction = 0.016
        }

        let visible = positiveCandidates.prefix(maxVisible).prefix { Double($0.allocatedBytes) >= basis * minFraction }
        var result: [DiskMapEntry] = []
        result.reserveCapacity(visible.count + 2)

        for node in visible {
            let canNest = depth < maxVisualNestingDepth && node.isDirectory && !node.isSymbolicLink && !isAtomicOverviewDirectory(node.path)
            let isDominantRootWrapper = depth == 0 && basis > 0 && (Double(node.allocatedBytes) / basis >= 0.36)

            let hue: Int
            if let inheritedHue, !assignDistinctChildHues {
                hue = inheritedHue
            } else {
                hue = hueCounter % DiskMapPalette.chromaticHueCount
                hueCounter += 1
            }

            var collapsedTarget: DiskUsageNode?
            var customTitle: String?
            var nestedEntries: [DiskMapEntry] = []
            var preview: [DiskTreemapItem] = []

            if canNest {
                let chain = resolveContainerChain(for: node, snapshot: snapshot)
                collapsedTarget = chain.targetNode
                customTitle = chain.displayTitle
                let labelForChildren: String = {
                    let ownTitle = customTitle ?? node.name
                    if let parentContext { return "\(parentContext) › \(ownTitle)" }
                    return ownTitle
                }()
                if !chain.positiveChildren.isEmpty {
                    // Major root wrappers (like `Users / <you>` taking >36% of the disk) give each of their
                    // top territories (`Library`, `Desktop`, `Downloads`, `.cache`, `.ollama`) its own distinct hue
                    // so the screen never turns into a monotone single-color wall.
                    let diversifyChildren = isDominantRootWrapper || collapsedTarget != nil && depth == 0
                    nestedEntries = buildContainerEntries(
                        containerID: node.path,
                        containerPath: chain.effectivePath,
                        outerAllocatedBytes: node.allocatedBytes,
                        hasOmittedSmall: chain.effectiveHasOmittedSmall,
                        positiveCandidates: chain.positiveChildren,
                        snapshot: snapshot,
                        unaccountedVolumeBytes: 0,
                        depth: depth + 1,
                        inheritedHue: hue,
                        assignDistinctChildHues: diversifyChildren,
                        hueCounter: &hueCounter,
                        parentContext: labelForChildren,
                        lookup: &lookup
                    )
                }
            }

            if nestedEntries.isEmpty, node.isDirectory {
                let leafNested = snapshot.children(of: node.path).filter { $0.allocatedBytes > 0 }
                preview = leafNested.prefix(11).map { DiskTreemapItem(id: $0.path, weight: Double($0.allocatedBytes)) }
                let remainder: Double = leafNested.dropFirst(11).reduce(into: 0.0) { $0 += Double($1.allocatedBytes) }
                if remainder > 0 { preview.append(DiskTreemapItem(id: "__remainder__", weight: remainder)) }
            }

            let neutralFrame = depth == 0 && !nestedEntries.isEmpty && (isDominantRootWrapper || collapsedTarget != nil)
            let entry = DiskMapEntry(
                id: node.path,
                node: node,
                collapsedTargetNode: collapsedTarget,
                containerPath: containerPath,
                displayTitle: customTitle,
                parentContext: parentContext,
                weight: Double(node.allocatedBytes),
                groupedCount: 0,
                isMetadata: false,
                isSystemUnaccounted: false,
                usesSmallFilesTitle: false,
                isPartial: node.hasTruncatedWalk,
                hueIndex: hue,
                usesNeutralWrapperFrame: neutralFrame,
                depth: depth,
                preview: preview,
                childrenEntries: nestedEntries
            )
            result.append(entry)
            lookup[entry.id] = entry
        }

        let remaining = positiveCandidates.dropFirst(visible.count)
        let ownBytes = max(0, Double(outerAllocatedBytes) - total)
        let aggregateHue = assignDistinctChildHues ? DiskMapPalette.neutralHueIndex : (inheritedHue ?? DiskMapPalette.neutralHueIndex)
        let foldTinyMetadataIntoOther = depth > 0 && !remaining.isEmpty && ownBytes > 0 && ownBytes < basis * 0.005

        if !remaining.isEmpty {
            let remainingSum: Double = remaining.reduce(into: 0.0) { $0 += Double($1.allocatedBytes) }
            let otherID = depth == 0 ? "__other__" : "\(containerID)/#other"
            let otherEntry = DiskMapEntry(
                id: otherID,
                node: nil,
                collapsedTargetNode: nil,
                containerPath: containerPath,
                displayTitle: nil,
                parentContext: parentContext,
                weight: remainingSum + (foldTinyMetadataIntoOther ? ownBytes : 0),
                groupedCount: remaining.count,
                isMetadata: false,
                isSystemUnaccounted: false,
                usesSmallFilesTitle: false,
                isPartial: remaining.contains { $0.hasTruncatedWalk },
                hueIndex: aggregateHue,
                usesNeutralWrapperFrame: false,
                depth: depth,
                preview: [],
                childrenEntries: []
            )
            result.append(otherEntry)
            lookup[otherEntry.id] = otherEntry
        }

        if ownBytes > 0 && !foldTinyMetadataIntoOther && (depth == 0 || ownBytes >= basis * 0.004 || result.isEmpty) {
            let metaID = depth == 0 ? "__metadata__" : "\(containerID)/#metadata"
            let metaEntry = DiskMapEntry(
                id: metaID,
                node: nil,
                collapsedTargetNode: nil,
                containerPath: containerPath,
                displayTitle: nil,
                parentContext: parentContext,
                weight: ownBytes,
                groupedCount: 0,
                isMetadata: true,
                isSystemUnaccounted: false,
                usesSmallFilesTitle: hasOmittedSmall,
                isPartial: false,
                hueIndex: aggregateHue,
                usesNeutralWrapperFrame: false,
                depth: depth,
                preview: [],
                childrenEntries: []
            )
            result.append(metaEntry)
            lookup[metaEntry.id] = metaEntry
        }

        return result
    }
}

struct DiskMapEntry: Identifiable {
    let id: String
    let node: DiskUsageNode?
    let collapsedTargetNode: DiskUsageNode?
    let containerPath: String
    let displayTitle: String?
    let parentContext: String?
    let weight: Double
    let groupedCount: Int
    let isMetadata: Bool
    let isSystemUnaccounted: Bool
    let usesSmallFilesTitle: Bool
    let isPartial: Bool
    let hueIndex: Int
    let usesNeutralWrapperFrame: Bool
    let depth: Int
    let preview: [DiskTreemapItem]
    let childrenEntries: [DiskMapEntry]

    var effectiveNode: DiskUsageNode? { collapsedTargetNode ?? node }

    var title: String {
        if let displayTitle { return displayTitle }
        if let node { return node.name }
        if isSystemUnaccounted { return L10n.t("diskmap.unaccounted_space") }
        if isMetadata {
            return L10n.t(usesSmallFilesTitle ? "diskmap.small_files_aggregate" : "diskmap.metadata")
        }
        return L10n.t("diskmap.other", groupedCount)
    }

    var symbol: String {
        if isSystemUnaccounted { return "lock.doc" }
        if isMetadata { return usesSmallFilesTitle ? "doc.on.doc" : "internaldrive" }
        guard let target = effectiveNode else { return "square.grid.2x2" }
        if target.isSymbolicLink { return "link" }
        if target.isDirectory {
            if URL(fileURLWithPath: target.path).pathExtension.lowercased() == "app" {
                return "app.fill"
            }
            return "folder.fill"
        }
        return "doc.fill"
    }

    var sizeLabel: String { DiskMapFormat.size(weight, partial: isPartial) }
}

enum DiskMapFormat {
    static func size(_ bytes: Double, partial: Bool = false) -> String {
        let value = !bytes.isFinite || bytes >= Double(Int64.max) ? Int64.max : Int64(max(0, bytes))
        let size = ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
        return partial ? L10n.t("diskmap.read_size", size) : size
    }

    static func percent(_ bytes: Double, total: UInt64) -> String {
        guard total > 0 else { return "—" }
        let ratio = min(1, max(0, bytes / Double(total)))
        return ratio.formatted(.percent.precision(.fractionLength(ratio < 0.01 ? 1 : 0)))
    }
}

enum DiskMapPalette {
    static let chromaticHueCount = 9
    static let neutralHueIndex = 9

    private struct HueFamily {
        let outerContainer: (Double, Double, Double)
        let innerContainer: (Double, Double, Double)
        let leafBase: (Double, Double, Double)
    }

    // Balanced multi-hue editorial palette (Teal, Sage, Ochre-Sand, Dusty Plum,
    // Twilight Indigo, Cypress, Clay, Fjord, Pewter). Avoids monotone blue walls
    // and avoids red/yellow alarmist scareware while keeping >= 4.7:1 white text contrast.
    private static let families: [HueFamily] = [
        // 0: Nordic Teal
        HueFamily(outerContainer: (0.14, 0.28, 0.31), innerContainer: (0.17, 0.34, 0.37), leafBase: (0.20, 0.43, 0.47)),
        // 1: Botanical Sage
        HueFamily(outerContainer: (0.19, 0.29, 0.24), innerContainer: (0.23, 0.35, 0.29), leafBase: (0.28, 0.43, 0.36)),
        // 2: Warm Sand-Bronze
        HueFamily(outerContainer: (0.31, 0.25, 0.18), innerContainer: (0.37, 0.30, 0.22), leafBase: (0.47, 0.38, 0.28)),
        // 3: Dusty Mineral Plum
        HueFamily(outerContainer: (0.27, 0.20, 0.29), innerContainer: (0.33, 0.25, 0.35), leafBase: (0.41, 0.31, 0.44)),
        // 4: Twilight Indigo-Slate
        HueFamily(outerContainer: (0.20, 0.23, 0.34), innerContainer: (0.24, 0.28, 0.41), leafBase: (0.30, 0.35, 0.50)),
        // 5: Cypress Olive
        HueFamily(outerContainer: (0.22, 0.28, 0.19), innerContainer: (0.27, 0.34, 0.24), leafBase: (0.34, 0.42, 0.30)),
        // 6: Warm Terracotta-Taupe
        HueFamily(outerContainer: (0.31, 0.22, 0.20), innerContainer: (0.37, 0.27, 0.25), leafBase: (0.46, 0.34, 0.31)),
        // 7: Fjord Steel
        HueFamily(outerContainer: (0.16, 0.25, 0.32), innerContainer: (0.20, 0.31, 0.39), leafBase: (0.25, 0.39, 0.48)),
        // 8: Architectural Pewter
        HueFamily(outerContainer: (0.21, 0.25, 0.29), innerContainer: (0.25, 0.30, 0.35), leafBase: (0.31, 0.37, 0.43)),
        // 9: Neutral Graphite (aggregates & unaccounted system space)
        HueFamily(outerContainer: (0.19, 0.21, 0.24), innerContainer: (0.23, 0.25, 0.29), leafBase: (0.29, 0.32, 0.37))
    ]

    private static let neutralWrapperRGB = (0.17, 0.19, 0.22)

    private static func stableHash(_ id: String) -> UInt64 {
        id.utf8.reduce(UInt64(5381)) { ($0 &* 33) &+ UInt64($1) }
    }

    static func color(for id: String) -> Color {
        let hash = stableHash(id)
        let rgb = families[Int(hash % UInt64(chromaticHueCount))].leafBase
        return Color(red: rgb.0, green: rgb.1, blue: rgb.2)
    }

    static func containerFill(for entry: DiskMapEntry) -> Color {
        if entry.usesNeutralWrapperFrame {
            return Color(red: neutralWrapperRGB.0, green: neutralWrapperRGB.1, blue: neutralWrapperRGB.2)
        }
        let family = families[min(max(0, entry.hueIndex), families.count - 1)]
        let rgb = entry.depth == 0 ? family.outerContainer : family.innerContainer
        return Color(red: rgb.0, green: rgb.1, blue: rgb.2)
    }

    static func leafFill(for entry: DiskMapEntry) -> Color {
        if entry.isSystemUnaccounted {
            return Color(red: 0.28, green: 0.31, blue: 0.36)
        }
        if entry.node == nil {
            let family = families[min(max(0, entry.hueIndex), families.count - 1)]
            let base = family.leafBase
            return Color(red: base.0 * 0.86, green: base.1 * 0.86, blue: base.2 * 0.88)
        }
        let family = families[min(max(0, entry.hueIndex), families.count - 1)]
        let hash = stableHash(entry.id)
        let step = Double(Int(hash % 5) - 2) * 0.026
        let r = min(0.72, max(0.11, family.leafBase.0 + step))
        let g = min(0.72, max(0.12, family.leafBase.1 + step))
        let b = min(0.76, max(0.14, family.leafBase.2 + step))
        return Color(red: r, green: g, blue: b)
    }
}

/// Flat precomputed treemap layout cache. Recomputed only when entries or viewport size changes,
/// never on mouse hover or selection changes.
private struct TreemapGeometryCache {
    struct PlacedTile {
        let entry: DiskMapEntry
        let rect: CGRect
        let headerRect: CGRect?
        let radius: CGFloat
        let isGroup: Bool
        let previewRects: [CGRect]
    }

    let signature: Int
    let size: CGSize
    /// Paint order: parent containers before nested children.
    let tiles: [PlacedTile]
    /// Hit-test order: deepest leaves/headers first.
    let hitOrder: [PlacedTile]
    let tileByID: [String: PlacedTile]

    static let empty = TreemapGeometryCache(signature: 0, size: .zero, tiles: [], hitOrder: [], tileByID: [:])

    static func computeSignature(entries: [DiskMapEntry], parentBytes: UInt64) -> Int {
        var hasher = Hasher()
        hasher.combine(parentBytes)
        func combineLevel(_ list: [DiskMapEntry]) {
            hasher.combine(list.count)
            for e in list {
                hasher.combine(e.id)
                hasher.combine(e.weight.bitPattern)
                hasher.combine(e.title)
                hasher.combine(e.sizeLabel)
                hasher.combine(e.isPartial)
                hasher.combine(e.hueIndex)
                hasher.combine(e.usesNeutralWrapperFrame)
                hasher.combine(e.preview.count)
                if !e.childrenEntries.isEmpty {
                    combineLevel(e.childrenEntries)
                }
            }
        }
        combineLevel(entries)
        return hasher.finalize()
    }

    static func build(
        entries: [DiskMapEntry],
        parentBytes: UInt64,
        size: CGSize,
        precomputedSignature: Int? = nil
    ) -> TreemapGeometryCache {
        guard size.width > 1, size.height > 1, !entries.isEmpty else {
            return .empty
        }
        let sig = precomputedSignature ?? computeSignature(entries: entries, parentBytes: parentBytes)
        var placed: [PlacedTile] = []
        placed.reserveCapacity(entries.count * 3)

        func layoutLevel(_ items: [DiskMapEntry], in rect: CGRect) {
            guard rect.width > 1, rect.height > 1, !items.isEmpty else { return }
            let rawTiles = DiskTreemapLayout.layout(
                items.map { DiskTreemapItem(id: $0.id, weight: $0.weight) },
                in: rect
            )
            var byID: [String: DiskMapEntry] = [:]
            byID.reserveCapacity(items.count)
            for item in items { byID[item.id] = item }

            for raw in rawTiles {
                guard let entry = byID[raw.id] else { continue }
                let gap: CGFloat = entry.depth == 0 ? 3.0 : (entry.depth == 1 ? 2.4 : 2.0)
                let usableW = max(0, raw.frame.width - gap)
                let usableH = max(0, raw.frame.height - gap)
                guard usableW > 0.5, usableH > 0.5 else { continue }
                let tileRect = CGRect(
                    x: raw.frame.midX - usableW / 2,
                    y: raw.frame.midY - usableH / 2,
                    width: usableW,
                    height: usableH
                )
                let canSubdivide: Bool = {
                    guard !entry.childrenEntries.isEmpty else { return false }
                    switch entry.depth {
                    case 0: return usableW >= 116 && usableH >= 80
                    case 1: return usableW >= 138 && usableH >= 90
                    case 2: return usableW >= 164 && usableH >= 102
                    default: return false
                    }
                }()

                if canSubdivide {
                    let headerH: CGFloat = entry.depth == 0 ? 23 : (entry.depth == 1 ? 19.5 : 18)
                    let pad: CGFloat = entry.depth == 0 ? 3.5 : (entry.depth == 1 ? 2.5 : 2.0)
                    let radius: CGFloat = entry.depth == 0 ? 8 : (entry.depth == 1 ? 6 : 5)
                    let headerRect = CGRect(x: tileRect.minX, y: tileRect.minY, width: usableW, height: headerH)
                    placed.append(PlacedTile(
                        entry: entry,
                        rect: tileRect,
                        headerRect: headerRect,
                        radius: radius,
                        isGroup: true,
                        previewRects: []
                    ))
                    let childRect = CGRect(
                        x: tileRect.minX + pad,
                        y: tileRect.minY + headerH,
                        width: max(0, usableW - pad * 2),
                        height: max(0, usableH - headerH - pad)
                    )
                    if childRect.width > 4, childRect.height > 4 {
                        layoutLevel(entry.childrenEntries, in: childRect)
                    }
                } else {
                    let radius: CGFloat = entry.depth == 0 ? 7 : 4.5
                    var previewRects: [CGRect] = []
                    if usableW >= 102 && usableH > 136 && entry.preview.count > 1 {
                        let pBounds = CGRect(
                            x: tileRect.minX + 8,
                            y: tileRect.minY + 58,
                            width: max(0, usableW - 16),
                            height: max(0, usableH - 66)
                        )
                        if pBounds.width > 4, pBounds.height > 4 {
                            previewRects = DiskTreemapLayout.layout(entry.preview, in: pBounds)
                                .map { $0.frame.insetBy(dx: 1, dy: 1) }
                                .filter { $0.width > 0.5 && $0.height > 0.5 }
                        }
                    }
                    placed.append(PlacedTile(
                        entry: entry,
                        rect: tileRect,
                        headerRect: nil,
                        radius: radius,
                        isGroup: false,
                        previewRects: previewRects
                    ))
                }
            }
        }

        layoutLevel(entries, in: CGRect(origin: .zero, size: size))
        var byID: [String: PlacedTile] = [:]
        byID.reserveCapacity(placed.count)
        for t in placed { byID[t.entry.id] = t }
        return TreemapGeometryCache(
            signature: sig,
            size: size,
            tiles: placed,
            hitOrder: placed.reversed(),
            tileByID: byID
        )
    }

    func hitTest(at point: CGPoint) -> PlacedTile? {
        for tile in hitOrder {
            if tile.isGroup {
                if let header = tile.headerRect, header.contains(point) {
                    return tile
                }
            } else if tile.rect.contains(point) {
                return tile
            }
        }
        // Fallback: clicking padding inside a group container selects the group itself
        for tile in hitOrder where tile.isGroup && tile.rect.contains(point) {
            return tile
        }
        return nil
    }
}

/// Non-observable box holding the latest computed treemap layout so viewport/entry changes
/// build the layout once without redundant double-builds or SwiftUI state-mutation warnings.
private final class TreemapCacheBox {
    var cache: TreemapGeometryCache = .empty
}

struct DiskTreemapView: View {
    let entries: [DiskMapEntry]
    let parentBytes: UInt64
    let selectedID: String?
    let hoveredID: String?
    let activate: (DiskMapEntry) -> Void
    let hover: (String, Bool) -> Void
    let reveal: (DiskUsageNode) -> Void
    var quickLook: ((DiskUsageNode) -> Void)? = nil
    var openDirectNode: ((DiskUsageNode) -> Void)? = nil
    @Environment(\.colorSchemeContrast) private var contrast
    @AppStorage(AppLanguage.storageKey) private var appLanguageRaw = AppLanguage.systemPreferred.rawValue

    @State private var cacheBox = TreemapCacheBox()
    @State private var lastHoveredID: String?
    @State private var contextMenuTargetID: String?

    var body: some View {
        let sig = TreemapGeometryCache.computeSignature(entries: entries, parentBytes: parentBytes)
        return GeometryReader { proxy in
            let viewport = proxy.size
            let activeCache = resolvedCache(for: viewport, signature: sig)
            ZStack(alignment: .topLeading) {
                // Static geometry Canvas: redrawn ONLY when layout/contrast/language changes, NOT on hover!
                TreemapBaseCanvas(
                    signature: sig,
                    viewport: viewport,
                    tiles: activeCache.tiles,
                    parentBytes: parentBytes,
                    highContrast: contrast == .increased,
                    languageRaw: appLanguageRaw
                )
                .equatable()
                .allowsHitTesting(false)

                // Ultra-lightweight highlight overlay: draws at most 2 stroked rects on hover/selection.
                Canvas { context, _ in
                    var highlightIDs: [String] = []
                    if let selectedID { highlightIDs.append(selectedID) }
                    if let hoveredID, hoveredID != selectedID { highlightIDs.append(hoveredID) }
                    for id in highlightIDs {
                        guard let tile = activeCache.tileByID[id] else { continue }
                        let tileClip = Path(roundedRect: tile.rect, cornerRadius: tile.radius)
                        if tile.isGroup, let header = tile.headerRect {
                            var headerCtx = context
                            headerCtx.clip(to: tileClip)
                            headerCtx.fill(Path(header), with: .color(.white.opacity(0.12)))
                        }
                        let borderPath = Path(roundedRect: tile.rect.insetBy(dx: 1, dy: 1), cornerRadius: max(1, tile.radius - 0.5))
                        context.stroke(borderPath, with: .color(.white), lineWidth: 2.0)
                    }
                }
                .allowsHitTesting(false)

                TreemapRightClickCapture { pt in
                    let hitID = cacheBox.cache.hitTest(at: pt)?.entry.id
                    contextMenuTargetID = hitID
                    if hitID != lastHoveredID {
                        if let old = lastHoveredID { hover(old, false) }
                        lastHoveredID = hitID
                        if let hitID { hover(hitID, true) }
                    }
                }
                .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case .active(let pt):
                    let nextID = activeCache.hitTest(at: pt)?.entry.id
                    if nextID != lastHoveredID {
                        if let old = lastHoveredID { hover(old, false) }
                        lastHoveredID = nextID
                        if let nextID { hover(nextID, true) }
                    }
                case .ended:
                    if let old = lastHoveredID {
                        hover(old, false)
                        lastHoveredID = nil
                    }
                }
            }
            .onTapGesture(coordinateSpace: .local) { pt in
                if let hit = activeCache.hitTest(at: pt) {
                    activate(hit.entry)
                }
            }
            .contextMenu {
                if let id = contextMenuTargetID ?? hoveredID ?? selectedID, let tile = activeCache.tileByID[id] {
                    entryContextMenu(tile.entry)
                }
            }
            .help((hoveredID.flatMap { activeCache.tileByID[$0]?.entry }).map { tooltipText(for: $0) } ?? "")
            .onChange(of: hoveredID) { _, newValue in
                if newValue == nil {
                    lastHoveredID = nil
                }
            }
            .onChange(of: sig) { _, _ in
                lastHoveredID = nil
                contextMenuTargetID = nil
            }
            .accessibilityElement(children: .contain)
            .accessibilityChildren {
                ForEach(activeCache.tiles.prefix(64), id: \.entry.id) { tile in
                    Button(tile.entry.title) {
                        activate(tile.entry)
                    }
                    .accessibilityLabel("\(tile.entry.title), \(tile.entry.sizeLabel), \(DiskMapFormat.percent(tile.entry.weight, total: parentBytes))")
                }
            }
        }
        .accessibilityIdentifier("diskmap.treemap")
    }

    private func resolvedCache(for size: CGSize, signature: Int) -> TreemapGeometryCache {
        if cacheBox.cache.signature == signature && cacheBox.cache.size == size {
            return cacheBox.cache
        }
        let built = TreemapGeometryCache.build(
            entries: entries,
            parentBytes: parentBytes,
            size: size,
            precomputedSignature: signature
        )
        cacheBox.cache = built
        return built
    }

    private func tooltipText(for entry: DiskMapEntry) -> String {
        if entry.isPartial {
            if let path = entry.effectiveNode?.path {
                return "\(entry.title)\n\(path)"
            }
            return entry.title
        }
        var lines = [entry.title]
        if let path = entry.effectiveNode?.path, path != entry.title {
            lines.append(path)
        }
        lines.append("\(entry.sizeLabel) · \(DiskMapFormat.percent(entry.weight, total: parentBytes))")
        return lines.joined(separator: "\n")
    }

    @ViewBuilder
    private func entryContextMenu(_ entry: DiskMapEntry) -> some View {
        if let target = entry.effectiveNode {
            if target.isDirectory {
                Button(L10n.t("diskmap.open_folder", target.name)) { activate(entry) }
                if let outer = entry.node, entry.collapsedTargetNode != nil, outer.path != target.path, let openDirectNode {
                    Button(L10n.t("diskmap.open_parent_folder", outer.name)) { openDirectNode(outer) }
                }
            }
            if let quickLook, !target.isDirectory {
                Button(L10n.t("context.quick_look")) {
                    if FileManager.default.fileExists(atPath: target.path) {
                        quickLook(target)
                    }
                }
            }
            Button(L10n.t("diskmap.reveal")) { reveal(target) }
            Divider()
            Button(L10n.t("common.copy_path")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(target.path, forType: .string)
            }
        } else if entry.isMetadata || entry.isSystemUnaccounted {
            Button(L10n.t("diskmap.about")) { activate(entry) }
        } else {
            Button(L10n.t("diskmap.list_mode")) { activate(entry) }
        }
    }
}

/// Captures right-click / Ctrl-click coordinates in treemap top-left space BEFORE SwiftUI builds
/// `.contextMenu`, ensuring context menus always target the exact tile under the pointer.
private struct TreemapRightClickCapture: NSViewRepresentable {
    var onContextClick: (CGPoint) -> Void

    func makeNSView(context: Context) -> CaptureView {
        let view = CaptureView()
        view.onContextClick = onContextClick
        return view
    }

    func updateNSView(_ nsView: CaptureView, context: Context) {
        nsView.onContextClick = onContextClick
    }

    static func dismantleNSView(_ nsView: CaptureView, coordinator: ()) {
        nsView.removeMonitor()
    }

    final class CaptureView: NSView {
        var onContextClick: ((CGPoint) -> Void)?
        private var monitor: Any?

        override var isFlipped: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                installMonitorIfNeeded()
            } else {
                removeMonitor()
            }
        }

        deinit {
            removeMonitor()
        }

        private func installMonitorIfNeeded() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
                guard let self, let win = self.window, event.window === win else { return event }
                let isContextClick = event.type == .rightMouseDown
                    || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
                guard isContextClick else { return event }
                let local = self.convert(event.locationInWindow, from: nil)
                if self.bounds.contains(local) {
                    self.onContextClick?(local)
                }
                return event
            }
        }

        func removeMonitor() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}

/// Equatable static base layer so hovering/selecting tiles never triggers a full Canvas repaint.
private struct TreemapBaseCanvas: View, Equatable {
    let signature: Int
    let viewport: CGSize
    let tiles: [TreemapGeometryCache.PlacedTile]
    let parentBytes: UInt64
    let highContrast: Bool
    let languageRaw: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.signature == rhs.signature
            && lhs.viewport == rhs.viewport
            && lhs.parentBytes == rhs.parentBytes
            && lhs.highContrast == rhs.highContrast
            && lhs.languageRaw == rhs.languageRaw
    }

    var body: some View {
        Canvas(opaque: false, rendersAsynchronously: false) { context, _ in
            for tile in tiles {
                let entry = tile.entry
                let rect = tile.rect
                let rounded = Path(roundedRect: rect, cornerRadius: tile.radius)

                if tile.isGroup {
                    context.fill(rounded, with: .color(DiskMapPalette.containerFill(for: entry)))
                    drawGroupHeader(in: context, tile: tile)
                    let borderOpacity = highContrast ? 0.8 : (entry.depth == 0 ? 0.20 : 0.14)
                    context.stroke(
                        Path(roundedRect: rect.insetBy(dx: 0.45, dy: 0.45), cornerRadius: tile.radius),
                        with: .color(.white.opacity(borderOpacity)),
                        lineWidth: 0.9
                    )
                } else {
                    context.fill(rounded, with: .color(DiskMapPalette.leafFill(for: entry)))
                    drawLeafContents(in: context, tile: tile)
                    let borderOpacity = highContrast ? 0.8 : 0.13
                    context.stroke(
                        Path(roundedRect: rect.insetBy(dx: 0.375, dy: 0.375), cornerRadius: tile.radius),
                        with: .color(.white.opacity(borderOpacity)),
                        lineWidth: 0.75
                    )
                }
            }
        }
    }

    private func drawGroupHeader(in context: GraphicsContext, tile: TreemapGeometryCache.PlacedTile) {
        guard let header = tile.headerRect else { return }
        let entry = tile.entry
        var clipped = context
        clipped.clip(to: Path(header))

        let padX: CGFloat = entry.depth == 0 ? 7.5 : 5.5
        let iconSize: CGFloat = entry.depth == 0 ? 10 : 9
        let midY = header.midY

        var sym = clipped.resolve(Image(systemName: entry.symbol))
        sym.shading = .color(.white.opacity(0.84))
        clipped.draw(sym, in: CGRect(x: header.minX + padX, y: midY - iconSize / 2, width: iconSize * 1.15, height: iconSize))

        var rightCursor = header.maxX - padX
        var chev = clipped.resolve(Image(systemName: "chevron.right"))
        chev.shading = .color(.white.opacity(0.68))
        let chevW: CGFloat = 6.5
        let chevH: CGFloat = 8.5
        clipped.draw(chev, in: CGRect(x: rightCursor - chevW, y: midY - chevH / 2, width: chevW, height: chevH))
        rightCursor -= (chevW + 5)

        if header.width >= 136 {
            let metric: String = (entry.depth == 0 && !entry.isPartial && header.width >= 220)
                ? "\(entry.sizeLabel) · \(DiskMapFormat.percent(entry.weight, total: parentBytes))"
                : entry.sizeLabel
            let resolvedMetric = clipped.resolve(
                Text(metric)
                    .font(.system(size: entry.depth == 0 ? 10.5 : 9.5, weight: .medium).monospacedDigit())
                    .foregroundColor(.white.opacity(0.86))
            )
            let maxMetricW = max(0, rightCursor - (header.minX + padX + iconSize + 40))
            let metricSize = resolvedMetric.measure(in: CGSize(width: maxMetricW, height: header.height))
            let drawnMetricW = min(maxMetricW, metricSize.width)
            if drawnMetricW > 4 {
                let metricX = rightCursor - drawnMetricW
                var metricClip = clipped
                metricClip.clip(to: Path(CGRect(x: metricX, y: header.minY, width: drawnMetricW, height: header.height)))
                metricClip.draw(resolvedMetric, at: CGPoint(x: metricX, y: midY), anchor: .leading)
                rightCursor = metricX - 6
            }
        }

        let titleX = header.minX + padX + iconSize * 1.15 + 4.5
        let titleMaxW = max(0, rightCursor - titleX)
        if titleMaxW > 8 {
            var titleClip = clipped
            titleClip.clip(to: Path(CGRect(x: titleX, y: header.minY, width: titleMaxW, height: header.height)))
            let resolvedTitle = titleClip.resolve(
                Text(entry.title)
                    .font(.system(size: entry.depth == 0 ? 11.5 : 10.5, weight: .semibold))
                    .foregroundColor(.white)
            )
            titleClip.draw(resolvedTitle, at: CGPoint(x: titleX, y: midY), anchor: .leading)
        }
    }

    private func drawLeafContents(in context: GraphicsContext, tile: TreemapGeometryCache.PlacedTile) {
        let entry = tile.entry
        let rect = tile.rect
        let w = rect.width
        let h = rect.height
        let large = w >= 102 && h >= 70
        let medium = w >= 52 && h >= 34
        let compact = w >= 32 && h >= 18

        guard medium || compact else { return }

        var clipped = context
        clipped.clip(to: Path(roundedRect: rect, cornerRadius: tile.radius))

        if !tile.previewRects.isEmpty {
            for (index, pRect) in tile.previewRects.enumerated() {
                let p = Path(roundedRect: pRect, cornerRadius: 3)
                clipped.fill(p, with: .color(.white.opacity(index.isMultiple(of: 2) ? 0.12 : 0.20)))
                clipped.stroke(p, with: .color(.white.opacity(0.22)), lineWidth: 0.5)
            }
        }

        if medium {
            let pad: CGFloat = large ? 8.5 : 4.5
            let innerW = max(0, w - pad * 2)
            var cursorY = rect.minY + pad
            var titleX = rect.minX + pad
            var titleMaxW = innerW

            if large {
                var sym = clipped.resolve(Image(systemName: entry.symbol))
                sym.shading = .color(.white)
                clipped.draw(sym, in: CGRect(x: titleX, y: cursorY + 1.5, width: 12, height: 11))
                titleX += 16
                titleMaxW = max(0, titleMaxW - 16)
                if entry.effectiveNode?.isDirectory == true {
                    var chev = clipped.resolve(Image(systemName: "chevron.right"))
                    chev.shading = .color(.white.opacity(0.8))
                    clipped.draw(chev, in: CGRect(x: rect.maxX - pad - 6.5, y: cursorY + 2, width: 6.5, height: 9))
                    titleMaxW = max(0, titleMaxW - 10)
                }
            }

            let titleText = clipped.resolve(
                Text(entry.title)
                    .font(.system(size: large ? 12 : 10.5, weight: large ? .semibold : .medium))
                    .foregroundColor(.white)
            )
            let titleLineH: CGFloat = large ? 15 : 13
            var titleClip = clipped
            titleClip.clip(to: Path(CGRect(x: titleX, y: cursorY, width: titleMaxW, height: titleLineH)))
            titleClip.draw(titleText, in: CGRect(x: titleX, y: cursorY, width: titleMaxW, height: titleLineH))
            cursorY += titleLineH + (large ? 3.5 : 1.5)

            let sizeText = clipped.resolve(
                Text(entry.sizeLabel)
                    .font(.system(size: large ? 11 : 9.5).monospacedDigit())
                    .foregroundColor(.white.opacity(0.90))
            )
            let sizeLineH: CGFloat = large ? 14 : 12
            clipped.draw(sizeText, in: CGRect(x: rect.minX + pad, y: cursorY, width: innerW, height: sizeLineH))

            if large && h > 104 && tile.previewRects.isEmpty && !entry.isPartial && entry.depth == 0 {
                let pctText = clipped.resolve(
                    Text(DiskMapFormat.percent(entry.weight, total: parentBytes))
                        .font(.title3.weight(.semibold).monospacedDigit())
                        .foregroundColor(.white)
                )
                clipped.draw(pctText, at: CGPoint(x: rect.minX + pad, y: rect.maxY - pad), anchor: .bottomLeading)
            }
        } else if compact {
            let titleText = clipped.resolve(
                Text(entry.title)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundColor(.white.opacity(0.94))
            )
            clipped.draw(titleText, in: CGRect(x: rect.minX + 3.5, y: rect.minY + 2, width: max(0, w - 7), height: max(0, h - 4)))
        }
    }
}
