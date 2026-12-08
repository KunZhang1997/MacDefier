// In-process GPU per-process & app-family sampler via IOAccelerator user clients (AppUsage.accumulatedGPUTime).
// Reads the same non-root IOKit registry counters used by macOS Activity Monitor without spawning subprocesses.

import AppKit
import Darwin
import Foundation
import IOKit

public final class GPUProcessSampler: Sampler<GPUProcessSnapshot> {
    struct ClientSample: Equatable, Sendable {
        let entryID: UInt64
        let pid: Int32
        let creatorName: String
        let accumulatedGPUTimeNs: UInt64
    }

    struct ClientsSnapshot: Equatable, Sendable {
        let timestampNs: UInt64
        let acceleratorCount: Int
        let clients: [UInt64: ClientSample]
    }

    struct PerPIDGPUStat: Equatable, Sendable {
        let pid: Int32
        let creatorName: String
        let usage: Double
        let accumulatedSeconds: Double
    }

    struct ResolvedProcess: Sendable {
        let name: String
        let ownerName: String
        let appPath: String?
        let isSystemService: Bool
        let identity: MonitoredProcessIdentity?
        let familyRootPID: Int?
        let familyRootIdentity: MonitoredProcessIdentity?
    }

    public var processLimit: Int
    public var familyLimit: Int

    /// Cold-start measurement window used only on the first read of a sampling session
    /// when no fresh baseline exists yet. Short enough to keep first paint responsive while
    /// spanning ~15+ display frames at 60Hz.
    static let coldStartWindowSeconds: TimeInterval = 0.25

    /// Minimum lifetime GPU execution time (10ms) to retain an otherwise idle (0%) process row.
    static let minimumIdleAccumulatedNs: UInt64 = 10_000_000

    private var previousSnapshot: ClientsSnapshot?
    private let cancelLock = NSLock()
    private var coldStartWaiter: DispatchSemaphore?

