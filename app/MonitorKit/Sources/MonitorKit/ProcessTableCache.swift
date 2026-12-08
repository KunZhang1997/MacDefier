// Unified single-pass Darwin process table and lifetime metadata cache.
// Replaces four redundant full-table sweeps across CPU, RAM, DiskActivity, and ProcessFamily.

import Darwin
import Foundation

struct ProcessRunKey: Hashable, Sendable {
    let pid: Int32
    let startSeconds: UInt64
    let startMicroseconds: UInt64
}

struct ProcessTableEntry: Sendable {
    let pid: Int32
    let ppid: Int32
    let uid: uid_t
    let startSeconds: UInt64
    let startMicroseconds: UInt64
    let startAbstime: UInt64
    let hasRUsage: Bool
    let cpuTicks: UInt64
    let footprintBytes: Double
    let diskReadBytes: UInt64
    let diskWriteBytes: UInt64
    let fallbackName: String

    var runKey: ProcessRunKey {
        ProcessRunKey(pid: pid, startSeconds: startSeconds, startMicroseconds: startMicroseconds)
    }
}

struct ProcessTableSnapshot: Sendable {
    let machTicks: UInt64
    let uptime: Double
    let capturedAt: Date
    let entries: [ProcessTableEntry]
    let readableRUsageCount: Int
    let unavailableRUsageCount: Int
}

struct BundleMetadata: Sendable {
    let bundleID: String?
    let mainExecutablePath: String?
    let displayName: String
}

struct ResolvedExecutableMeta: Sendable {
    let resolvedExecutable: String
    let appPath: String?
    let simulatorAppPath: String?
    let bundleID: String?
    let ownerName: String
    let ownerRegistryGeneration: UInt64
}

enum ProcessMetadataCache {
    private struct CachedStart {
        let startSeconds: UInt64
        let startMicroseconds: UInt64
        let startAbstime: UInt64
        let fallbackName: String
    }

    private struct CachedBundle {
        let expiresAt: Double
        let meta: BundleMetadata
    }

    private struct CachedPath {
        let expiresAt: Double
        let meta: ResolvedExecutableMeta
    }

    private struct CachedArgs {
        let rawPath: String
        let args: [String]
    }

    private static let lock = NSLock()
    private static var startCache: [Int32: CachedStart] = [:]
    private static var pathCache: [String: CachedPath] = [:]
    private static var bundleCache: [String: CachedBundle] = [:]
    private static var argvCache: [ProcessRunKey: CachedArgs] = [:]
    private static var ownerGeneration: UInt64 = 1

    static func bumpOwnerRegistryGeneration() {
        lock.lock()
        ownerGeneration &+= 1
        lock.unlock()
    }

