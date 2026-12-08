// SQLite3 WAL incremental storage engine for MonitorHistoryStorage.
// Replaces full-archive 14+ MB JSON rewrites every 30s with O(delta) WAL transactions,
// per-row exact logical byte tracking (zero re-encoding of unchanged rows), parallel
// multi-core LZFSE load/migration, automatic migration from legacy monitor-history.json,
// and corrupt-file preservation.

import Compression
import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class MonitorHistoryStorage: @unchecked Sendable {
    let url: URL
    let sqliteURL: URL
    private let queue = DispatchQueue(label: "com.macdefier.history.storage", qos: .utility)

    private struct FrameSyncMeta: Equatable {
        let rawSize: Int
        let gap: Bool
    }

    private var db: OpaquePointer?
    private var syncedRecentSizes: [Double: FrameSyncMeta] = [:]
    private var syncedMinuteSizes: [Double: FrameSyncMeta] = [:]
    private var syncedEventSigs: [UUID: (sig: EventSignature, rawSize: Int)] = [:]
    private var syncedActionSigs: [UUID: (sig: ActionSignature, rawSize: Int)] = [:]
    private var syncedVersion: Int?
    private var syncedRetentionHours: Int?
    private var stubWritten = false
    private var savesSinceMaintenance = 0

    private struct EventSignature: Equatable {
        let state: MonitorHistoryEvent.State
        let endedAt: Double?
        let frameCount: Int
        let lastFrameTime: Double?

        init(_ ev: MonitorHistoryEvent) {
            self.state = ev.state
            self.endedAt = ev.endedAt?.timeIntervalSinceReferenceDate
            self.frameCount = ev.frames.count
            self.lastFrameTime = ev.frames.last?.time.timeIntervalSinceReferenceDate
        }
    }

    private struct ActionSignature: Equatable {
        let outcome: MonitorActionRecord.Outcome
        let afterCount: Int
        let beforeCount: Int

        init(_ act: MonitorActionRecord) {
            self.outcome = act.outcome
            self.afterCount = act.after.count
            self.beforeCount = act.before.count
        }
    }

    init(url: URL, sqliteURLOverride: URL? = nil) {
        self.url = url
        self.sqliteURL = sqliteURLOverride ?? url.deletingPathExtension().appendingPathExtension("sqlite")
    }

    deinit {
        if let db {
            sqlite3_close_v2(db)
        }
    }

    func load() async throws -> MonitorHistoryArchive {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    let value = try self.loadSync()
                    continuation.resume(returning: value)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    @discardableResult
    func save(_ value: MonitorHistoryArchive, replacingLegacyStub: Bool = false) async throws -> MonitorHistoryArchive {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<MonitorHistoryArchive, Error>) in
            queue.async { [self] in
                do {
                    let bounded = try self.saveSync(value, replacingLegacyStub: replacingLegacyStub)
                    continuation.resume(returning: bounded)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func checkpoint() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                self.checkpointSync(truncate: true)
                continuation.resume()
            }
        }
    }

    // MARK: - Synchronous queue-bound operations

    private func loadSync() throws -> MonitorHistoryArchive {
        let fm = FileManager.default
        if fm.fileExists(atPath: sqliteURL.path) {
            let attrs = try fm.attributesOfItem(atPath: sqliteURL.path)
            let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
            guard size < 32_000_000 else { throw CocoaError(.fileReadCorruptFile) }
            try openDBIfNeeded(createIfMissing: false)
            let loaded = try readArchiveFromDB()
            guard loaded.archive.version == 1, [6, 24, 72].contains(loaded.archive.retentionHours) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            syncedVersion = loaded.archive.version
            syncedRetentionHours = loaded.archive.retentionHours
            syncedRecentSizes = loaded.recentSizes
            syncedMinuteSizes = loaded.minuteSizes
            syncedEventSigs = loaded.eventSigs
            syncedActionSigs = loaded.actionSigs
            return loaded.archive
        }

        // Legacy monitor-history.json path: validate strictly before migrating, never modifying corrupt files.
        guard fm.fileExists(atPath: url.path) else {
            return MonitorHistoryArchive()
        }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size < 32_000_000 else { throw CocoaError(.fileReadCorruptFile) }
        let rawData = try Data(contentsOf: url)
        let decoded = try JSONDecoder().decode(MonitorHistoryArchive.self, from: rawData)
        guard decoded.version == 1, [6, 24, 72].contains(decoded.retentionHours) else {
            throw CocoaError(.fileReadCorruptFile)
        }

        // One-time atomic lossless migration into SQLite3 WAL via a staged temp DB so a mid-migration
        // crash or disk-full error never leaves a half-populated monitor-history.sqlite behind.
        let isSubstantialLegacy = !decoded.recent.isEmpty || !decoded.minuteSamples.isEmpty
            || !decoded.events.isEmpty || !decoded.actions.isEmpty
        if isSubstantialLegacy {
            let backupURL = url.appendingPathExtension("migrated.bak")
            if !fm.fileExists(atPath: backupURL.path) {
                try? fm.copyItem(at: url, to: backupURL)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
            }
            let tmpSQLiteURL = sqliteURL.appendingPathExtension("migrating.tmp")
            let cleanupTemp: () -> Void = {
                for suffix in ["", "-wal", "-shm"] {
                    try? fm.removeItem(atPath: tmpSQLiteURL.path + suffix)
                }
            }
            cleanupTemp()
            let staged = MonitorHistoryStorage(url: url, sqliteURLOverride: tmpSQLiteURL)
            do {
                let bounded = try staged.saveSync(decoded, replacingLegacyStub: false, writeStub: false)
                staged.checkpointSync(truncate: true)
                staged.closeDB()
                // Remove stale WAL/SHM sidecars if any existed before promoting staged DB.
                for suffix in ["-wal", "-shm"] {
                    try? fm.removeItem(atPath: sqliteURL.path + suffix)
                }
                guard Darwin.rename(tmpSQLiteURL.path, sqliteURL.path) == 0 else {
                    throw CocoaError(.fileWriteUnknown)
                }
                cleanupTemp()
                // Open the promoted DB and populate synced* maps so subsequent saves are delta-only.
                try openDBIfNeeded(createIfMissing: false)
                let promoted = try readArchiveFromDB()
                syncedVersion = promoted.archive.version
                syncedRetentionHours = promoted.archive.retentionHours
                syncedRecentSizes = promoted.recentSizes
                syncedMinuteSizes = promoted.minuteSizes
                syncedEventSigs = promoted.eventSigs
                syncedActionSigs = promoted.actionSigs
                writeLegacyStub(version: bounded.version, retentionHours: bounded.retentionHours)
                applyPrivatePermissions()
                return bounded
            } catch {
                staged.closeDB()
                cleanupTemp()
                // Keep legacy JSON intact so the next launch cleanly retries migration.
            }
        }
        return decoded
    }

    private func closeDB() {
        if let db {
            sqlite3_close_v2(db)
            self.db = nil
        }
    }

    private func resetDBFilesAndState() {
        closeDB()
        let fm = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            try? fm.removeItem(atPath: sqliteURL.path + suffix)
        }
        syncedRecentSizes.removeAll(keepingCapacity: false)
        syncedMinuteSizes.removeAll(keepingCapacity: false)
        syncedEventSigs.removeAll(keepingCapacity: false)
        syncedActionSigs.removeAll(keepingCapacity: false)
        syncedVersion = nil
        syncedRetentionHours = nil
        savesSinceMaintenance = 0
    }

    private func checkpointSync(truncate: Bool) {
        guard let db else { return }
        let mode = truncate ? SQLITE_CHECKPOINT_TRUNCATE : SQLITE_CHECKPOINT_PASSIVE
        sqlite3_wal_checkpoint_v2(db, nil, mode, nil, nil)
        _ = sqlite3_exec(db, "PRAGMA incremental_vacuum(64);", nil, nil, nil)
        applyPrivatePermissions()
    }

    private func writeLegacyStub(version: Int, retentionHours: Int) {
        var stub = MonitorHistoryArchive()
        stub.version = version
        stub.retentionHours = retentionHours
        if let stubData = try? JSONEncoder().encode(stub) {
            try? stubData.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            stubWritten = true
        }
    }

    private static func deduplicateFramesKeepingLast(_ frames: [MonitorHistoryFrame]) -> [MonitorHistoryFrame] {
        guard frames.count > 1 else { return frames }
        var lastIndexByTime: [Double: Int] = [:]
        lastIndexByTime.reserveCapacity(frames.count)
        for (i, frame) in frames.enumerated() {
            lastIndexByTime[frame.time.timeIntervalSinceReferenceDate] = i
        }
        if lastIndexByTime.count == frames.count { return frames }
        var result: [MonitorHistoryFrame] = []
        result.reserveCapacity(lastIndexByTime.count)
        for (i, frame) in frames.enumerated() {
            if lastIndexByTime[frame.time.timeIntervalSinceReferenceDate] == i {
                result.append(frame)
            }
        }
        return result
    }

    private static func deduplicateByIDKeepingLast<T: Identifiable>(_ items: [T]) -> [T] where T.ID: Hashable {
        guard items.count > 1 else { return items }
        var lastIndexByID: [T.ID: Int] = [:]
        lastIndexByID.reserveCapacity(items.count)
        for (i, item) in items.enumerated() {
            lastIndexByID[item.id] = i
        }
        if lastIndexByID.count == items.count { return items }
        var result: [T] = []
        result.reserveCapacity(lastIndexByID.count)
        for (i, item) in items.enumerated() {
            if lastIndexByID[item.id] == i {
                result.append(item)
            }
        }
        return result
    }

    private func saveSync(
        _ value: MonitorHistoryArchive,
        replacingLegacyStub: Bool,
        writeStub: Bool = true
    ) throws -> MonitorHistoryArchive {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if replacingLegacyStub {
            resetDBFilesAndState()
        }
        try openDBIfNeeded(createIfMissing: true)

        var bounded = value
        bounded.recent = Self.deduplicateFramesKeepingLast(bounded.recent)
        bounded.minuteSamples = Self.deduplicateFramesKeepingLast(bounded.minuteSamples)
        bounded.events = Self.deduplicateByIDKeepingLast(bounded.events)
        bounded.actions = Self.deduplicateByIDKeepingLast(bounded.actions)

        // Encode ONLY new or changed rows (parallelized for large initial migration batches).
        // Unchanged rows reuse their exact cached rawSize with ZERO JSON encoding or compression!
        var dirtyRecentIndices: [Int] = []
        for (i, frame) in bounded.recent.enumerated() {
            let t = frame.time.timeIntervalSinceReferenceDate
            if let synced = syncedRecentSizes[t], synced.gap == frame.gap {
                continue
            }
            dirtyRecentIndices.append(i)
        }
        var dirtyMinuteIndices: [Int] = []
        for (i, frame) in bounded.minuteSamples.enumerated() {
            let t = frame.time.timeIntervalSinceReferenceDate
            if let synced = syncedMinuteSizes[t], synced.gap == frame.gap {
                continue
            }
            dirtyMinuteIndices.append(i)
        }
        var dirtyEventIndices: [Int] = []
        var eventSigsNow: [EventSignature] = []
        eventSigsNow.reserveCapacity(bounded.events.count)
        for (i, ev) in bounded.events.enumerated() {
            let sig = EventSignature(ev)
            eventSigsNow.append(sig)
            if syncedEventSigs[ev.id]?.sig != sig {
                dirtyEventIndices.append(i)
            }
        }
        var dirtyActionIndices: [Int] = []
        var actionSigsNow: [ActionSignature] = []
        actionSigsNow.reserveCapacity(bounded.actions.count)
        for (i, act) in bounded.actions.enumerated() {
            let sig = ActionSignature(act)
            actionSigsNow.append(sig)
            if syncedActionSigs[act.id]?.sig != sig {
                dirtyActionIndices.append(i)
            }
        }

        let encodedRecentDelta = try Self.encodeBatch(dirtyRecentIndices.map { bounded.recent[$0] })
        let encodedMinuteDelta = try Self.encodeBatch(dirtyMinuteIndices.map { bounded.minuteSamples[$0] })
        let encodedEventDelta = try Self.encodeBatch(dirtyEventIndices.map { bounded.events[$0] })
        let encodedActionDelta = try Self.encodeBatch(dirtyActionIndices.map { bounded.actions[$0] })

        var newRecentByTime: [Double: (gap: Bool, rawSize: Int, blob: Data)] = [:]
        newRecentByTime.reserveCapacity(dirtyRecentIndices.count)
        for (offset, idx) in dirtyRecentIndices.enumerated() {
            let f = bounded.recent[idx]
            let enc = encodedRecentDelta[offset]
            newRecentByTime[f.time.timeIntervalSinceReferenceDate] = (f.gap, enc.rawSize, enc.blob)
        }

        var newMinuteByTime: [Double: (gap: Bool, rawSize: Int, blob: Data)] = [:]
        newMinuteByTime.reserveCapacity(dirtyMinuteIndices.count)
        for (offset, idx) in dirtyMinuteIndices.enumerated() {
            let f = bounded.minuteSamples[idx]
            let enc = encodedMinuteDelta[offset]
            newMinuteByTime[f.time.timeIntervalSinceReferenceDate] = (f.gap, enc.rawSize, enc.blob)
        }

        var newEventByID: [UUID: (time: Double, rawSize: Int, blob: Data)] = [:]
        newEventByID.reserveCapacity(dirtyEventIndices.count)
        for (offset, idx) in dirtyEventIndices.enumerated() {
            let ev = bounded.events[idx]
            let enc = encodedEventDelta[offset]
            newEventByID[ev.id] = (ev.time.timeIntervalSinceReferenceDate, enc.rawSize, enc.blob)
        }

        var newActionByID: [UUID: (time: Double, rawSize: Int, blob: Data)] = [:]
        newActionByID.reserveCapacity(dirtyActionIndices.count)
        for (offset, idx) in dirtyActionIndices.enumerated() {
            let act = bounded.actions[idx]
            let enc = encodedActionDelta[offset]
            newActionByID[act.id] = (act.time.timeIntervalSinceReferenceDate, enc.rawSize, enc.blob)
        }

        // Compute exact logical byte total in O(N) integer additions — zero redundant encoding.
        var logicalBytes = 0
        for f in bounded.recent {
            let t = f.time.timeIntervalSinceReferenceDate
            logicalBytes += newRecentByTime[t]?.rawSize ?? syncedRecentSizes[t]?.rawSize ?? 0
        }
        for f in bounded.minuteSamples {
            let t = f.time.timeIntervalSinceReferenceDate
            logicalBytes += newMinuteByTime[t]?.rawSize ?? syncedMinuteSizes[t]?.rawSize ?? 0
        }
        for ev in bounded.events {
            logicalBytes += newEventByID[ev.id]?.rawSize ?? syncedEventSigs[ev.id]?.rawSize ?? 0
        }
        for act in bounded.actions {
            logicalBytes += newActionByID[act.id]?.rawSize ?? syncedActionSigs[act.id]?.rawSize ?? 0
        }

        // Enforce the exact same 16 MiB logical budget as legacy JSON storage.
        while logicalBytes > 16_000_000 {
            if bounded.events.count > 1 {
                let dropped = bounded.events.removeFirst()
                eventSigsNow.removeFirst()
                let sz = newEventByID.removeValue(forKey: dropped.id)?.rawSize ?? syncedEventSigs[dropped.id]?.rawSize ?? 0
                logicalBytes -= sz
            } else if bounded.actions.count > 1 {
                let dropped = bounded.actions.removeFirst()
                actionSigsNow.removeFirst()
                let sz = newActionByID.removeValue(forKey: dropped.id)?.rawSize ?? syncedActionSigs[dropped.id]?.rawSize ?? 0
                logicalBytes -= sz
            } else if bounded.minuteSamples.count > 60 {
                let dropCount = min(60, bounded.minuteSamples.count - 60)
                for _ in 0..<dropCount {
                    let dropped = bounded.minuteSamples.removeFirst()
                    let t = dropped.time.timeIntervalSinceReferenceDate
                    let sz = newMinuteByTime.removeValue(forKey: t)?.rawSize ?? syncedMinuteSizes[t]?.rawSize ?? 0
                    logicalBytes -= sz
                }
            } else {
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }

        // Build final current key maps after budget eviction.
        var nextRecentSizes: [Double: FrameSyncMeta] = [:]
        nextRecentSizes.reserveCapacity(bounded.recent.count)
        for f in bounded.recent {
            let t = f.time.timeIntervalSinceReferenceDate
            let rawSize = newRecentByTime[t]?.rawSize ?? syncedRecentSizes[t]?.rawSize ?? 0
            nextRecentSizes[t] = FrameSyncMeta(rawSize: rawSize, gap: f.gap)
        }

        var nextMinuteSizes: [Double: FrameSyncMeta] = [:]
        nextMinuteSizes.reserveCapacity(bounded.minuteSamples.count)
        for f in bounded.minuteSamples {
            let t = f.time.timeIntervalSinceReferenceDate
            let rawSize = newMinuteByTime[t]?.rawSize ?? syncedMinuteSizes[t]?.rawSize ?? 0
            nextMinuteSizes[t] = FrameSyncMeta(rawSize: rawSize, gap: f.gap)
        }

        var nextEventSigs: [UUID: (sig: EventSignature, rawSize: Int)] = [:]
        nextEventSigs.reserveCapacity(bounded.events.count)
        for (i, ev) in bounded.events.enumerated() {
            let sz = newEventByID[ev.id]?.rawSize ?? syncedEventSigs[ev.id]?.rawSize ?? 0
            nextEventSigs[ev.id] = (eventSigsNow[i], sz)
        }

        var nextActionSigs: [UUID: (sig: ActionSignature, rawSize: Int)] = [:]
        nextActionSigs.reserveCapacity(bounded.actions.count)
        for (i, act) in bounded.actions.enumerated() {
            let sz = newActionByID[act.id]?.rawSize ?? syncedActionSigs[act.id]?.rawSize ?? 0
            nextActionSigs[act.id] = (actionSigsNow[i], sz)
        }

        let removedRecent = Set(syncedRecentSizes.keys).subtracting(nextRecentSizes.keys)
        let removedMinutes = Set(syncedMinuteSizes.keys).subtracting(nextMinuteSizes.keys)
        let removedEvents = Set(syncedEventSigs.keys).subtracting(nextEventSigs.keys)
        let removedActions = Set(syncedActionSigs.keys).subtracting(nextActionSigs.keys)

        let hasAnyDBChange = syncedVersion != bounded.version
            || syncedRetentionHours != bounded.retentionHours
            || !removedRecent.isEmpty || !newRecentByTime.isEmpty
            || !removedMinutes.isEmpty || !newMinuteByTime.isEmpty
            || !removedEvents.isEmpty || !newEventByID.isEmpty
            || !removedActions.isEmpty || !newActionByID.isEmpty

        guard let db else { throw CocoaError(.fileWriteUnknown) }
        if hasAnyDBChange {
            try exec(db, "BEGIN IMMEDIATE;")
            do {
                if syncedVersion != bounded.version {
                    try upsertMeta(db, key: "version", value: bounded.version)
                }
                if syncedRetentionHours != bounded.retentionHours {
                    try upsertMeta(db, key: "retention_hours", value: bounded.retentionHours)
                }

                if !removedRecent.isEmpty {
                    if nextRecentSizes.isEmpty {
                        try exec(db, "DELETE FROM recent_frames;")
                    } else {
                        try deleteFrameTimes(db, table: "recent_frames", times: removedRecent)
                    }
                }
                if !newRecentByTime.isEmpty {
                    try upsertFramesBatch(db, table: "recent_frames", rows: newRecentByTime)
                }

                if !removedMinutes.isEmpty {
                    if nextMinuteSizes.isEmpty {
                        try exec(db, "DELETE FROM minute_samples;")
                    } else {
                        try deleteFrameTimes(db, table: "minute_samples", times: removedMinutes)
                    }
                }
                if !newMinuteByTime.isEmpty {
                    try upsertFramesBatch(db, table: "minute_samples", rows: newMinuteByTime)
                }

                if !removedEvents.isEmpty {
                    if nextEventSigs.isEmpty {
                        try exec(db, "DELETE FROM events;")
                    } else {
                        try deleteUUIDs(db, table: "events", ids: removedEvents)
                    }
                }
                if !newEventByID.isEmpty {
                    try upsertRecordsBatch(db, table: "events", rows: newEventByID)
                }

                if !removedActions.isEmpty {
                    if nextActionSigs.isEmpty {
                        try exec(db, "DELETE FROM actions;")
                    } else {
                        try deleteUUIDs(db, table: "actions", ids: removedActions)
                    }
                }
                if !newActionByID.isEmpty {
                    try upsertRecordsBatch(db, table: "actions", rows: newActionByID)
                }

                try exec(db, "COMMIT;")
            } catch {
                _ = try? exec(db, "ROLLBACK;")
                throw error
            }

            // Advance in-memory sync cursors ONLY after COMMIT succeeds so a rolled-back
            // transaction never silently drops unsaved mutations from future deltas.
            syncedVersion = bounded.version
            syncedRetentionHours = bounded.retentionHours
            syncedRecentSizes = nextRecentSizes
            syncedMinuteSizes = nextMinuteSizes
            syncedEventSigs = nextEventSigs
            syncedActionSigs = nextActionSigs

            savesSinceMaintenance += 1
            if savesSinceMaintenance >= 20 {
                savesSinceMaintenance = 0
                checkpointSync(truncate: true)
            }
        }

        // Write a tiny valid JSON manifest stub at `url` once (or after explicit clear/migration)
        // so legacy file checks see a valid schema while ongoing 30s saves touch only SQLite WAL.
        if writeStub && (replacingLegacyStub || (!stubWritten && !fm.fileExists(atPath: url.path))) {
            writeLegacyStub(version: bounded.version, retentionHours: bounded.retentionHours)
        }
        applyPrivatePermissions()
        return bounded
    }

    private static func encodeBatch<T: Encodable & Sendable>(_ items: [T]) throws -> [(rawSize: Int, blob: Data)] {
        guard !items.isEmpty else { return [] }
        if items.count < 32 {
            let enc = JSONEncoder()
            return try items.map { item in
                let raw = try enc.encode(item)
                return (raw.count, compressPayload(raw))
            }
        }
        let workers = min(8, max(2, ProcessInfo.processInfo.activeProcessorCount))
        let count = items.count
        let chunkSize = (count + workers - 1) / workers
        var results = [(rawSize: Int, blob: Data)](repeating: (0, Data()), count: count)
        var firstError: Error?
        let errorLock = NSLock()

        results.withUnsafeMutableBufferPointer { outBuf in
            let outBase = outBuf.baseAddress!
            DispatchQueue.concurrentPerform(iterations: workers) { workerIdx in
                let start = workerIdx * chunkSize
                let end = min(count, start + chunkSize)
                guard start < end else { return }
                let enc = JSONEncoder()
                for i in start..<end {
                    do {
                        let raw = try enc.encode(items[i])
                        outBase[i] = (raw.count, compressPayload(raw))
                    } catch {
                        errorLock.lock()
                        if firstError == nil { firstError = error }
                        errorLock.unlock()
                        return
                    }
                }
            }
        }
        if let firstError { throw firstError }
        return results
    }

    private func openDBIfNeeded(createIfMissing: Bool) throws {
        if db != nil { return }
        let flags = createIfMissing
            ? (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX)
            : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX)
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(sqliteURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            throw CocoaError(.fileReadCorruptFile)
        }
        do {
            sqlite3_busy_timeout(handle, 2_000)
            if createIfMissing {
                // Must be set before any tables are created to take effect on fresh databases.
                try exec(handle, "PRAGMA auto_vacuum=INCREMENTAL;")
            }
            try exec(handle, "PRAGMA journal_mode=WAL;")
            try exec(handle, "PRAGMA synchronous=NORMAL;")
            try exec(handle, "PRAGMA temp_store=MEMORY;")
            try exec(handle, "PRAGMA journal_size_limit=4194304;")
            if createIfMissing {
                try exec(handle, """
                    CREATE TABLE IF NOT EXISTS meta (
                        key TEXT PRIMARY KEY,
                        int_val INTEGER NOT NULL
                    );
                    CREATE TABLE IF NOT EXISTS recent_frames (
                        time REAL PRIMARY KEY,
                        gap INTEGER NOT NULL,
                        payload BLOB NOT NULL
                    );
                    CREATE TABLE IF NOT EXISTS minute_samples (
                        time REAL PRIMARY KEY,
                        gap INTEGER NOT NULL,
                        payload BLOB NOT NULL
                    );
                    CREATE TABLE IF NOT EXISTS events (
                        id TEXT PRIMARY KEY,
                        time REAL NOT NULL,
                        payload BLOB NOT NULL
                    );
                    CREATE TABLE IF NOT EXISTS actions (
                        id TEXT PRIMARY KEY,
                        time REAL NOT NULL,
                        payload BLOB NOT NULL
                    );
                    """)
                applyPrivatePermissions()
            }
            // Assign handle only after all PRAGMAs and schema checks succeed.
            db = handle
        } catch {
            sqlite3_close_v2(handle)
            throw error
        }
    }

    private func applyPrivatePermissions() {
        let fm = FileManager.default
        let paths = [sqliteURL.path, sqliteURL.path + "-wal", sqliteURL.path + "-shm"]
        for path in paths where fm.fileExists(atPath: path) {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        }
    }

    private struct LoadedArchive {
        let archive: MonitorHistoryArchive
        let recentSizes: [Double: FrameSyncMeta]
        let minuteSizes: [Double: FrameSyncMeta]
        let eventSigs: [UUID: (sig: EventSignature, rawSize: Int)]
        let actionSigs: [UUID: (sig: ActionSignature, rawSize: Int)]
    }

    private func readArchiveFromDB() throws -> LoadedArchive {
        guard let db else { throw CocoaError(.fileReadCorruptFile) }
        var archive = MonitorHistoryArchive()

        // 1. Read meta
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT key, int_val FROM meta;", -1, &stmt, nil) == SQLITE_OK else {
            throw CocoaError(.fileReadCorruptFile)
        }
        defer { sqlite3_finalize(stmt) }
        var sawVersion = false
        var stepRC: Int32 = SQLITE_ROW
        while true {
            stepRC = sqlite3_step(stmt)
            if stepRC != SQLITE_ROW { break }
            if let keyPtr = sqlite3_column_text(stmt, 0) {
                let key = String(cString: keyPtr)
                let val = Int(sqlite3_column_int64(stmt, 1))
                if key == "version" { archive.version = val; sawVersion = true }
                else if key == "retention_hours" { archive.retentionHours = val }
            }
        }
        guard stepRC == SQLITE_DONE, sawVersion else {
            throw CocoaError(.fileReadCorruptFile)
        }

        let recentRows = try readBlobs(db, sql: "SELECT payload FROM recent_frames ORDER BY time ASC;", as: MonitorHistoryFrame.self)
        let minuteRows = try readBlobs(db, sql: "SELECT payload FROM minute_samples ORDER BY time ASC;", as: MonitorHistoryFrame.self)
        let eventRows = try readBlobs(db, sql: "SELECT payload FROM events ORDER BY time ASC;", as: MonitorHistoryEvent.self)
        let actionRows = try readBlobs(db, sql: "SELECT payload FROM actions ORDER BY time ASC;", as: MonitorActionRecord.self)

        archive.recent = recentRows.map(\.value)
        archive.minuteSamples = minuteRows.map(\.value)
        archive.events = eventRows.map(\.value)
        archive.actions = actionRows.map(\.value)

        var recentSizes: [Double: FrameSyncMeta] = [:]
        recentSizes.reserveCapacity(recentRows.count)
        for row in recentRows {
            recentSizes[row.value.time.timeIntervalSinceReferenceDate] = FrameSyncMeta(rawSize: row.rawSize, gap: row.value.gap)
        }

        var minuteSizes: [Double: FrameSyncMeta] = [:]
        minuteSizes.reserveCapacity(minuteRows.count)
        for row in minuteRows {
            minuteSizes[row.value.time.timeIntervalSinceReferenceDate] = FrameSyncMeta(rawSize: row.rawSize, gap: row.value.gap)
        }

        var eventSigs: [UUID: (sig: EventSignature, rawSize: Int)] = [:]
        eventSigs.reserveCapacity(eventRows.count)
        for row in eventRows { eventSigs[row.value.id] = (EventSignature(row.value), row.rawSize) }

        var actionSigs: [UUID: (sig: ActionSignature, rawSize: Int)] = [:]
        actionSigs.reserveCapacity(actionRows.count)
        for row in actionRows { actionSigs[row.value.id] = (ActionSignature(row.value), row.rawSize) }

        return LoadedArchive(
            archive: archive,
            recentSizes: recentSizes,
            minuteSizes: minuteSizes,
            eventSigs: eventSigs,
            actionSigs: actionSigs
        )
    }

    private func readBlobs<T: Decodable & Sendable>(
        _ db: OpaquePointer,
        sql: String,
        as type: T.Type
    ) throws -> [(value: T, rawSize: Int)] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw CocoaError(.fileReadCorruptFile)
        }
        defer { sqlite3_finalize(stmt) }
        var blobs: [Data] = []
        var stepRC: Int32 = SQLITE_ROW
        while true {
            stepRC = sqlite3_step(stmt)
            if stepRC != SQLITE_ROW { break }
            let bytes = Int(sqlite3_column_bytes(stmt, 0))
            guard bytes > 0, let ptr = sqlite3_column_blob(stmt, 0) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            blobs.append(Data(bytes: ptr, count: bytes))
        }
        guard stepRC == SQLITE_DONE else {
            throw CocoaError(.fileReadCorruptFile)
        }
        guard !blobs.isEmpty else { return [] }

        if blobs.count < 64 {
            let decoder = JSONDecoder()
            return try blobs.map { blob in
                let raw = try Self.decompressPayload(blob)
                return (try decoder.decode(T.self, from: raw), raw.count)
            }
        }

        let workers = min(8, max(2, ProcessInfo.processInfo.activeProcessorCount))
        let count = blobs.count
        let chunkSize = (count + workers - 1) / workers
        var decoded = [(value: T, rawSize: Int)?](repeating: nil, count: count)
        var firstError: Error?
        let errorLock = NSLock()

        decoded.withUnsafeMutableBufferPointer { outBuf in
            let outBase = outBuf.baseAddress!
            DispatchQueue.concurrentPerform(iterations: workers) { workerIdx in
                let start = workerIdx * chunkSize
                let end = min(count, start + chunkSize)
                guard start < end else { return }
                let decoder = JSONDecoder()
                for i in start..<end {
                    do {
                        let raw = try Self.decompressPayload(blobs[i])
                        let val = try decoder.decode(T.self, from: raw)
                        outBase[i] = (val, raw.count)
                    } catch {
                        errorLock.lock()
                        if firstError == nil { firstError = error }
                        errorLock.unlock()
                        return
                    }
                }
            }
        }
        if let firstError { throw firstError }
        var results: [(value: T, rawSize: Int)] = []
        results.reserveCapacity(count)
        for item in decoded {
            guard let item else { throw CocoaError(.fileReadCorruptFile) }
            results.append(item)
        }
        return results
    }

    private func exec(_ db: OpaquePointer, _ sql: String) throws {
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private func upsertMeta(_ db: OpaquePointer, key: String, value: Int) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO meta(key, int_val) VALUES(?, ?);", -1, &stmt, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, sqliteTransient)
        sqlite3_bind_int64(stmt, 2, Int64(value))
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
    }

    private func upsertFramesBatch(
        _ db: OpaquePointer,
        table: String,
        rows: [Double: (gap: Bool, rawSize: Int, blob: Data)]
    ) throws {
        var stmt: OpaquePointer?
        let sql = "INSERT OR REPLACE INTO \(table)(time, gap, payload) VALUES(?, ?, ?);"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { sqlite3_finalize(stmt) }
        for (time, row) in rows {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_double(stmt, 1, time)
            sqlite3_bind_int(stmt, 2, row.gap ? 1 : 0)
            _ = row.blob.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, 3, raw.baseAddress, Int32(raw.count), sqliteTransient)
            }
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    private func deleteFrameTimes(_ db: OpaquePointer, table: String, times: Set<Double>) throws {
        var stmt: OpaquePointer?
        let sql = "DELETE FROM \(table) WHERE time = ?;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { sqlite3_finalize(stmt) }
        for t in times {
            sqlite3_reset(stmt)
            sqlite3_bind_double(stmt, 1, t)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    private func upsertRecordsBatch(
        _ db: OpaquePointer,
        table: String,
        rows: [UUID: (time: Double, rawSize: Int, blob: Data)]
    ) throws {
        var stmt: OpaquePointer?
        let sql = "INSERT OR REPLACE INTO \(table)(id, time, payload) VALUES(?, ?, ?);"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { sqlite3_finalize(stmt) }
        for (id, row) in rows {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, id.uuidString, -1, sqliteTransient)
            sqlite3_bind_double(stmt, 2, row.time)
            _ = row.blob.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, 3, raw.baseAddress, Int32(raw.count), sqliteTransient)
            }
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    private func deleteUUIDs(_ db: OpaquePointer, table: String, ids: Set<UUID>) throws {
        var stmt: OpaquePointer?
        let sql = "DELETE FROM \(table) WHERE id = ?;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { sqlite3_finalize(stmt) }
        for id in ids {
            sqlite3_reset(stmt)
            sqlite3_bind_text(stmt, 1, id.uuidString, -1, sqliteTransient)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    // MARK: - Lossless LZFSE payload compression (1-byte tag: 0 = raw JSON, 1 = LZFSE + 4-byte raw length)

    private static func compressPayload(_ raw: Data) -> Data {
        guard raw.count >= 256 else {
            var out = Data(capacity: 1 + raw.count)
            out.append(0)
            out.append(raw)
            return out
        }
        let dstCap = raw.count
        var dst = Data(count: dstCap)
        let compressedSize: Int = raw.withUnsafeBytes { srcBuf in
            dst.withUnsafeMutableBytes { dstBuf in
                guard let s = srcBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let d = dstBuf.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else { return 0 }
                return compression_encode_buffer(d, dstCap, s, raw.count, nil, COMPRESSION_LZFSE)
            }
        }
        if compressedSize > 0 && compressedSize + 5 < raw.count {
            var out = Data(capacity: 5 + compressedSize)
            out.append(1)
            var origLen = UInt32(raw.count).littleEndian
            withUnsafeBytes(of: &origLen) { out.append(contentsOf: $0) }
            out.append(dst.prefix(compressedSize))
            return out
        }
        var out = Data(capacity: 1 + raw.count)
        out.append(0)
        out.append(raw)
        return out
    }

    private static func decompressPayload(_ blob: Data) throws -> Data {
        guard let tag = blob.first else { throw CocoaError(.fileReadCorruptFile) }
        if tag == 0 {
            return blob.dropFirst()
        }
        guard tag == 1, blob.count > 5 else { throw CocoaError(.fileReadCorruptFile) }
        let lenStart = blob.index(blob.startIndex, offsetBy: 1)
        let lenEnd = blob.index(blob.startIndex, offsetBy: 5)
        let rawLen = Int(UInt32(littleEndian: blob[lenStart..<lenEnd].withUnsafeBytes {
            $0.loadUnaligned(as: UInt32.self)
        }))
        guard rawLen > 0, rawLen <= 32_000_000 else { throw CocoaError(.fileReadCorruptFile) }
        let compressed = blob.dropFirst(5)
        var out = Data(count: rawLen)
        let decodedSize: Int = compressed.withUnsafeBytes { srcBuf in
            out.withUnsafeMutableBytes { dstBuf in
                guard let s = srcBuf.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let d = dstBuf.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else { return 0 }
                return compression_decode_buffer(d, rawLen, s, compressed.count, nil, COMPRESSION_LZFSE)
            }
        }
        guard decodedSize == rawLen else { throw CocoaError(.fileReadCorruptFile) }
        return out
    }
}