    private static let machTimebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        if mach_timebase_info(&info) != KERN_SUCCESS || info.denom == 0 {
            info.numer = 1
            info.denom = 1
        }
        return info
    }()

    public init(
        processLimit: Int = 12,
        familyLimit: Int = 10,
        interval: Int = 3,
        callback: @escaping (GPUProcessSnapshot?) -> Void = { _ in }
    ) {
        self.processLimit = processLimit
        self.familyLimit = familyLimit
        super.init(interval: interval, queueLabel: "com.macdefier.MonitorKit.GPUProcess", callback: callback)
    }

    public override func samplingDidStart() {
        previousSnapshot = nil
    }

    public override func read() {
        guard processLimit > 0 || familyLimit > 0 else {
            publish(GPUProcessSnapshot(processes: [], families: [], sampledAt: Date()))
            return
        }
        guard shouldContinueCurrentRead else { return }

        guard let current = captureClientsSnapshot() else {
            previousSnapshot = nil
            publish(nil)
            return
        }
        guard shouldContinueCurrentRead else { return }

        let baseline: ClientsSnapshot
        let latest: ClientsSnapshot

        if let prev = previousSnapshot,
           current.timestampNs > prev.timestampNs,
           (current.timestampNs - prev.timestampNs) <= 60_000_000_000 {
            baseline = prev
            latest = current
        } else {
            let waiter = DispatchSemaphore(value: 0)
            setColdStartWaiter(waiter)
            _ = waiter.wait(timeout: .now() + Self.coldStartWindowSeconds)
            clearColdStartWaiter(waiter)
            guard shouldContinueCurrentRead else { return }
            guard let second = captureClientsSnapshot(), second.timestampNs > current.timestampNs else {
                previousSnapshot = current
                publish(nil)
                return
            }
            baseline = current
            latest = second
        }

        previousSnapshot = latest
        let stats = Self.computePerPIDUsage(baseline: baseline, latest: latest)
        guard shouldContinueCurrentRead else { return }

        let runningAppsByPath = Self.runningRegularAppsByBundlePath()
        let snapshot = Self.buildSnapshot(
            stats: stats,
            processLimit: processLimit,
            familyLimit: familyLimit,
            sampledAt: Date()
        ) { pid, creatorName in
            Self.resolveProcess(pid: pid, creatorName: creatorName, runningAppsByPath: runningAppsByPath)
        }
        guard shouldContinueCurrentRead else { return }
        publish(snapshot)
    }

    public override func cancelCurrentRead() {
        cancelLock.lock()
        let waiter = coldStartWaiter
        cancelLock.unlock()
        waiter?.signal()
    }

    private func setColdStartWaiter(_ waiter: DispatchSemaphore) {
        cancelLock.lock()
        coldStartWaiter = waiter
        cancelLock.unlock()
    }

    private func clearColdStartWaiter(_ waiter: DispatchSemaphore) {
        cancelLock.lock()
        if coldStartWaiter === waiter {
            coldStartWaiter = nil
        }
        cancelLock.unlock()
    }

    // MARK: - IOKit capture

    private static func currentUptimeNanoseconds() -> UInt64 {
        let ticks = mach_absolute_time()
        if machTimebase.numer == machTimebase.denom {
            return ticks
        }
        let product = ticks.multipliedFullWidth(by: UInt64(machTimebase.numer))
        return UInt64(machTimebase.denom).dividingFullWidth(product).quotient
    }

    private func captureClientsSnapshot() -> ClientsSnapshot? {
        var accIter: io_iterator_t = 0
        let matchResult = IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOAccelerator"),
            &accIter
        )
        guard matchResult == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(accIter) }

        var acceleratorCount = 0
        var clients: [UInt64: ClientSample] = [:]

        while case let accelerator = IOIteratorNext(accIter), accelerator != 0 {
            defer { IOObjectRelease(accelerator) }
            guard shouldContinueCurrentRead else { return nil }
            acceleratorCount += 1

            var childIter: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &childIter) == KERN_SUCCESS else {
                continue
            }
            defer { IOObjectRelease(childIter) }

            while case let child = IOIteratorNext(childIter), child != 0 {
                defer { IOObjectRelease(child) }
                guard shouldContinueCurrentRead else { return nil }

                var entryID: UInt64 = 0
                guard IORegistryEntryGetRegistryEntryID(child, &entryID) == KERN_SUCCESS else { continue }

                // Targeted single-property fetches avoid deep-copying entire IOKit user-client dictionaries
                // across 50-300+ clients every 3 seconds.
                guard let rawCreator = IORegistryEntryCreateCFProperty(
                    child, "IOUserClientCreator" as CFString, kCFAllocatorDefault, 0
                )?.takeRetainedValue() as? String,
                      let parsedCreator = Self.parseUserClientCreator(rawCreator)
                else {
                    continue
                }

                let appUsage = IORegistryEntryCreateCFProperty(
                    child, "AppUsage" as CFString, kCFAllocatorDefault, 0
                )?.takeRetainedValue()
                let accumulatedNs = Self.parseAccumulatedGPUTimeNs(from: appUsage.map { ["AppUsage": $0] } ?? [:])
                clients[entryID] = ClientSample(
                    entryID: entryID,
                    pid: parsedCreator.pid,
                    creatorName: parsedCreator.name,
                    accumulatedGPUTimeNs: accumulatedNs
                )
            }
        }

        guard acceleratorCount > 0 else { return nil }
        return ClientsSnapshot(
            timestampNs: Self.currentUptimeNanoseconds(),
            acceleratorCount: acceleratorCount,
            clients: clients
        )
    }

    // MARK: - Pure parsing & aggregation (unit-testable)

    static func parseUserClientCreator(_ raw: String) -> (pid: Int32, name: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("pid ") else { return nil }
        let rest = trimmed.dropFirst(4)
        guard let commaIdx = rest.firstIndex(of: ",") else { return nil }
        let pidStr = rest[..<commaIdx].trimmingCharacters(in: .whitespaces)
        guard let pid = Int32(pidStr), pid > 0 else { return nil }
        let name = rest[rest.index(after: commaIdx)...].trimmingCharacters(in: .whitespacesAndNewlines)
        return (pid: pid, name: name.isEmpty ? "pid \(pid)" : name)
    }

    static func parseAccumulatedGPUTimeNs(from properties: [String: Any]) -> UInt64 {
        guard let appUsage = properties["AppUsage"] as? [Any] else { return 0 }
        var total: UInt64 = 0
        for entry in appUsage {
            guard let dict = entry as? [String: Any],
                  let raw = dict["accumulatedGPUTime"]
            else { continue }
            if let num = raw as? NSNumber {
                if CFGetTypeID(num) == CFBooleanGetTypeID() { continue }
                let val = num.int64Value
                if val > 0 {
                    total = total &+ UInt64(val)
                }
            }
        }
        return total
    }

    static func computePerPIDUsage(
        baseline: ClientsSnapshot,
        latest: ClientsSnapshot
    ) -> [PerPIDGPUStat] {
        guard latest.timestampNs > baseline.timestampNs else { return [] }
        let wallNs = latest.timestampNs - baseline.timestampNs
        guard wallNs > 0 else { return [] }

        struct Agg {
            var creatorName: String
            var deltaNs: UInt64 = 0
            var totalNs: UInt64 = 0
        }

        var byPID: [Int32: Agg] = [:]
        for (entryID, cur) in latest.clients {
            let deltaNs: UInt64
            if let prev = baseline.clients[entryID], prev.pid == cur.pid {
                deltaNs = cur.accumulatedGPUTimeNs >= prev.accumulatedGPUTimeNs
                    ? (cur.accumulatedGPUTimeNs - prev.accumulatedGPUTimeNs)
                    : 0
            } else {
                // Brand-new GPU client created during this sampling window.
                deltaNs = min(cur.accumulatedGPUTimeNs, wallNs)
            }

            if var existing = byPID[cur.pid] {
                existing.deltaNs = existing.deltaNs &+ deltaNs
                existing.totalNs = existing.totalNs &+ cur.accumulatedGPUTimeNs
                if existing.creatorName.isEmpty || existing.creatorName.hasPrefix("pid ") {
                    existing.creatorName = cur.creatorName
                }
                byPID[cur.pid] = existing
            } else {
                byPID[cur.pid] = Agg(
                    creatorName: cur.creatorName,
                    deltaNs: deltaNs,
                    totalNs: cur.accumulatedGPUTimeNs
                )
            }
        }

        let maxPct = 100.0 * Double(max(1, latest.acceleratorCount))
        var result: [PerPIDGPUStat] = []
        result.reserveCapacity(byPID.count)

        for (pid, agg) in byPID {
            if agg.deltaNs == 0 && agg.totalNs < minimumIdleAccumulatedNs {
                continue
            }
            let pct = min(maxPct, max(0, (Double(agg.deltaNs) / Double(wallNs)) * 100.0))
            let totalSeconds = Double(agg.totalNs) / 1_000_000_000.0
            result.append(PerPIDGPUStat(
                pid: pid,
                creatorName: agg.creatorName,
                usage: pct,
                accumulatedSeconds: totalSeconds
            ))
        }

        result.sort { lhs, rhs in
            if lhs.usage != rhs.usage { return lhs.usage > rhs.usage }
            if lhs.accumulatedSeconds != rhs.accumulatedSeconds {
                return lhs.accumulatedSeconds > rhs.accumulatedSeconds
            }
            return lhs.pid < rhs.pid
        }
        return result
    }

    static func buildSnapshot(
        stats: [PerPIDGPUStat],
        processLimit: Int,
        familyLimit: Int,
        sampledAt: Date,
        resolver: (Int32, String) -> ResolvedProcess
    ) -> GPUProcessSnapshot {
        var processes: [GPUProcessUsage] = []
        processes.reserveCapacity(stats.count)

        struct FamilyBucket {
            let id: String
            let name: String
            var count: Int = 0
            var usage: Double = 0
            var accumulatedSeconds: Double = 0
            var rootPID: Int?
            var rootIdentity: MonitoredProcessIdentity?
            var hasExplicitAppRoot: Bool = false
            var appPath: String?
            var isSystemService: Bool
            var oldestStartSeconds: UInt64?
        }

        var familiesByID: [String: FamilyBucket] = [:]

        for stat in stats {
            let resolved = resolver(stat.pid, stat.creatorName)
            let item = GPUProcessUsage(
                pid: Int(stat.pid),
                name: resolved.name,
                ownerName: resolved.ownerName,
                usage: stat.usage,
                accumulatedSeconds: stat.accumulatedSeconds,
                appPath: resolved.appPath,
                isSystemService: resolved.isSystemService,
                identity: resolved.identity
            )
            processes.append(item)

            let familyID: String
            if let appPath = resolved.appPath, !appPath.isEmpty {
                familyID = "app:\(appPath)"
            } else if resolved.isSystemService {
                familyID = "sys:\(resolved.ownerName)"
            } else {
                familyID = "proc:\(resolved.ownerName):\(stat.pid)"
            }

            let candidateStart: UInt64? = {
                let starts = [resolved.identity?.startSeconds, resolved.familyRootIdentity?.startSeconds]
                    .compactMap { $0 }
                    .filter { $0 > 0 }
                return starts.min()
            }()

            if var bucket = familiesByID[familyID] {
                bucket.count += 1
                bucket.usage += stat.usage
                bucket.accumulatedSeconds += stat.accumulatedSeconds
                if let candidateStart {
                    if let existing = bucket.oldestStartSeconds {
                        if candidateStart < existing { bucket.oldestStartSeconds = candidateStart }
                    } else {
                        bucket.oldestStartSeconds = candidateStart
                    }
                }
                if !bucket.hasExplicitAppRoot, let explicitPID = resolved.familyRootPID {
                    bucket.rootPID = explicitPID
                    bucket.rootIdentity = resolved.familyRootIdentity
                    bucket.hasExplicitAppRoot = true
                }
                familiesByID[familyID] = bucket
            } else {
                let explicitPID = resolved.familyRootPID
                familiesByID[familyID] = FamilyBucket(
                    id: familyID,
                    name: resolved.ownerName,
                    count: 1,
                    usage: stat.usage,
                    accumulatedSeconds: stat.accumulatedSeconds,
                    rootPID: explicitPID ?? Int(stat.pid),
                    rootIdentity: explicitPID != nil ? resolved.familyRootIdentity : resolved.identity,
                    hasExplicitAppRoot: explicitPID != nil,
                    appPath: resolved.appPath,
                    isSystemService: resolved.isSystemService,
                    oldestStartSeconds: candidateStart
                )
            }
        }

        processes.sort { lhs, rhs in
            if lhs.usage != rhs.usage { return lhs.usage > rhs.usage }
            if lhs.accumulatedSeconds != rhs.accumulatedSeconds {
                return lhs.accumulatedSeconds > rhs.accumulatedSeconds
            }
            return lhs.pid < rhs.pid
        }

        var families = familiesByID.values.map { b in
            GPUAppFamilyUsage(
                id: b.id,
                name: b.name,
                processCount: b.count,
                usage: b.usage,
                accumulatedSeconds: b.accumulatedSeconds,
                rootPID: b.rootPID,
                rootIdentity: b.rootIdentity,
                appPath: b.appPath,
                isSystemService: b.isSystemService,
                oldestStartSeconds: b.oldestStartSeconds
            )
        }
        families.sort { lhs, rhs in
            if lhs.usage != rhs.usage { return lhs.usage > rhs.usage }
            if lhs.accumulatedSeconds != rhs.accumulatedSeconds {
                return lhs.accumulatedSeconds > rhs.accumulatedSeconds
            }
            return lhs.id < rhs.id
        }

        return GPUProcessSnapshot(
            processes: processLimit > 0 ? Array(processes.prefix(processLimit)) : [],
            families: familyLimit > 0 ? Array(families.prefix(familyLimit)) : [],
            sampledAt: sampledAt
        )
    }

    // MARK: - Live process resolution

    private static func runningRegularAppsByBundlePath() -> [String: (pid: Int32, name: String?)] {
        var map: [String: (pid: Int32, name: String?)] = [:]
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let path = app.bundleURL?.resolvingSymlinksInPath().path else { continue }
            if map[path] == nil {
                map[path] = (pid: app.processIdentifier, name: app.localizedName)
            }
        }
        return map
    }

    private static func resolveProcess(
        pid: Int32,
        creatorName: String,
        runningAppsByPath: [String: (pid: Int32, name: String?)]
    ) -> ResolvedProcess {
        if let identity = MonitoredProcessIdentity.read(pid: pid) {
            let appPath = identity.appPath
            let runningRoot = appPath.flatMap { runningAppsByPath[$0] }
            let ownerName = resolvedAppDisplayName(
                appPath: appPath,
                runningLocalizedName: runningRoot?.name ?? NSRunningApplication(processIdentifier: pid)?.localizedName,
                fallback: identity.ownerName
            )
            let execLeaf = URL(fileURLWithPath: identity.executable).lastPathComponent
            let processName: String
            if appPath != nil, !execLeaf.isEmpty, execLeaf != ownerName, execLeaf.localizedCaseInsensitiveContains("helper") {
                processName = execLeaf
            } else {
                processName = ownerName
            }
            let isSys = isSystemPath(identity.executable, bundleID: identity.bundleID, appPath: appPath)
            let rootPID = runningRoot.map { Int($0.pid) }
            let rootIdentity = runningRoot.flatMap { MonitoredProcessIdentity.read(pid: $0.pid) }
            return ResolvedProcess(
                name: processName,
                ownerName: ownerName,
                appPath: appPath,
                isSystemService: isSys,
                identity: identity,
                familyRootPID: rootPID,
                familyRootIdentity: rootIdentity
            )
        }

        // Cross-UID processes (such as `_windowserver` WindowServer) cannot be read by
        // `proc_pidinfo(PROC_PIDTBSDINFO)`, but `proc_pidpath` still resolves their full binary path.
        var pathBuf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        if proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count)) > 0 {
            let rawPath = String(cString: pathBuf)
            let execPath = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().path
            let parts = URL(fileURLWithPath: execPath).pathComponents
            let appPath = parts.firstIndex(where: { $0.hasSuffix(".app") }).map {
                NSString.path(withComponents: Array(parts.prefix($0 + 1)))
            }
            let bundle = appPath.flatMap { Bundle(path: $0) }
            let execLeaf = URL(fileURLWithPath: execPath).lastPathComponent
            let ownerName = resolvedAppDisplayName(
                appPath: appPath,
                runningLocalizedName: appPath.flatMap { runningAppsByPath[$0]?.name },
                fallback: execLeaf.isEmpty ? creatorName : execLeaf
            )
            let processName = (!execLeaf.isEmpty && execLeaf != ownerName && execLeaf.localizedCaseInsensitiveContains("helper"))
                ? execLeaf
                : ownerName
            let isSys = isSystemPath(execPath, bundleID: bundle?.bundleIdentifier, appPath: appPath)
            let runningRoot = appPath.flatMap { runningAppsByPath[$0] }
            let rootPID = runningRoot.map { Int($0.pid) }
            let rootIdentity = runningRoot.flatMap { MonitoredProcessIdentity.read(pid: $0.pid) }
            return ResolvedProcess(
                name: processName,
                ownerName: ownerName,
                appPath: appPath,
                isSystemService: isSys,
                identity: nil,
                familyRootPID: rootPID,
                familyRootIdentity: rootIdentity
            )
        }

        let cleanName = creatorName.isEmpty ? "pid \(pid)" : creatorName
        let isSys = cleanName == "WindowServer" || cleanName == "loginwindow"
        return ResolvedProcess(
            name: cleanName,
            ownerName: cleanName,
            appPath: nil,
            isSystemService: isSys,
            identity: nil,
            familyRootPID: nil,
            familyRootIdentity: nil
        )
    }

    private static func resolvedAppDisplayName(
        appPath: String?,
        runningLocalizedName: String?,
        fallback: String
    ) -> String {
        if let localized = runningLocalizedName, !localized.isEmpty {
            return localized
        }
        if let appPath, let bundle = Bundle(path: appPath) {
            if let disp = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, !disp.isEmpty {
                return disp
            }
            if let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String, !name.isEmpty {
                return name
            }
        }
        return fallback
    }

    private static func isSystemPath(_ executable: String, bundleID: String?, appPath: String?) -> Bool {
        if executable.hasPrefix("/System/")
            || executable.hasPrefix("/usr/libexec/")
            || executable.hasPrefix("/usr/sbin/")
            || executable.hasPrefix("/sbin/") {
            return true
        }
        if let bid = bundleID, bid.hasPrefix("com.apple."), appPath != "/Applications/Xcode.app" {
            return true
        }
        return false
    }
}