    static func currentOwnerRegistryGeneration() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return ownerGeneration
    }

    /// Fast POSIX realpath canonicalizer matching macOS `URL.resolvingSymlinksInPath().path`.
    static func canonicalPath(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let resolved: String? = raw.withCString { cstr in
            guard Darwin.realpath(cstr, &buf) != nil else { return nil }
            return String(cString: buf)
        }
        if let resolved {
            return stripSystemPrivatePrefix(resolved)
        }
        return URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
    }

    private static func stripSystemPrivatePrefix(_ path: String) -> String {
        if path == "/private/tmp" || path.hasPrefix("/private/tmp/")
            || path == "/private/etc" || path.hasPrefix("/private/etc/")
            || path == "/private/var/folders" || path.hasPrefix("/private/var/folders/") {
            return String(path.dropFirst("/private".count))
        }
        return path
    }

    static func bundleMetadata(for appPath: String) -> BundleMetadata {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if let cached = bundleCache[appPath], now < cached.expiresAt {
            lock.unlock()
            return cached.meta
        }
        lock.unlock()

        let bundle = Bundle(path: appPath)
        let bundleID = bundle?.bundleIdentifier
        let mainExec = bundle?.executableURL.map { canonicalPath($0.path) }
        let displayName: String = {
            if let disp = bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, !disp.isEmpty {
                return disp
            }
            if let name = bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String, !name.isEmpty {
                return name
            }
            return lastPathComponentDeletingExtension(appPath)
        }()
        let meta = BundleMetadata(bundleID: bundleID, mainExecutablePath: mainExec, displayName: displayName)

        lock.lock()
        if bundleCache.count > 512 {
            bundleCache = bundleCache.filter { $0.value.expiresAt > now }
        }
        bundleCache[appPath] = CachedBundle(expiresAt: now + 60.0, meta: meta)
        lock.unlock()
        return meta
    }

    static func resolveExecutable(rawPath: String) -> ResolvedExecutableMeta {
        let gen = currentOwnerRegistryGeneration()
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if let cached = pathCache[rawPath],
           cached.meta.ownerRegistryGeneration == gen,
           now < cached.expiresAt {
            lock.unlock()
            return cached.meta
        }
        lock.unlock()

        let resolved = canonicalPath(rawPath)
        let appPath = extractOuterAppPath(from: resolved)
        let simAppPath = extractSimulatorHostAppPath(from: resolved)
        let bundleMeta = appPath.map { bundleMetadata(for: $0) }
        let ownerName = appPath.map { lastPathComponentDeletingExtension($0) }
            ?? ProcessOwnerRegistry.owner(for: resolved)
            ?? lastPathComponent(resolved)

        let meta = ResolvedExecutableMeta(
            resolvedExecutable: resolved,
            appPath: appPath,
            simulatorAppPath: simAppPath,
            bundleID: bundleMeta?.bundleID,
            ownerName: ownerName,
            ownerRegistryGeneration: gen
        )

        lock.lock()
        if pathCache.count > 4096 {
            pathCache = pathCache.filter { $0.value.expiresAt > now }
            if pathCache.count > 4096 {
                pathCache.removeAll(keepingCapacity: true)
            }
        }
        pathCache[rawPath] = CachedPath(expiresAt: now + 60.0, meta: meta)
        lock.unlock()
        return meta
    }

    /// Cached argv lookup for read-only subprocess classification (ProcessFamilyInspector).
    /// Termination primitives must call `BrowserAutomationClassifier.readProcessArguments(pid:)` live.
    static func cachedArguments(for key: ProcessRunKey, rawPath: String) -> [String] {
        lock.lock()
        if let cached = argvCache[key], cached.rawPath == rawPath {
            lock.unlock()
            return cached.args
        }
        lock.unlock()

        guard let args = BrowserAutomationClassifier.readProcessArguments(pid: key.pid), !args.isEmpty else {
            // Never permanently negative-cache transient KERN_PROCARGS2 failures (e.g. ENOMEM/race).
            return []
        }
        lock.lock()
        if argvCache.count > 2048 {
            argvCache.removeAll(keepingCapacity: true)
        }
        argvCache[key] = CachedArgs(rawPath: rawPath, args: args)
        lock.unlock()
        return args
    }

    fileprivate static func cachedStart(for pid: Int32) -> (startSeconds: UInt64, startMicroseconds: UInt64, startAbstime: UInt64, fallbackName: String)? {
        lock.lock()
        defer { lock.unlock() }
        guard let c = startCache[pid] else { return nil }
        return (c.startSeconds, c.startMicroseconds, c.startAbstime, c.fallbackName)
    }

    fileprivate static func storeStart(
        pid: Int32,
        startSeconds: UInt64,
        startMicroseconds: UInt64,
        startAbstime: UInt64,
        fallbackName: String
    ) {
        lock.lock()
        startCache[pid] = CachedStart(
            startSeconds: startSeconds,
            startMicroseconds: startMicroseconds,
            startAbstime: startAbstime,
            fallbackName: fallbackName
        )
        lock.unlock()
    }

    fileprivate static func pruneDeadProcesses(livePIDs: Set<Int32>, liveKeys: Set<ProcessRunKey>) {
        lock.lock()
        if startCache.count > livePIDs.count + 64 {
            startCache = startCache.filter { livePIDs.contains($0.key) }
        }
        if !argvCache.isEmpty {
            argvCache = argvCache.filter { liveKeys.contains($0.key) }
        }
        lock.unlock()
    }

    static func readRawProcessPath(pid: Int32, buffer: inout [UInt8]) -> String? {
        let len = buffer.withUnsafeMutableBytes { raw in
            proc_pidpath(pid, raw.baseAddress, UInt32(raw.count))
        }
        guard len > 0, Int(len) <= buffer.count else { return nil }
        return String(decoding: buffer[0..<Int(len)], as: UTF8.self)
    }

    static func extractOuterAppPath(from path: String) -> String? {
        guard path.contains(".app") else { return nil }
        var searchStart = path.startIndex
        while let range = path.range(of: ".app", range: searchStart..<path.endIndex) {
            let after = range.upperBound
            if after == path.endIndex || path[after] == "/" {
                return String(path[path.startIndex..<after])
            }
            searchStart = after
        }
        return nil
    }

    static func extractSimulatorHostAppPath(from path: String) -> String? {
        guard path.hasSuffix("/Applications/Simulator.app/Contents/MacOS/Simulator")
            || path.contains("/Applications/Simulator.app/Contents/")
        else {
            return nil
        }
        if let range = path.range(of: "/Simulator.app", options: .backwards) {
            return String(path[path.startIndex..<range.upperBound])
        }
        return nil
    }

    static func lastPathComponent(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        var end = path.endIndex
        while end > path.startIndex && path[path.index(before: end)] == "/" {
            end = path.index(before: end)
        }
        if end == path.startIndex { return "/" }
        if let slash = path[path.startIndex..<end].lastIndex(of: "/") {
            return String(path[path.index(after: slash)..<end])
        }
        return String(path[path.startIndex..<end])
    }

    static func lastPathComponentDeletingExtension(_ path: String) -> String {
        let leaf = lastPathComponent(path)
        if let dot = leaf.lastIndex(of: "."), dot > leaf.startIndex {
            return String(leaf[leaf.startIndex..<dot])
        }
        return leaf
    }
}

