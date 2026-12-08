// APFSVolumeIndex — In-process APFS incremental disk index backed by SQLite3 WAL + FSEvents.
// Zero background daemon: runs strictly in-process while MacDefier is open, persists
// LZFSE-compressed snapshots + FSEvents cursor in SQLite3 WAL, and replays kernel
// fseventsd history on relaunch to rescan only dirty directories.

import Compression
import CoreServices
import Darwin
import Foundation
import SQLite3

public final class APFSVolumeIndex: @unchecked Sendable {
    public static let shared = APFSVolumeIndex()

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let codecMagic: UInt32 = 0x4D44_5632 // "MDV2"
    private static let maxWatchedRoots = 4
    private static let maxIncrementalDirtyDirs = 256
    private static let historyCatchupTimeoutSeconds: TimeInterval = 0.5
    private static let appBundleCacheTTLSeconds: TimeInterval = 7 * 86_400
    private static let maxSnapshotRawBytes = 256 * 1024 * 1024

    private static let syntheticSkippedPaths: Set<String> = [
        "/.vol", "/.nofollow", "/.resolve", "/dev", "/Network", "/net", "/home"
    ]

    // MARK: - Watched Root State

    private final class WatchEntry {
        let rootPath: String
        let optionsKey: String
        let volumeUUID: String
        var snapshot: DiskUsageSnapshot
        var lastEventID: FSEventStreamEventId
        var stream: FSEventStreamRef?
        var shallowDirty: Set<String> = []
        var recursiveDirty: Set<String> = []
        var mustRescanRoot = false
        var historyDone = false
        var historySemaphore: DispatchSemaphore?

        init(
            rootPath: String,
            optionsKey: String,
            volumeUUID: String,
            snapshot: DiskUsageSnapshot,
            lastEventID: FSEventStreamEventId
        ) {
            self.rootPath = rootPath
            self.optionsKey = optionsKey
            self.volumeUUID = volumeUUID
            self.snapshot = snapshot
            self.lastEventID = lastEventID
        }
    }

    private final class CallbackBox {
        weak var index: APFSVolumeIndex?
        let watchKey: String
        init(index: APFSVolumeIndex, watchKey: String) {
            self.index = index
            self.watchKey = watchKey
        }
    }

    private struct CachedAppBundle {
        let version: String
        let fingerprint: String
        let bytes: UInt64
        let updatedAt: TimeInterval
    }

    // MARK: - Properties

    private let databaseURL: URL?
    private let fsEventsQueue = DispatchQueue(label: "com.macdefier.cleanupkit.fsevents", qos: .utility)
    private let dbQueue = DispatchQueue(label: "com.macdefier.cleanupkit.apfs-index-db", qos: .utility)

    /// Guards `watches`, `watchOrder`, `appBundleCache`, `appBundleCacheGeneration`, and `WatchEntry` dirty sets.
    /// Never held across FSEventStream C-API calls.
    private let stateLock = NSLock()
    /// Serializes FSEventStream C-API lifecycle operations (`FlushSync` vs `Stop`/`Invalidate`/`Release`).
    /// NEVER acquired on `fsEventsQueue` (so `FSEventStreamFlushSync` cannot deadlock).
    private let streamLifecycleLock = NSLock()

    private var watches: [String: WatchEntry] = [:]
    private var watchOrder: [String] = []
    private var appBundleCache: [String: CachedAppBundle] = [:]
    private var appBundleCacheLoaded = false
    private var appBundleCacheGeneration: UInt64 = 0

    private var db: OpaquePointer?

    public init(databaseURL: URL? = APFSVolumeIndex.defaultDatabaseURL()) {
        self.databaseURL = databaseURL
    }

    deinit {
        stopAllWatches()
        if let handle = db {
            sqlite3_close_v2(handle)
            db = nil
        }
    }