enum ProcessTableCache {
    private static let stateLock = NSLock()
    private static var latestSnapshot: ProcessTableSnapshot?
    private static var inFlightGroup: DispatchGroup?
    private static var inFlightStartUptime: Double = 0

    /// Returns a recent shared snapshot if within `maxAge` and strictly newer than optional
    /// monotonicity floors, or captures a single-pass snapshot with single-flight coalescing.
    static func recentOrCapture(
        maxAge: TimeInterval,
        newerThanMachTicks: UInt64? = nil,
        newerThanUptime: Double? = nil,
        shouldContinue: (() -> Bool)? = nil
    ) -> ProcessTableSnapshot? {
        func satisfiesMonotonicity(_ snap: ProcessTableSnapshot) -> Bool {
            if let floorTicks = newerThanMachTicks, snap.machTicks <= floorTicks { return false }
            if let floorUptime = newerThanUptime, snap.uptime <= floorUptime { return false }
            return true
        }

        let nowUptime = ProcessInfo.processInfo.systemUptime
        stateLock.lock()
        if maxAge > 0, let latest = latestSnapshot,
           nowUptime - latest.uptime <= maxAge,
           satisfiesMonotonicity(latest) {
            stateLock.unlock()
            return latest
        }
        if let group = inFlightGroup, maxAge > 0, nowUptime - inFlightStartUptime <= maxAge {
            stateLock.unlock()
            // Poll in short slices so sampler stop/pause interrupts waiters promptly.
            let deadline = ProcessInfo.processInfo.systemUptime + 2.0
            while group.wait(timeout: .now() + .milliseconds(50)) == .timedOut {
                if let shouldContinue, !shouldContinue() { return nil }
                if ProcessInfo.processInfo.systemUptime >= deadline { break }
            }
            if let shouldContinue, !shouldContinue() { return nil }
            stateLock.lock()
            let updated = latestSnapshot
            stateLock.unlock()
            if let updated,
               ProcessInfo.processInfo.systemUptime - updated.uptime <= maxAge,
               satisfiesMonotonicity(updated) {
                return updated
            }
            return captureFresh(shouldContinue: shouldContinue)
        }
        let group = DispatchGroup()
        group.enter()
        inFlightGroup = group
        inFlightStartUptime = nowUptime
        stateLock.unlock()

        let result = performCapture(shouldContinue: shouldContinue)
        stateLock.lock()
        if let result {
            if latestSnapshot == nil || result.machTicks > latestSnapshot!.machTicks {
                latestSnapshot = result
            }
        }
        if inFlightGroup === group {
            inFlightGroup = nil
        }
        stateLock.unlock()
        group.leave()
        return result
    }

    static func captureFresh(shouldContinue: (() -> Bool)? = nil) -> ProcessTableSnapshot? {
        let result = performCapture(shouldContinue: shouldContinue)
        if let result {
            stateLock.lock()
            if latestSnapshot == nil || result.machTicks > latestSnapshot!.machTicks {
                latestSnapshot = result
            }
            stateLock.unlock()
        }
        return result
    }

    private static func fetchAllKInfoProcs() -> [kinfo_proc]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        let stride = MemoryLayout<kinfo_proc>.stride
        for attempt in 0..<3 {
            var size = 0
            guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
            // Add headroom for processes spawned between size query and fetch.
            let headroom = 64 * (1 << attempt)
            let capacity = (size / stride) + headroom
            var procs = [kinfo_proc](repeating: kinfo_proc(), count: capacity)
            var actualBytes = capacity * stride
            let rc = procs.withUnsafeMutableBytes { raw in
                sysctl(&mib, 3, raw.baseAddress, &actualBytes, nil, 0)
            }
            if rc == 0, actualBytes >= stride {
                let count = min(actualBytes / stride, procs.count)
                if count < procs.count {
                    procs.removeSubrange(count..<procs.count)
                }
                return procs
            }
            if errno != ENOMEM {
                return nil
            }
        }
        return nil
    }

    private static func performCapture(shouldContinue: (() -> Bool)?) -> ProcessTableSnapshot? {
        guard let procs = fetchAllKInfoProcs(), !procs.isEmpty else { return nil }
        let machTicks = mach_absolute_time()
        let uptime = ProcessInfo.processInfo.systemUptime
        let capturedAt = Date()

        var entries: [ProcessTableEntry] = []
        entries.reserveCapacity(procs.count)
        var livePIDs = Set<Int32>()
        livePIDs.reserveCapacity(procs.count)
        var liveKeys = Set<ProcessRunKey>()
        liveKeys.reserveCapacity(procs.count)
        var readableCount = 0
        var unavailableCount = 0

        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)

        for kp in procs {
            if let shouldContinue, !shouldContinue() { return nil }
            let pid = kp.kp_proc.p_pid
            guard pid > 0 else { continue }
            guard kp.kp_proc.p_starttime.tv_sec >= 0, kp.kp_proc.p_starttime.tv_usec >= 0 else { continue }
            let startSec = UInt64(kp.kp_proc.p_starttime.tv_sec)
            let startUsec = UInt64(kp.kp_proc.p_starttime.tv_usec)
            let ppid = kp.kp_eproc.e_ppid
            let uid = kp.kp_eproc.e_ucred.cr_uid

            livePIDs.insert(pid)
            let key = ProcessRunKey(pid: pid, startSeconds: startSec, startMicroseconds: startUsec)
            liveKeys.insert(key)

            var usage = rusage_info_current()
            let rrc = withUnsafeMutablePointer(to: &usage) { ptr in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                    proc_pid_rusage(pid, RUSAGE_INFO_CURRENT, rebound)
                }
            }

            if rrc == 0 {
                let abstime = usage.ri_proc_start_abstime
                let fallbackName: String
                if let cached = ProcessMetadataCache.cachedStart(for: pid),
                   cached.startSeconds == startSec,
                   cached.startMicroseconds == startUsec,
                   cached.startAbstime == abstime {
                    fallbackName = cached.fallbackName
                } else {
                    // First sighting (or PID reuse): verify once via PROC_PIDTBSDINFO that rusage
                    // matches the exact process incarnation and record the longer pbi_name.
                    var bsd = proc_bsdinfo()
                    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, bsdSize) == bsdSize,
                          bsd.pbi_start_tvsec == startSec,
                          bsd.pbi_start_tvusec == startUsec
                    else {
                        unavailableCount += 1
                        continue
                    }
                    fallbackName = fallbackNameFromBSD(bsd)
                    ProcessMetadataCache.storeStart(
                        pid: pid,
                        startSeconds: startSec,
                        startMicroseconds: startUsec,
                        startAbstime: abstime,
                        fallbackName: fallbackName
                    )
                }
                readableCount += 1
                entries.append(ProcessTableEntry(
                    pid: pid,
                    ppid: ppid,
                    uid: uid,
                    startSeconds: startSec,
                    startMicroseconds: startUsec,
                    startAbstime: abstime,
                    hasRUsage: true,
                    cpuTicks: usage.ri_user_time &+ usage.ri_system_time,
                    footprintBytes: Double(usage.ri_phys_footprint),
                    diskReadBytes: usage.ri_diskio_bytesread,
                    diskWriteBytes: usage.ri_diskio_byteswritten,
                    fallbackName: fallbackName
                ))
            } else {
                unavailableCount += 1
                let fallbackName: String
                if let cached = ProcessMetadataCache.cachedStart(for: pid),
                   cached.startSeconds == startSec,
                   cached.startMicroseconds == startUsec {
                    fallbackName = cached.fallbackName
                } else {
                    fallbackName = safeTupleString(kp.kp_proc.p_comm) ?? "pid \(pid)"
                }
                entries.append(ProcessTableEntry(
                    pid: pid,
                    ppid: ppid,
                    uid: uid,
                    startSeconds: startSec,
                    startMicroseconds: startUsec,
                    startAbstime: 0,
                    hasRUsage: false,
                    cpuTicks: 0,
                    footprintBytes: 0,
                    diskReadBytes: 0,
                    diskWriteBytes: 0,
                    fallbackName: fallbackName
                ))
            }
        }

        ProcessMetadataCache.pruneDeadProcesses(livePIDs: livePIDs, liveKeys: liveKeys)
        return ProcessTableSnapshot(
            machTicks: machTicks,
            uptime: uptime,
            capturedAt: capturedAt,
            entries: entries,
            readableRUsageCount: readableCount,
            unavailableRUsageCount: unavailableCount
        )
    }

    private static func fallbackNameFromBSD(_ bsd: proc_bsdinfo) -> String {
        if let name = safeTupleString(bsd.pbi_name), !name.isEmpty { return name }
        if let comm = safeTupleString(bsd.pbi_comm), !comm.isEmpty { return comm }
        return "pid \(bsd.pbi_pid)"
    }

    static func safeTupleString<T>(_ tuple: T) -> String? {
        withUnsafeBytes(of: tuple) { raw in
            let prefix = raw.prefix { $0 != 0 }
            guard !prefix.isEmpty else { return nil }
            return String(decoding: prefix, as: UTF8.self)
        }
    }
}