    public static func defaultDatabaseURL() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Caches")
        return caches
            .appendingPathComponent("MacDefier", isDirectory: true)
            .appendingPathComponent("apfs-volume-index-v1.sqlite")
    }

    // MARK: - Public Disk Scan API

    public func scanInteractive(
        root: URL,
        options: DiskInteractiveScanOptions = .init(),
        seedSubtrees: [DiskUsageSnapshot] = [],
        forceFullRescan: Bool = false,
        onProgress: @escaping @Sendable (DiskUsageProgress) -> Void = { _ in },
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) -> DiskUsageSnapshot {
        let started = ContinuousClock.now
        let rootPath = PathGate.standardizeOnly(root.path)
        let optKey = Self.optionsKey(options)
        let wKey = Self.watchKey(rootPath: rootPath, optionsKey: optKey)

        if !forceFullRescan, let currentUUID = Self.volumeIdentifier(for: rootPath) {
            if let entry = resolveWatchEntry(
                watchKey: wKey,
                rootPath: rootPath,
                optionsKey: optKey,
                currentUUID: currentUUID
            ) {
                if let patched = attemptIncrementalRefresh(
                    entry: entry,
                    options: options,
                    started: started,
                    onProgress: onProgress,
                    isCancelled: isCancelled
                ) {
                    return patched
                }
            }
        }

        // Cold / forced full scan: capture FSEvent cursor BEFORE walking so concurrent mutations are never lost.
        let baselineEventID = FSEventsGetCurrentEventId()
        let fresh = DiskUsageScanner.scanInteractive(
            root: root,
            options: options,
            seedSubtrees: seedSubtrees,
            onProgress: onProgress,
            isCancelled: isCancelled
        )

        if !isCancelled(),
           fresh.root?.hasTruncatedWalk == false,
           let volumeUUID = Self.volumeIdentifier(for: rootPath) {
            installFreshWatch(
                watchKey: wKey,
                rootPath: rootPath,
                optionsKey: optKey,
                volumeUUID: volumeUUID,
                snapshot: fresh,
                baselineEventID: baselineEventID
            )
            persistSnapshotAsync(
                rootPath: rootPath,
                optionsKey: optKey,
                volumeUUID: volumeUUID,
                lastEventID: baselineEventID,
                snapshot: fresh
            )
        }

        return fresh
    }

    /// Synchronously marks mutated paths dirty (e.g. immediately after Cleanup / Trash / Uninstall)
    /// so the very next incremental scan reflects the change with zero FSEvents delivery lag.
    public func markDirty(paths: [String]) {
        guard !paths.isEmpty else { return }
        // Perform path normalization and lstat OUTSIDE stateLock to avoid blocking FSEvents callbacks on I/O.
        let inspected: [(path: String, isDir: Bool)] = paths.map { raw in
            let norm = PathGate.normalize(raw)
            var st = stat()
            let isDir = lstat(norm, &st) == 0 && (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR)
            return (norm, isDir)
        }

        stateLock.lock()
        for entry in watches.values {
            let prefix = entry.rootPath == "/" ? "/" : entry.rootPath + "/"
            for item in inspected {
                let p = item.path
                if p == entry.rootPath {
                    entry.shallowDirty.insert(entry.rootPath)
                } else if entry.rootPath == "/" || p.hasPrefix(prefix) {
                    let parent = PathGate.standardizeOnly((p as NSString).deletingLastPathComponent)
                    if parent == entry.rootPath || entry.rootPath == "/" || parent.hasPrefix(prefix) {
                        entry.shallowDirty.insert(parent)
                    } else {
                        entry.shallowDirty.insert(entry.rootPath)
                    }
                    let wasTrackedDir = entry.snapshot.nodes[p]?.isDirectory == true
                    if item.isDir || wasTrackedDir {
                        entry.recursiveDirty.insert(p)
                    }
                } else if p == "/" || entry.rootPath.hasPrefix(p + "/") {
                    entry.mustRescanRoot = true
                }
            }
        }

        // Invalidate in-memory app bundle cache AND bump generation so an in-flight SQLite load cannot resurrect stale rows.
        appBundleCacheGeneration &+= 1
        let normalizedPaths = inspected.map(\.path)
        for appPath in Array(appBundleCache.keys) {
            if normalizedPaths.contains(where: { Self.pathsOverlap($0, appPath) }) {
                appBundleCache.removeValue(forKey: appPath)
            }
        }
        stateLock.unlock()

        // Always delete matching rows from SQLite even if in-memory cache hasn't hydrated yet.
        deleteOverlappingAppBundleSizesAsync(mutatedPaths: normalizedPaths)
    }

    public func invalidateAll(removePersisted: Bool = false) {
        stopAllWatches()
        stateLock.lock()
        appBundleCache.removeAll()
        appBundleCacheLoaded = false
        appBundleCacheGeneration &+= 1
        stateLock.unlock()
        if removePersisted {
            dbQueue.sync {
                guard openDatabaseIfNeeded() else { return }
                sqlite3_exec(db, "DELETE FROM snapshots; DELETE FROM app_bundle_sizes;", nil, nil, nil)
            }
        }
    }

    // MARK: - App Bundle Size Cache (mtime + version + structural fingerprint keyed)

    public func cachedAppBundleSize(at path: String, version: String) -> UInt64? {
        let stdPath = PathGate.standardizeOnly(path)
        guard let fp = Self.appBundleFingerprint(at: stdPath) else { return nil }
        ensureAppBundleCacheLoaded()
        let now = Date().timeIntervalSince1970
        stateLock.lock()
        let hit = appBundleCache[stdPath]
        stateLock.unlock()
        guard let hit,
              hit.version == version,
              hit.fingerprint == fp,
              now - hit.updatedAt <= Self.appBundleCacheTTLSeconds,
              hit.updatedAt <= now + 60 else { return nil }
        return hit.bytes
    }

    public func storeAppBundleSize(at path: String, version: String, bytes: UInt64) {
        let stdPath = PathGate.standardizeOnly(path)
        guard let fp = Self.appBundleFingerprint(at: stdPath) else { return }
        ensureAppBundleCacheLoaded()
        let entry = CachedAppBundle(version: version, fingerprint: fp, bytes: bytes, updatedAt: Date().timeIntervalSince1970)
        stateLock.lock()
        appBundleCache[stdPath] = entry
        stateLock.unlock()
        persistAppBundleSizeAsync(path: stdPath, entry: entry)
    }

    private static func appBundleFingerprint(at appPath: String) -> String? {
        var rootSt = stat()
        guard lstat(appPath, &rootSt) == 0,
              (rootSt.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
            return nil
        }
        // Require a standard macOS bundle with Contents/Info.plist; skip wrapped iOS apps and Xcode
        // toolchains whose deep Contents/Developer trees can change independently of top-level mtimes.
        var infoSt = stat()
        guard lstat(appPath + "/Contents/Info.plist", &infoSt) == 0 else { return nil }
        var devSt = stat()
        if lstat(appPath + "/Contents/Developer", &devSt) == 0 { return nil }

        var parts = ["r:\(rootSt.st_dev):\(rootSt.st_ino):\(rootSt.st_mtimespec.tv_sec).\(rootSt.st_mtimespec.tv_nsec):\(rootSt.st_ctimespec.tv_sec).\(rootSt.st_ctimespec.tv_nsec)"]
        for rel in [
            "Contents",
            "Contents/Info.plist",
            "Contents/_CodeSignature/CodeResources",
            "Contents/MacOS",
            "Contents/Resources",
            "Contents/Frameworks",
            "Contents/PlugIns"
        ] {
            let sub = appPath + "/" + rel
            var st = stat()
            if lstat(sub, &st) == 0 {
                parts.append("\(st.st_ino):\(st.st_size):\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)")
            } else {
                parts.append("-")
            }
        }
        return parts.joined(separator: "|")
    }

    // MARK: - Watch Lifecycle & FSEvents

    private func resolveWatchEntry(
        watchKey: String,
        rootPath: String,
        optionsKey: String,
        currentUUID: String
    ) -> WatchEntry? {
        stateLock.lock()
        if let existing = watches[watchKey] {
            if existing.volumeUUID == currentUUID && !existing.mustRescanRoot {
                stateLock.unlock()
                return existing
            }
            stateLock.unlock()
            stopWatch(forKey: watchKey)
            return nil
        }
        stateLock.unlock()

        // Cold relaunch: hydrate from SQLite WAL + replay kernel FSEvents since `last_event_id`.
        guard let persisted = loadPersistedSnapshot(rootPath: rootPath, optionsKey: optionsKey),
              persisted.volumeUUID == currentUUID else {
            return nil
        }
        let currentEventID = FSEventsGetCurrentEventId()
        guard persisted.lastEventID > 0,
              persisted.lastEventID != FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
              persisted.lastEventID <= currentEventID else {
            return nil
        }

        let entry = WatchEntry(
            rootPath: rootPath,
            optionsKey: optionsKey,
            volumeUUID: currentUUID,
            snapshot: persisted.snapshot,
            lastEventID: persisted.lastEventID
        )
        let sem = DispatchSemaphore(value: 0)
        entry.historySemaphore = sem

        guard startStream(for: entry, watchKey: watchKey, sinceWhen: persisted.lastEventID) else {
            return nil
        }

        let waitResult = sem.wait(timeout: .now() + Self.historyCatchupTimeoutSeconds)
        stateLock.lock()
        entry.historySemaphore = nil
        let ready = (waitResult == .success) && entry.historyDone && !entry.mustRescanRoot
        stateLock.unlock()

        if !ready {
            stopWatch(forKey: watchKey)
            return nil
        }
        return entry
    }

    private func installFreshWatch(
        watchKey: String,
        rootPath: String,
        optionsKey: String,
        volumeUUID: String,
        snapshot: DiskUsageSnapshot,
        baselineEventID: FSEventStreamEventId
    ) {
        stopWatch(forKey: watchKey)
        let entry = WatchEntry(
            rootPath: rootPath,
            optionsKey: optionsKey,
            volumeUUID: volumeUUID,
            snapshot: snapshot,
            lastEventID: baselineEventID
        )
        entry.historyDone = true
        _ = startStream(for: entry, watchKey: watchKey, sinceWhen: baselineEventID)
    }

    private func startStream(
        for entry: WatchEntry,
        watchKey: String,
        sinceWhen: FSEventStreamEventId
    ) -> Bool {
        // Proper retain/release ownership in FSEventStreamContext eliminates all CallbackBox UAF hazards.
        let box = CallbackBox(index: self, watchKey: watchKey)
        let retainCB: CFAllocatorRetainCallBack = { ptr in
            guard let ptr else { return nil }
            _ = Unmanaged<CallbackBox>.fromOpaque(ptr).retain()
            return ptr
        }
        let releaseCB: CFAllocatorReleaseCallBack = { ptr in
            guard let ptr else { return }
            Unmanaged<CallbackBox>.fromOpaque(ptr).release()
        }
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(box).toOpaque(),
            retain: retainCB,
            release: releaseCB,
            copyDescription: nil
        )
        let pathsToWatch = [entry.rootPath] as CFArray
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagNoDefer
        )
        let callback: FSEventStreamCallback = { _, clientCallBackInfo, numEvents, eventPaths, eventFlags, eventIds in
            guard let info = clientCallBackInfo else { return }
            let box = Unmanaged<CallbackBox>.fromOpaque(info).takeUnretainedValue()
            guard let index = box.index else { return }
            let cfPaths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue()
            let paths = (cfPaths as? [String]) ?? []
            index.handleFSEvents(
                watchKey: box.watchKey,
                count: min(numEvents, paths.count),
                paths: paths,
                flags: eventFlags,
                ids: eventIds
            )
        }

        // FSEventStreamCreate invokes retainCB synchronously on `box`, taking ownership until FSEventStreamRelease.
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            pathsToWatch,
            sinceWhen,
            0.25,
            flags
        ) else {
            return false
        }

        FSEventStreamSetDispatchQueue(stream, fsEventsQueue)

        var streamsToRelease: [FSEventStreamRef] = []

        streamLifecycleLock.lock()
        stateLock.lock()
        // If another thread concurrently installed a watch for the same watchKey, tear it down cleanly.
        if let existing = watches.removeValue(forKey: watchKey), let oldStream = existing.stream {
            existing.stream = nil
            streamsToRelease.append(oldStream)
        }
        while watchOrder.count >= Self.maxWatchedRoots, let oldest = watchOrder.first {
            watchOrder.removeFirst()
            if oldest == watchKey { continue }
            if let old = watches.removeValue(forKey: oldest), let oldStream = old.stream {
                old.stream = nil
                streamsToRelease.append(oldStream)
            }
        }
        entry.stream = stream
        watches[watchKey] = entry
        watchOrder.removeAll { $0 == watchKey }
        watchOrder.append(watchKey)
        stateLock.unlock()

        for oldStream in streamsToRelease {
            FSEventStreamStop(oldStream)
            FSEventStreamInvalidate(oldStream)
            FSEventStreamRelease(oldStream)
        }

        let started = FSEventStreamStart(stream)
        if !started {
            stateLock.lock()
            if watches[watchKey] === entry {
                watches.removeValue(forKey: watchKey)
                watchOrder.removeAll { $0 == watchKey }
            }
            entry.stream = nil
            stateLock.unlock()
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        streamLifecycleLock.unlock()
        return started
    }

    private func stopWatch(forKey watchKey: String) {
        streamLifecycleLock.lock()
        stateLock.lock()
        let entry = watches.removeValue(forKey: watchKey)
        watchOrder.removeAll { $0 == watchKey }
        let stream = entry?.stream
        entry?.stream = nil
        stateLock.unlock()

        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        streamLifecycleLock.unlock()
    }

    private func stopAllWatches() {
        stateLock.lock()
        let keys = Array(watches.keys)
        stateLock.unlock()
        for key in keys {
            stopWatch(forKey: key)
        }
    }

    private func handleFSEvents(
        watchKey: String,
        count: Int,
        paths: [String],
        flags: UnsafePointer<FSEventStreamEventFlags>,
        ids: UnsafePointer<FSEventStreamEventId>
    ) {
        var signalSem: DispatchSemaphore?
        var touchedAppPaths: [String] = []

        stateLock.lock()
        guard let entry = watches[watchKey] else {
            stateLock.unlock()
            return
        }

        let rescanMask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagKernelDropped |
            kFSEventStreamEventFlagUserDropped |
            kFSEventStreamEventFlagEventIdsWrapped |
            kFSEventStreamEventFlagRootChanged |
            kFSEventStreamEventFlagMount |
            kFSEventStreamEventFlagUnmount
        )

        for i in 0..<count {
            let f = flags[i]
            let eid = ids[i]
            if eid > entry.lastEventID, eid != FSEventStreamEventId(kFSEventStreamEventIdSinceNow) {
                entry.lastEventID = eid
            }
            if (f & FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone)) != 0 {
                entry.historyDone = true
                signalSem = entry.historySemaphore
                continue
            }
            if (f & rescanMask) != 0 {
                entry.mustRescanRoot = true
                continue
            }
            let clean = PathGate.standardizeOnly(paths[i])
            if (f & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)) != 0 {
                if clean == entry.rootPath {
                    entry.mustRescanRoot = true
                } else {
                    entry.recursiveDirty.insert(clean)
                }
            } else {
                entry.shallowDirty.insert(clean)
            }
            if clean.contains(".app") {
                touchedAppPaths.append(clean)
            }
        }

        if !touchedAppPaths.isEmpty {
            appBundleCacheGeneration &+= 1
            for appPath in Array(appBundleCache.keys) {
                if touchedAppPaths.contains(where: { Self.pathsOverlap($0, appPath) }) {
                    appBundleCache.removeValue(forKey: appPath)
                }
            }
        }
        stateLock.unlock()

        if !touchedAppPaths.isEmpty {
            deleteOverlappingAppBundleSizesAsync(mutatedPaths: touchedAppPaths)
        }
        signalSem?.signal()
    }

    // MARK: - Incremental Patch Engine

    private func attemptIncrementalRefresh(
        entry: WatchEntry,
        options: DiskInteractiveScanOptions,
        started: ContinuousClock.Instant,
        onProgress: @Sendable (DiskUsageProgress) -> Void,
        isCancelled: @Sendable () -> Bool
    ) -> DiskUsageSnapshot? {
        if isCancelled() { return nil }

        // Hold streamLifecycleLock across FSEventStreamFlushSync so concurrent stop/eviction
        // cannot release `stream` while FlushSync executes.
        streamLifecycleLock.lock()
        stateLock.lock()
        let stream = entry.stream
        stateLock.unlock()
        if let stream {
            FSEventStreamFlushSync(stream)
        }
        streamLifecycleLock.unlock()

        stateLock.lock()
        if entry.mustRescanRoot {
            stateLock.unlock()
            return nil
        }
        let baseSnapshot = entry.snapshot
        let shallowDirty = entry.shallowDirty
        let recursiveDirty = entry.recursiveDirty
        let eventID = entry.lastEventID
        let rootPath = entry.rootPath
        let optionsKey = entry.optionsKey
        let volumeUUID = entry.volumeUUID
        entry.shallowDirty.removeAll(keepingCapacity: true)
        entry.recursiveDirty.removeAll(keepingCapacity: true)
        stateLock.unlock()

        if shallowDirty.isEmpty && recursiveDirty.isEmpty {
            let duration = started.duration(to: .now).components
            let elapsed = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
            let instant = DiskUsageSnapshot(
                rootPath: baseSnapshot.rootPath,
                nodes: baseSnapshot.nodes,
                scannedAt: Date(),
                elapsed: elapsed
            )
            onProgress(DiskUsageProgress(entries: max(0, instant.nodes.count - 1), currentPath: rootPath, snapshot: instant))
            return instant
        }

        let totalDirty = shallowDirty.count + recursiveDirty.count
        if totalDirty > Self.maxIncrementalDirtyDirs {
            stateLock.lock()
            entry.mustRescanRoot = true
            stateLock.unlock()
            return nil
        }

        guard let patched = applyIncrementalPatch(
            base: baseSnapshot,
            shallowDirty: shallowDirty,
            recursiveDirty: recursiveDirty,
            options: options,
            started: started,
            isCancelled: isCancelled
        ) else {
            // Preserve dirty state on cancellation or fallback so the old WatchEntry can never serve stale data.
            stateLock.lock()
            entry.mustRescanRoot = true
            stateLock.unlock()
            return nil
        }

        stateLock.lock()
        if let live = watches[Self.watchKey(rootPath: rootPath, optionsKey: optionsKey)], live === entry {
            live.snapshot = patched
        }
        stateLock.unlock()

        persistSnapshotAsync(
            rootPath: rootPath,
            optionsKey: optionsKey,
            volumeUUID: volumeUUID,
            lastEventID: eventID,
            snapshot: patched
        )

        onProgress(DiskUsageProgress(entries: max(0, patched.nodes.count - 1), currentPath: rootPath, snapshot: patched))
        return patched
    }

    private static func isRedundantDataFirmlink(_ path: String) -> Bool {
        if path == "/System/Volumes/Data" { return true }
        guard path.hasPrefix("/System/Volumes/Data/") else { return false }
        let canonical = String(path.dropFirst("/System/Volumes/Data".count))
        guard !canonical.isEmpty, !syntheticSkippedPaths.contains(canonical) else { return false }
        var dataSt = stat()
        var canonSt = stat()
        if lstat(path, &dataSt) == 0, lstat(canonical, &canonSt) == 0,
           dataSt.st_dev == canonSt.st_dev, dataSt.st_ino == canonSt.st_ino {
            return true
        }
        // Even if leaf vanished, check whether its top-level component is firmlinked onto /.
        let top = canonical.split(separator: "/").first.map(String.init) ?? ""
        if !top.isEmpty {
            var dTop = stat()
            var rTop = stat()
            if lstat("/System/Volumes/Data/" + top, &dTop) == 0,
               lstat("/" + top, &rTop) == 0,
               dTop.st_dev == rTop.st_dev, dTop.st_ino == rTop.st_ino {
                return true
            }
        }
        return false
    }

    private func applyIncrementalPatch(
        base: DiskUsageSnapshot,
        shallowDirty: Set<String>,
        recursiveDirty: Set<String>,
        options: DiskInteractiveScanOptions,
        started: ContinuousClock.Instant,
        isCancelled: @Sendable () -> Bool
    ) -> DiskUsageSnapshot? {
        let rootPath = base.rootPath
        guard base.nodes[rootPath] != nil else { return nil }
        let rootPrefix = rootPath == "/" ? "/" : rootPath + "/"
        var rootStat = stat()
        guard lstat(rootPath, &rootStat) == 0 else { return nil }
        let rootDevice = rootStat.st_dev

        var nodes = base.nodes

        func isUnderRoot(_ p: String) -> Bool {
            p == rootPath || p.hasPrefix(rootPrefix)
        }

        func parentPath(of p: String) -> String? {
            guard p != rootPath else { return nil }
            let parent = PathGate.standardizeOnly((p as NSString).deletingLastPathComponent)
            return isUnderRoot(parent) ? parent : nil
        }

        func depthOf(_ p: String) -> Int {
            if p == rootPath { return 0 }
            let rel = rootPath == "/" ? p.dropFirst() : p.dropFirst(rootPrefix.count)
            return rel.split(separator: "/").count
        }

        func nearestExistingTrackedAncestor(of p: String) -> String {
            var cur = p
            while cur != rootPath {
                if let n = nodes[cur], n.isDirectory { return cur }
                guard let up = parentPath(of: cur) else { return rootPath }
                cur = up
            }
            return rootPath
        }

        var recSet = Set<String>()
        var shallowSet = Set<String>()

        for raw in recursiveDirty where isUnderRoot(raw) {
            if rootPath == "/" {
                if Self.syntheticSkippedPaths.contains(raw) || Self.isRedundantDataFirmlink(raw) { continue }
            }
            if raw == rootPath { return nil }
            let target = nodes[raw] != nil ? raw : nearestExistingTrackedAncestor(of: raw)
            if target == rootPath {
                if nodes[rootPath]?.hasOmittedSmallChildren == true { return nil }
                shallowSet.insert(rootPath)
            } else {
                recSet.insert(target)
            }
        }

        for raw in shallowDirty where isUnderRoot(raw) {
            if rootPath == "/" {
                if Self.syntheticSkippedPaths.contains(raw) || Self.isRedundantDataFirmlink(raw) { continue }
            }
            if let existing = nodes[raw], existing.isDirectory {
                if existing.hasOmittedSmallChildren {
                    if raw == rootPath { return nil }
                    recSet.insert(raw)
                } else {
                    shallowSet.insert(raw)
                }
            } else {
                let anc = nearestExistingTrackedAncestor(of: raw)
                if anc == rootPath {
                    if nodes[rootPath]?.hasOmittedSmallChildren == true { return nil }
                    shallowSet.insert(rootPath)
                } else if nodes[anc]?.hasOmittedSmallChildren == true {
                    recSet.insert(anc)
                } else {
                    shallowSet.insert(anc)
                }
            }
        }

        let sortedRec = recSet.sorted { $0.count < $1.count }
        var coalescedRec: [String] = []
        for p in sortedRec {
            if !coalescedRec.contains(where: { p == $0 || p.hasPrefix($0 + "/") }) {
                coalescedRec.append(p)
            }
        }

        let filteredShallow = shallowSet.filter { s in
            !coalescedRec.contains(where: { s == $0 || s.hasPrefix($0 + "/") })
        }.sorted { $0.count > $1.count }

        // 1. Apply recursive dirty patches.
        for dirPath in coalescedRec {
            if isCancelled() { return nil }
            let oldNode = nodes[dirPath]
            let oldAlloc = oldNode?.allocatedBytes ?? 0
            let oldLogical = oldNode?.logicalBytes ?? 0
            let oldHardLink = oldNode?.hardLinkBytesCountedElsewhere ?? 0

            var st = stat()
            if lstat(dirPath, &st) != 0 {
                if errno == ENOENT {
                    Self.removeSubtree(at: dirPath, from: &nodes)
                    if let parent = parentPath(of: dirPath), var pNode = nodes[parent] {
                        pNode.children.removeAll { $0 == dirPath }
                        nodes[parent] = pNode
                        Self.adjustAncestors(
                            startingAt: parent,
                            oldAlloc: oldAlloc, newAlloc: 0,
                            oldLogical: oldLogical, newLogical: 0,
                            oldHardLink: oldHardLink, newHardLink: 0,
                            in: &nodes,
                            parentPath: parentPath
                        )
                    }
                    continue
                }
                return nil
            }

            let dDepth = depthOf(dirPath)
            let subOptions = DiskInteractiveScanOptions(
                maxDepth: max(0, options.maxDepth - dDepth),
                minRetainedChildBytesAfterShallowDepth: options.minRetainedChildBytesAfterShallowDepth,
                shallowFullRetentionDepth: max(0, options.shallowFullRetentionDepth - dDepth),
                maxRetainedSmallChildrenPerDirectory: options.maxRetainedSmallChildrenPerDirectory,
                workerCount: min(4, options.workerCount)
            )
            let subSnap = DiskUsageScanner.scanInteractive(
                root: URL(fileURLWithPath: dirPath),
                options: subOptions,
                isCancelled: isCancelled
            )
            if isCancelled() { return nil }
            guard let newRoot = subSnap.root, !newRoot.hasTruncatedWalk else { return nil }

            Self.removeSubtree(at: dirPath, from: &nodes)
            for (k, v) in subSnap.nodes {
                nodes[k] = v
            }
            if let parent = parentPath(of: dirPath), var pNode = nodes[parent] {
                if !pNode.children.contains(dirPath) {
                    pNode.children.append(dirPath)
                    nodes[parent] = pNode
                }
                Self.adjustAncestors(
                    startingAt: parent,
                    oldAlloc: oldAlloc, newAlloc: newRoot.allocatedBytes,
                    oldLogical: oldLogical, newLogical: newRoot.logicalBytes,
                    oldHardLink: oldHardLink, newHardLink: newRoot.hardLinkBytesCountedElsewhere,
                    in: &nodes,
                    parentPath: parentPath
                )
            }
        }

        // 2. Apply shallow single-directory patches.
        for dirPath in filteredShallow {
            if isCancelled() { return nil }
            guard let oldDir = nodes[dirPath], oldDir.isDirectory else { continue }
            guard shallowRefreshDirectory(
                dirPath: dirPath,
                oldDir: oldDir,
                rootPath: rootPath,
                rootDevice: rootDevice,
                depth: depthOf(dirPath),
                options: options,
                nodes: &nodes,
                parentPath: parentPath,
                isCancelled: isCancelled
            ) else {
                return nil
            }
        }

        let duration = started.duration(to: .now).components
        let elapsed = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
        return DiskUsageSnapshot(rootPath: rootPath, nodes: nodes, scannedAt: Date(), elapsed: elapsed)
    }

    private static func removeSubtree(at path: String, from nodes: inout [String: DiskUsageNode]) {
        var stack = [path]
        while let cur = stack.popLast() {
            if let node = nodes.removeValue(forKey: cur), !node.children.isEmpty {
                stack.append(contentsOf: node.children)
            }
        }
    }

    /// Saturating UInt64 delta propagation (immune to Int64.max overflow or underflow wrap).
    private static func applyDelta(_ current: UInt64, old: UInt64, new: UInt64) -> UInt64 {
        if new >= old {
            let inc = new - old
            let sum = current.addingReportingOverflow(inc)
            return sum.overflow ? UInt64.max : sum.partialValue
        } else {
            let dec = old - new
            return current >= dec ? (current - dec) : 0
        }
    }

    private static func adjustAncestors(
        startingAt startPath: String,
        oldAlloc: UInt64, newAlloc: UInt64,
        oldLogical: UInt64, newLogical: UInt64,
        oldHardLink: UInt64, newHardLink: UInt64,
        in nodes: inout [String: DiskUsageNode],
        parentPath: (String) -> String?
    ) {
        guard oldAlloc != newAlloc || oldLogical != newLogical || oldHardLink != newHardLink else { return }
        var cur: String? = startPath
        while let p = cur {
            if var node = nodes[p] {
                node.allocatedBytes = applyDelta(node.allocatedBytes, old: oldAlloc, new: newAlloc)
                node.logicalBytes = applyDelta(node.logicalBytes, old: oldLogical, new: newLogical)
                node.hardLinkBytesCountedElsewhere = applyDelta(node.hardLinkBytesCountedElsewhere, old: oldHardLink, new: newHardLink)
                nodes[p] = node
            }
            cur = parentPath(p)
        }
    }

    private func shallowRefreshDirectory(
        dirPath: String,
        oldDir: DiskUsageNode,
        rootPath: String,
        rootDevice: dev_t,
        depth: Int,
        options: DiskInteractiveScanOptions,
        nodes: inout [String: DiskUsageNode],
        parentPath: (String) -> String?,
        isCancelled: @Sendable () -> Bool
    ) -> Bool {
        let fd = open(dirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT, dirPath != rootPath {
                Self.removeSubtree(at: dirPath, from: &nodes)
                if let parent = parentPath(dirPath), var pNode = nodes[parent] {
                    pNode.children.removeAll { $0 == dirPath }
                    nodes[parent] = pNode
                    Self.adjustAncestors(
                        startingAt: parent,
                        oldAlloc: oldDir.allocatedBytes, newAlloc: 0,
                        oldLogical: oldDir.logicalBytes, newLogical: 0,
                        oldHardLink: oldDir.hardLinkBytesCountedElsewhere, newHardLink: 0,
                        in: &nodes,
                        parentPath: parentPath
                    )
                }
                return true
            }
            return false
        }

        var dirStat = stat()
        guard fstat(fd, &dirStat) == 0, dirStat.st_dev == rootDevice else {
            close(fd)
            return false
        }

        // Match DiskUsageScanner.scanInteractive: only root counts its own directory inode blocks.
        let dirOwnAlloc: UInt64 = (dirPath == rootPath) ? UInt64(max(0, dirStat.st_blocks)) * 512 : 0

        guard let dir = fdopendir(fd) else {
            close(fd)
            return false
        }
        defer { closedir(dir) }
        let dirFD = dirfd(dir)

        var existingChildDirs = Set<String>()
        for childPath in oldDir.children {
            if let childNode = nodes[childPath] {
                if childNode.isDirectory {
                    existingChildDirs.insert(childPath)
                } else {
                    nodes.removeValue(forKey: childPath)
                }
            }
        }

        var seenChildDirs = Set<String>()
        var newChildPaths: [String] = []
        var totalAlloc: UInt64 = dirOwnAlloc
        var totalLogical: UInt64 = 0
        var totalHardLink: UInt64 = 0
        var dirIssues: Set<DiskScanIssue> = []
        var omittedSmall = false

        while true {
            if isCancelled() { return false }
            errno = 0
            guard let entry = readdir(dir) else {
                if errno != 0 { dirIssues.insert(.unreadable) }
                break
            }
            let namlen = Int(entry.pointee.d_namlen)
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: namlen + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            let childPath = dirPath == "/" ? "/\(name)" : "\(dirPath)/\(name)"

            if rootPath == "/" && (Self.syntheticSkippedPaths.contains(childPath) || Self.isRedundantDataFirmlink(childPath)) {
                continue
            }

            var st = stat()
            guard fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno != ENOENT { dirIssues.insert(.unreadable) }
                continue
            }

            let mode = st.st_mode & mode_t(S_IFMT)
            if mode == mode_t(S_IFDIR) {
                if st.st_dev != rootDevice {
                    nodes[childPath] = DiskUsageNode(
                        path: childPath, isDirectory: true, isSymbolicLink: false, isHardLinkDuplicate: false,
                        allocatedBytes: 0, logicalBytes: 0, hardLinkBytesCountedElsewhere: 0,
                        children: [], issues: [.otherVolume]
                    )
                    newChildPaths.append(childPath)
                    seenChildDirs.insert(childPath)
                    continue
                }
                seenChildDirs.insert(childPath)
                if existingChildDirs.contains(childPath), let cachedSub = nodes[childPath] {
                    totalAlloc &+= cachedSub.allocatedBytes
                    totalLogical &+= cachedSub.logicalBytes
                    totalHardLink &+= cachedSub.hardLinkBytesCountedElsewhere
                    dirIssues.formUnion(cachedSub.issues)
                    newChildPaths.append(childPath)
                } else {
                    let subDepth = depth + 1
                    let subOptions = DiskInteractiveScanOptions(
                        maxDepth: max(0, options.maxDepth - subDepth),
                        minRetainedChildBytesAfterShallowDepth: options.minRetainedChildBytesAfterShallowDepth,
                        shallowFullRetentionDepth: max(0, options.shallowFullRetentionDepth - subDepth),
                        maxRetainedSmallChildrenPerDirectory: options.maxRetainedSmallChildrenPerDirectory,
                        workerCount: min(4, options.workerCount)
                    )
                    let subSnap = DiskUsageScanner.scanInteractive(
                        root: URL(fileURLWithPath: childPath),
                        options: subOptions,
                        isCancelled: isCancelled
                    )
                    guard let subRoot = subSnap.root, !subRoot.hasTruncatedWalk else { return false }
                    for (k, v) in subSnap.nodes { nodes[k] = v }
                    totalAlloc &+= subRoot.allocatedBytes
                    totalLogical &+= subRoot.logicalBytes
                    totalHardLink &+= subRoot.hardLinkBytesCountedElsewhere
                    dirIssues.formUnion(subRoot.issues)
                    newChildPaths.append(childPath)
                }
            } else {
                if st.st_dev != rootDevice { continue }
                let isLink = mode == mode_t(S_IFLNK)
                let isCloud = (st.st_flags & UInt32(SF_DATALESS)) != 0
                if !isLink && st.st_nlink > 1 { return false }
                let alloc = UInt64(max(0, st.st_blocks)) * 512
                let logical = UInt64(max(0, st.st_size))
                totalAlloc &+= alloc
                totalLogical &+= logical

                var fIssues: Set<DiskScanIssue> = []
                if isCloud { fIssues.insert(.cloudPlaceholder) }
                if depth <= options.shallowFullRetentionDepth ||
                    alloc >= options.minRetainedChildBytesAfterShallowDepth ||
                    isCloud {
                    nodes[childPath] = DiskUsageNode(
                        path: childPath, isDirectory: false, isSymbolicLink: isLink, isHardLinkDuplicate: false,
                        allocatedBytes: alloc, logicalBytes: logical, hardLinkBytesCountedElsewhere: 0,
                        children: [], issues: fIssues
                    )
                    newChildPaths.append(childPath)
                } else {
                    omittedSmall = true
                }
            }
        }

        for vanished in existingChildDirs where !seenChildDirs.contains(vanished) {
            Self.removeSubtree(at: vanished, from: &nodes)
        }

        nodes[dirPath] = DiskUsageNode(
            path: dirPath,
            isDirectory: true,
            isSymbolicLink: false,
            isHardLinkDuplicate: false,
            allocatedBytes: totalAlloc,
            logicalBytes: totalLogical,
            hardLinkBytesCountedElsewhere: totalHardLink,
            children: newChildPaths,
            issues: dirIssues,
            hasOmittedSmallChildren: omittedSmall
        )

        if let parent = parentPath(dirPath) {
            Self.adjustAncestors(
                startingAt: parent,
                oldAlloc: oldDir.allocatedBytes, newAlloc: totalAlloc,
                oldLogical: oldDir.logicalBytes, newLogical: totalLogical,
                oldHardLink: oldDir.hardLinkBytesCountedElsewhere, newHardLink: totalHardLink,
                in: &nodes,
                parentPath: parentPath
            )
        }
        return true
    }

    // MARK: - SQLite3 WAL Persistence

    private func openDatabaseIfNeeded() -> Bool {
        if db != nil { return true }
        guard let url = databaseURL else { return false }
        if openAndInitializeDB(at: url) {
            return true
        }
        // Cache DB is pure derived state: if corrupt/unreadable, remove and rebuild cleanly once.
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            try? fm.removeItem(atPath: url.path + suffix)
        }
        return openAndInitializeDB(at: url)
    }

    private func openAndInitializeDB(at url: URL) -> Bool {
        let parent = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: parent,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            return false
        }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            return false
        }
        sqlite3_busy_timeout(handle, 2_000)
        let ddl = """
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        PRAGMA temp_store = MEMORY;
        PRAGMA journal_size_limit = 4194304;
        CREATE TABLE IF NOT EXISTS snapshots (
            root_path TEXT NOT NULL,
            options_key TEXT NOT NULL,
            volume_uuid TEXT NOT NULL,
            last_event_id INTEGER NOT NULL,
            scanned_at REAL NOT NULL,
            node_count INTEGER NOT NULL,
            payload BLOB NOT NULL,
            PRIMARY KEY (root_path, options_key)
        );
        CREATE TABLE IF NOT EXISTS app_bundle_sizes (
            path TEXT PRIMARY KEY,
            version TEXT NOT NULL,
            fingerprint TEXT NOT NULL,
            bytes INTEGER NOT NULL,
            updated_at REAL NOT NULL
        );
        """
        guard sqlite3_exec(handle, ddl, nil, nil, nil) == SQLITE_OK else {
            sqlite3_close_v2(handle)
            return false
        }
        applyPrivatePermissions(at: url)
        db = handle
        return true
    }

    private func applyPrivatePermissions(at url: URL) {
        for suffix in ["", "-wal", "-shm"] {
            let p = url.path + suffix
            if FileManager.default.fileExists(atPath: p) {
                _ = chmod(p, 0o600)
            }
        }
    }

    private func persistSnapshotAsync(
        rootPath: String,
        optionsKey: String,
        volumeUUID: String,
        lastEventID: FSEventStreamEventId,
        snapshot: DiskUsageSnapshot
    ) {
        guard let url = databaseURL else { return }
        dbQueue.async { [weak self] in
            guard let self, self.openDatabaseIfNeeded(), let handle = self.db else { return }
            guard let payload = Self.encodeSnapshot(snapshot) else { return }
            let sql = """
            INSERT OR REPLACE INTO snapshots
                (root_path, options_key, volume_uuid, last_event_id, scanned_at, node_count, payload)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, rootPath, -1, Self.sqliteTransient)
            sqlite3_bind_text(stmt, 2, optionsKey, -1, Self.sqliteTransient)
            sqlite3_bind_text(stmt, 3, volumeUUID, -1, Self.sqliteTransient)
            sqlite3_bind_int64(stmt, 4, Int64(bitPattern: lastEventID))
            sqlite3_bind_double(stmt, 5, snapshot.scannedAt.timeIntervalSince1970)
            sqlite3_bind_int64(stmt, 6, Int64(snapshot.nodes.count))
            _ = payload.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, 7, raw.baseAddress, Int32(raw.count), Self.sqliteTransient)
            }
            _ = sqlite3_step(stmt)
            self.applyPrivatePermissions(at: url)
        }
    }

    private func loadPersistedSnapshot(
        rootPath: String,
        optionsKey: String
    ) -> (snapshot: DiskUsageSnapshot, volumeUUID: String, lastEventID: FSEventStreamEventId)? {
        guard databaseURL != nil else { return nil }
        return dbQueue.sync {
            guard openDatabaseIfNeeded(), let handle = db else { return nil }
            let sql = """
            SELECT volume_uuid, last_event_id, scanned_at, payload
            FROM snapshots
            WHERE root_path = ?1 AND options_key = ?2
            LIMIT 1;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, rootPath, -1, Self.sqliteTransient)
            sqlite3_bind_text(stmt, 2, optionsKey, -1, Self.sqliteTransient)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            guard let uuidC = sqlite3_column_text(stmt, 0),
                  let blobPtr = sqlite3_column_blob(stmt, 3) else { return nil }
            let uuid = String(cString: uuidC)
            let eventID = UInt64(bitPattern: sqlite3_column_int64(stmt, 1))
            let scannedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
            let blobLen = Int(sqlite3_column_bytes(stmt, 3))
            guard blobLen > 0 else { return nil }
            let payload = Data(bytes: blobPtr, count: blobLen)
            guard let snap = Self.decodeSnapshot(payload, rootPath: rootPath, scannedAt: scannedAt) else { return nil }
            return (snap, uuid, eventID)
        }
    }

    private func ensureAppBundleCacheLoaded() {
        stateLock.lock()
        if appBundleCacheLoaded {
            stateLock.unlock()
            return
        }
        let startGen = appBundleCacheGeneration
        stateLock.unlock()

        var loaded: [String: CachedAppBundle] = [:]
        if databaseURL != nil {
            dbQueue.sync {
                guard openDatabaseIfNeeded(), let handle = db else { return }
                let sql = "SELECT path, version, fingerprint, bytes, updated_at FROM app_bundle_sizes;"
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
                defer { sqlite3_finalize(stmt) }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard let pC = sqlite3_column_text(stmt, 0),
                          let vC = sqlite3_column_text(stmt, 1),
                          let fC = sqlite3_column_text(stmt, 2) else { continue }
                    let bytes = UInt64(bitPattern: sqlite3_column_int64(stmt, 3))
                    let updatedAt = sqlite3_column_double(stmt, 4)
                    loaded[String(cString: pC)] = CachedAppBundle(
                        version: String(cString: vC),
                        fingerprint: String(cString: fC),
                        bytes: bytes,
                        updatedAt: updatedAt
                    )
                }
            }
        }

        stateLock.lock()
        if !appBundleCacheLoaded && appBundleCacheGeneration == startGen {
            for (k, v) in loaded where appBundleCache[k] == nil {
                appBundleCache[k] = v
            }
            appBundleCacheLoaded = true
        }
        stateLock.unlock()
    }

    private func persistAppBundleSizeAsync(path: String, entry: CachedAppBundle) {
        guard let url = databaseURL else { return }
        dbQueue.async { [weak self] in
            guard let self, self.openDatabaseIfNeeded(), let handle = self.db else { return }
            let sql = """
            INSERT OR REPLACE INTO app_bundle_sizes (path, version, fingerprint, bytes, updated_at)
            VALUES (?1, ?2, ?3, ?4, ?5);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, path, -1, Self.sqliteTransient)
            sqlite3_bind_text(stmt, 2, entry.version, -1, Self.sqliteTransient)
            sqlite3_bind_text(stmt, 3, entry.fingerprint, -1, Self.sqliteTransient)
            sqlite3_bind_int64(stmt, 4, Int64(bitPattern: entry.bytes))
            sqlite3_bind_double(stmt, 5, entry.updatedAt)
            _ = sqlite3_step(stmt)
            self.applyPrivatePermissions(at: url)
        }
    }

    private func deleteOverlappingAppBundleSizesAsync(mutatedPaths: [String]) {
        guard databaseURL != nil, !mutatedPaths.isEmpty else { return }
        dbQueue.async { [weak self] in
            guard let self, self.openDatabaseIfNeeded(), let handle = self.db else { return }
            var storedPaths: [String] = []
            var sel: OpaquePointer?
            if sqlite3_prepare_v2(handle, "SELECT path FROM app_bundle_sizes;", -1, &sel, nil) == SQLITE_OK, let sel {
                defer { sqlite3_finalize(sel) }
                while sqlite3_step(sel) == SQLITE_ROW {
                    if let cStr = sqlite3_column_text(sel, 0) {
                        storedPaths.append(String(cString: cStr))
                    }
                }
            }
            let toDelete = storedPaths.filter { appPath in
                mutatedPaths.contains { Self.pathsOverlap($0, appPath) }
            }
            guard !toDelete.isEmpty else { return }
            var del: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "DELETE FROM app_bundle_sizes WHERE path = ?1;", -1, &del, nil) == SQLITE_OK, let del else { return }
            defer { sqlite3_finalize(del) }
            for path in toDelete {
                sqlite3_reset(del)
                sqlite3_bind_text(del, 1, path, -1, Self.sqliteTransient)
                _ = sqlite3_step(del)
            }
        }
    }

    public func flushPersistence() {
        dbQueue.sync {}
    }

    // MARK: - Compact LZFSE Binary Snapshot Codec (Explicit stable bit mapping)

    private static let stableIssueBits: [(DiskScanIssue, UInt16)] = [
        (.unreadable, 1 << 0),
        (.changed, 1 << 1),
        (.entryLimit, 1 << 2),
        (.depthLimit, 1 << 3),
        (.timeLimit, 1 << 4),
        (.cancelled, 1 << 5),
        (.otherVolume, 1 << 6),
        (.cloudPlaceholder, 1 << 7),
        (.inProgress, 1 << 8),
    ]

    private static func issueMask(from set: Set<DiskScanIssue>) -> UInt16 {
        var mask: UInt16 = 0
        for (issue, bit) in stableIssueBits where set.contains(issue) {
            mask |= bit
        }
        return mask
    }

    private static func issueSet(from mask: UInt16) -> Set<DiskScanIssue> {
        var set = Set<DiskScanIssue>()
        for (issue, bit) in stableIssueBits where (mask & bit) != 0 {
            set.insert(issue)
        }
        return set
    }

    private static func encodeSnapshot(_ snapshot: DiskUsageSnapshot) -> Data? {
        let allNodes = Array(snapshot.nodes.values)
        var indexByPath: [String: UInt32] = [:]
        indexByPath.reserveCapacity(allNodes.count)
        for (i, n) in allNodes.enumerated() {
            indexByPath[n.path] = UInt32(i)
        }

        var raw = Data()
        raw.reserveCapacity(min(Self.maxSnapshotRawBytes, max(256, allNodes.count * 64)))

        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { raw.append(contentsOf: $0) }
        }

        appendLE(codecMagic)
        appendLE(UInt32(allNodes.count))

        for n in allNodes {
            let pathUTF8 = Array(n.path.utf8)
            appendLE(UInt32(pathUTF8.count))
            raw.append(contentsOf: pathUTF8)

            var flags: UInt8 = 0
            if n.isDirectory { flags |= 1 }
            if n.isSymbolicLink { flags |= 2 }
            if n.isHardLinkDuplicate { flags |= 4 }
            if n.hasOmittedSmallChildren { flags |= 8 }
            raw.append(flags)

            appendLE(issueMask(from: n.issues))
            appendLE(n.allocatedBytes)
            appendLE(n.logicalBytes)
            appendLE(n.hardLinkBytesCountedElsewhere)

            let childIndices = n.children.compactMap { indexByPath[$0] }
            appendLE(UInt32(childIndices.count))
            for idx in childIndices {
                appendLE(idx)
            }
            if raw.count > Self.maxSnapshotRawBytes { return nil }
        }

        return compressLZFSE(raw)
    }

    private static func decodeSnapshot(_ compressed: Data, rootPath: String, scannedAt: Date) -> DiskUsageSnapshot? {
        guard let raw = decompressLZFSE(compressed) else { return nil }
        return raw.withUnsafeBytes { buf -> DiskUsageSnapshot? in
            let total = buf.count
            var cursor = 0

            func readLE<T: FixedWidthInteger>(_ type: T.Type) -> T? {
                let size = MemoryLayout<T>.size
                guard cursor + size <= total else { return nil }
                let val = buf.loadUnaligned(fromByteOffset: cursor, as: T.self)
                cursor += size
                return T(littleEndian: val)
            }

            guard let magic = readLE(UInt32.self), magic == codecMagic,
                  let countU32 = readLE(UInt32.self) else { return nil }
            let count = Int(countU32)
            guard count >= 0, count <= 5_000_000 else { return nil }

            struct DecodedTemp {
                let path: String
                let isDir: Bool
                let isLink: Bool
                let isHardLinkDup: Bool
                let hasOmitted: Bool
                let issues: Set<DiskScanIssue>
                let alloc: UInt64
                let logical: UInt64
                let hardLink: UInt64
                let childIndices: [UInt32]
            }

            var temps: [DecodedTemp] = []
            temps.reserveCapacity(count)

            for _ in 0..<count {
                guard let pathLenU32 = readLE(UInt32.self) else { return nil }
                let pathLen = Int(pathLenU32)
                guard pathLen >= 0, cursor + pathLen <= total else { return nil }
                let pathSlice = UnsafeRawBufferPointer(rebasing: buf[cursor..<(cursor + pathLen)])
                let path = String(decoding: pathSlice, as: UTF8.self)
                cursor += pathLen

                guard let flags = readLE(UInt8.self),
                      let iMask = readLE(UInt16.self),
                      let alloc = readLE(UInt64.self),
                      let logical = readLE(UInt64.self),
                      let hardLink = readLE(UInt64.self),
                      let childCountU32 = readLE(UInt32.self) else { return nil }
                let childCount = Int(childCountU32)
                guard childCount >= 0, cursor + childCount * 4 <= total else { return nil }
                var childIndices: [UInt32] = []
                childIndices.reserveCapacity(childCount)
                for _ in 0..<childCount {
                    guard let cIdx = readLE(UInt32.self) else { return nil }
                    childIndices.append(cIdx)
                }

                temps.append(DecodedTemp(
                    path: path,
                    isDir: (flags & 1) != 0,
                    isLink: (flags & 2) != 0,
                    isHardLinkDup: (flags & 4) != 0,
                    hasOmitted: (flags & 8) != 0,
                    issues: issueSet(from: iMask),
                    alloc: alloc,
                    logical: logical,
                    hardLink: hardLink,
                    childIndices: childIndices
                ))
            }

            var nodes: [String: DiskUsageNode] = [:]
            nodes.reserveCapacity(count)
            for t in temps {
                let childPaths = t.childIndices.compactMap { idx -> String? in
                    let i = Int(idx)
                    return i < temps.count ? temps[i].path : nil
                }
                nodes[t.path] = DiskUsageNode(
                    path: t.path,
                    isDirectory: t.isDir,
                    isSymbolicLink: t.isLink,
                    isHardLinkDuplicate: t.isHardLinkDup,
                    allocatedBytes: t.alloc,
                    logicalBytes: t.logical,
                    hardLinkBytesCountedElsewhere: t.hardLink,
                    children: childPaths,
                    issues: t.issues,
                    hasOmittedSmallChildren: t.hasOmitted
                )
            }
            guard nodes[rootPath] != nil else { return nil }
            return DiskUsageSnapshot(rootPath: rootPath, nodes: nodes, scannedAt: scannedAt, elapsed: 0)
        }
    }

    private static func compressLZFSE(_ raw: Data) -> Data? {
        guard !raw.isEmpty, raw.count <= Self.maxSnapshotRawBytes else { return nil }
        let rawCount = UInt32(raw.count)
        let dstCap = raw.count + max(64, raw.count / 16)
        var dst = Data(count: 5 + dstCap)
        dst[0] = 1
        var leCount = rawCount.littleEndian
        dst.replaceSubrange(1..<5, with: withUnsafeBytes(of: &leCount) { Data($0) })

        let written: Int = raw.withUnsafeBytes { srcBuf in
            dst.withUnsafeMutableBytes { dstBuf in
                guard let srcPtr = srcBuf.bindMemory(to: UInt8.self).baseAddress,
                      let dstPtr = dstBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(
                    dstPtr.advanced(by: 5), dstCap,
                    srcPtr, raw.count,
                    nil,
                    COMPRESSION_LZFSE
                )
            }
        }
        if written > 0 && written < raw.count {
            dst.count = 5 + written
            return dst
        }
        // Fallback to raw uncompressed payload (tag 0) for small or incompressible blobs.
        var plain = Data(capacity: 1 + raw.count)
        plain.append(0)
        plain.append(raw)
        return plain
    }

    private static func decompressLZFSE(_ data: Data) -> Data? {
        guard let tag = data.first else { return nil }
        if tag == 0 {
            return Data(data.dropFirst())
        }
        guard tag == 1, data.count > 5 else { return nil }
        let s = data.startIndex
        let expectedSize = Int(data[(s + 1)..<(s + 5)].withUnsafeBytes {
            UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))
        })
        guard expectedSize > 0, expectedSize <= Self.maxSnapshotRawBytes else { return nil }
        let payload = data.dropFirst(5)
        var dst = Data(count: expectedSize)
        let decoded: Int = payload.withUnsafeBytes { srcBuf in
            dst.withUnsafeMutableBytes { dstBuf in
                guard let srcPtr = srcBuf.bindMemory(to: UInt8.self).baseAddress,
                      let dstPtr = dstBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(
                    dstPtr, expectedSize,
                    srcPtr, payload.count,
                    nil,
                    COMPRESSION_LZFSE
                )
            }
        }
        guard decoded == expectedSize else { return nil }
        return dst
    }

    // MARK: - Helpers

    private static func pathsOverlap(_ a: String, _ b: String) -> Bool {
        if a == b || a == "/" || b == "/" { return true }
        return PathGate.hasComponentPrefix(a, prefix: b) || PathGate.hasComponentPrefix(b, prefix: a)
    }

    private static func optionsKey(_ o: DiskInteractiveScanOptions) -> String {
        "\(o.maxDepth):\(o.minRetainedChildBytesAfterShallowDepth):\(o.shallowFullRetentionDepth):\(o.maxRetainedSmallChildrenPerDirectory)"
    }

    private static func watchKey(rootPath: String, optionsKey: String) -> String {
        "\(rootPath)||\(optionsKey)"
    }

    private static func volumeIdentifier(for path: String) -> String? {
        let url = URL(fileURLWithPath: path)
        if let uuid = (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString, !uuid.isEmpty {
            return uuid
        }
        var fs = statfs()
        if statfs(path, &fs) == 0 {
            return "fsid:\(fs.f_fsid.val.0):\(fs.f_fsid.val.1)"
        }
        return nil
    }
}
