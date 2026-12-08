// In-process Darwin process CPU & RAM samplers via proc_listallpids + proc_pid_rusage.
// Eliminates periodic /usr/bin/top and /bin/ps subprocesses.

import AppKit
import Darwin
import Foundation

private final class ProcessOutputBox: @unchecked Sendable {
    let lock = NSLock()
    var data: Data?
}

private enum DarwinProcessInspector {
    static let machTimebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        if mach_timebase_info(&info) != KERN_SUCCESS || info.denom == 0 {
            info.numer = 1
            info.denom = 1
        }
        return info
    }()

    static func machTicksToNanoseconds(_ ticks: UInt64) -> Double {
        Double(ticks) * Double(machTimebase.numer) / Double(machTimebase.denom)
    }

    static func readBSDInfo(pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let expected = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, expected) == expected else {
            return nil
        }
        return info
    }

    static func makeTopProcess(
        key: ProcessRunKey,
        fallbackName: String,
        usage: Double
    ) -> TopProcess? {
        if let identity = MonitoredProcessIdentity.read(pid: key.pid) {
            guard identity.startSeconds == key.startSeconds,
                  identity.startMicroseconds == key.startMicroseconds
            else {
                return nil
            }
            var name = identity.ownerName
            if let app = NSRunningApplication(processIdentifier: key.pid),
               let localized = app.localizedName,
               !localized.isEmpty {
                name = localized
            }
            if (identity.executable.contains("com.apple.Virtua") || fallbackName.contains("com.apple.Virtua")),
               name.contains("Docker") {
                name = "Docker"
            }
            return TopProcess(pid: Int(key.pid), name: name, usage: usage, identity: identity)
        }

        // Fallback when proc_pidpath is unavailable for a process that still matches its BSD start time.
        guard let currentBSD = readBSDInfo(pid: key.pid),
              currentBSD.pbi_start_tvsec == key.startSeconds,
              currentBSD.pbi_start_tvusec == key.startMicroseconds
        else {
            return nil
        }
        var name = fallbackName
        if let app = NSRunningApplication(processIdentifier: key.pid),
           let localized = app.localizedName,
           !localized.isEmpty {
            name = localized
        }
        if fallbackName.contains("com.apple.Virtua"), name.contains("Docker") {
            name = "Docker"
        }
        return TopProcess(pid: Int(key.pid), name: name, usage: usage, identity: nil)
    }
}

public struct ProcessTelemetrySample: Equatable, Sendable {
    public var cpuPercent: Double
    public var cumulativeCPUSeconds: Double
    public var diskReadBytesPerSec: Double
    public var diskWriteBytesPerSec: Double
    public var footprintBytes: Double
    public var lifetimeDiskWriteBytes: UInt64

    public init(
        cpuPercent: Double,
        cumulativeCPUSeconds: Double,
        diskReadBytesPerSec: Double,
        diskWriteBytesPerSec: Double,
        footprintBytes: Double,
        lifetimeDiskWriteBytes: UInt64 = 0
    ) {
        self.cpuPercent = cpuPercent
        self.cumulativeCPUSeconds = cumulativeCPUSeconds
        self.diskReadBytesPerSec = diskReadBytesPerSec
        self.diskWriteBytesPerSec = diskWriteBytesPerSec
        self.footprintBytes = footprintBytes
        self.lifetimeDiskWriteBytes = lifetimeDiskWriteBytes
    }
}

public final class CPUProcessSampler: Sampler<[TopProcess]> {
    private struct ProcessRUsagePoint {
        let cpuTicks: UInt64
        let diskReadBytes: UInt64
        let diskWriteBytes: UInt64
        let footprintBytes: Double
        let fallbackName: String
    }

    private struct CPUSnapshot {
        let machTicks: UInt64
        let ticksByProcess: [ProcessRunKey: ProcessRUsagePoint]
    }

    public var limit: Int
    private var previousSnapshot: CPUSnapshot?
    private let cancelLock = NSLock()
    private var coldStartWaiter: DispatchSemaphore?

    private static let latestCPULock = NSLock()
    private static var latestCPUByRunID: (at: Date, map: [String: Double])?
    private static var latestTelemetryByRunID: (at: Date, map: [String: ProcessTelemetrySample])?

    public static func recentPerProcessCPU(maxAge: TimeInterval = 20) -> [String: Double] {
        latestCPULock.lock()
        defer { latestCPULock.unlock() }
        guard let cached = latestCPUByRunID, Date().timeIntervalSince(cached.at) <= maxAge else {
            return [:]
        }
        return cached.map
    }

    public static func recentPerProcessTelemetrySnapshot(
        maxAge: TimeInterval = 20
    ) -> (sampledAt: Date, map: [String: ProcessTelemetrySample])? {
        latestCPULock.lock()
        defer { latestCPULock.unlock() }
        guard let cached = latestTelemetryByRunID else { return nil }
        let age = Date().timeIntervalSince(cached.at)
        guard age >= 0, age <= maxAge else { return nil }
        return (cached.at, cached.map)
    }

    public static func recentPerProcessTelemetry(maxAge: TimeInterval = 20) -> [String: ProcessTelemetrySample] {
        recentPerProcessTelemetrySnapshot(maxAge: maxAge)?.map ?? [:]
    }

    /// Cold-start measurement window used only on the very first read of a sampling session
    /// when no prior tick baseline exists yet. Subsequent ticks are single-pass delta reads.
    static let coldStartWindowSeconds: TimeInterval = 0.12

    public init(limit: Int = 8, interval: Int = 2, callback: @escaping ([TopProcess]?) -> Void = { _ in }) {
        self.limit = limit
        super.init(interval: interval, queueLabel: "com.macdefier.MonitorKit.CPUProcess", callback: callback)
    }

    public override func samplingDidStart() {
        previousSnapshot = nil
    }

    public override func read() {
        guard limit > 0 else {
            publish([])
            return
        }
        guard shouldContinueCurrentRead else { return }

        guard let current = captureSnapshot(allowCoalesce: previousSnapshot != nil) else {
            publish(nil)
            return
        }
        guard shouldContinueCurrentRead else { return }

        let baseline: CPUSnapshot
        let latest: CPUSnapshot

        if let prev = previousSnapshot,
           current.machTicks > prev.machTicks,
           DarwinProcessInspector.machTicksToNanoseconds(current.machTicks - prev.machTicks) <= 60_000_000_000 {
            baseline = prev
            latest = current
        } else {
            // Cold start (or stale baseline after long pause): take a short second in-process snapshot
            // so the very first publication already carries accurate CPU% without spawning /bin/ps.
            let waiter = DispatchSemaphore(value: 0)
            setColdStartWaiter(waiter)
            _ = waiter.wait(timeout: .now() + Self.coldStartWindowSeconds)
            clearColdStartWaiter(waiter)
            guard shouldContinueCurrentRead else { return }
            guard let second = captureSnapshot(allowCoalesce: false), second.machTicks > current.machTicks else {
                previousSnapshot = current
                publish(nil)
                return
            }
            baseline = current
            latest = second
        }

        previousSnapshot = latest
        let wallNs = DarwinProcessInspector.machTicksToNanoseconds(latest.machTicks - baseline.machTicks)
        guard wallNs > 0 else {
            publish([])
            return
        }

        var candidates: [(key: ProcessRunKey, fallbackName: String, usage: Double)] = []
        candidates.reserveCapacity(latest.ticksByProcess.count)
        var perRunMap: [String: Double] = [:]
        perRunMap.reserveCapacity(latest.ticksByProcess.count)
        var telemetryMap: [String: ProcessTelemetrySample] = [:]
        telemetryMap.reserveCapacity(min(latest.ticksByProcess.count, 128))
        let wallSeconds = wallNs / 1_000_000_000.0
        for (key, entry) in latest.ticksByProcess {
            guard let prevEntry = baseline.ticksByProcess[key],
                  entry.cpuTicks >= prevEntry.cpuTicks
            else {
                continue
            }
            let deltaTicks = entry.cpuTicks - prevEntry.cpuTicks
            let cpuNs = DarwinProcessInspector.machTicksToNanoseconds(deltaTicks)
            let pct = max(0, (cpuNs / wallNs) * 100.0)
            if pct >= 0.05 {
                let runID = "\(key.pid):\(key.startSeconds):\(key.startMicroseconds)"
                perRunMap[runID] = pct
                let cumulativeSeconds = DarwinProcessInspector.machTicksToNanoseconds(entry.cpuTicks) / 1_000_000_000.0
                let deltaRead = entry.diskReadBytes >= prevEntry.diskReadBytes ? entry.diskReadBytes - prevEntry.diskReadBytes : 0
                let deltaWrite = entry.diskWriteBytes >= prevEntry.diskWriteBytes ? entry.diskWriteBytes - prevEntry.diskWriteBytes : 0
                telemetryMap[runID] = ProcessTelemetrySample(
                    cpuPercent: pct,
                    cumulativeCPUSeconds: cumulativeSeconds,
                    diskReadBytesPerSec: wallSeconds > 0 ? Double(deltaRead) / wallSeconds : 0,
                    diskWriteBytesPerSec: wallSeconds > 0 ? Double(deltaWrite) / wallSeconds : 0,
                    footprintBytes: entry.footprintBytes,
                    lifetimeDiskWriteBytes: entry.diskWriteBytes
                )
            }
            candidates.append((key: key, fallbackName: entry.fallbackName, usage: pct))
        }
        let sampledNow = Date()
        Self.latestCPULock.lock()
        Self.latestCPUByRunID = (sampledNow, perRunMap)
        Self.latestTelemetryByRunID = (sampledNow, telemetryMap)
        Self.latestCPULock.unlock()

        candidates.sort {
            if $0.usage != $1.usage { return $0.usage > $1.usage }
            return $0.key.pid < $1.key.pid
        }

        var processes: [TopProcess] = []
        processes.reserveCapacity(min(limit, candidates.count))
        for candidate in candidates {
            guard shouldContinueCurrentRead else { return }
            if let top = DarwinProcessInspector.makeTopProcess(
                key: candidate.key,
                fallbackName: candidate.fallbackName,
                usage: candidate.usage
            ) {
                processes.append(top)
                if processes.count >= limit {
                    break
                }
            }
        }
        publish(processes)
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

    private func captureSnapshot(allowCoalesce: Bool) -> CPUSnapshot? {
        let table: ProcessTableSnapshot?
        if allowCoalesce {
            table = ProcessTableCache.recentOrCapture(
                maxAge: 0.25,
                newerThanMachTicks: previousSnapshot?.machTicks
            ) { [weak self] in
                self?.shouldContinueCurrentRead ?? false
            }
        } else {
            table = ProcessTableCache.captureFresh { [weak self] in
                self?.shouldContinueCurrentRead ?? false
            }
        }
        guard let table else { return nil }
        var map: [ProcessRunKey: ProcessRUsagePoint] = [:]
        map.reserveCapacity(table.readableRUsageCount)

        for entry in table.entries where entry.hasRUsage {
            map[entry.runKey] = ProcessRUsagePoint(
                cpuTicks: entry.cpuTicks,
                diskReadBytes: entry.diskReadBytes,
                diskWriteBytes: entry.diskWriteBytes,
                footprintBytes: entry.footprintBytes,
                fallbackName: entry.fallbackName
            )
        }
        return CPUSnapshot(machTicks: table.machTicks, ticksByProcess: map)
    }
}

public final class RAMProcessSampler: Sampler<[TopProcess]> {
    public var limit: Int

    public init(limit: Int = 8, interval: Int = 3, callback: @escaping ([TopProcess]?) -> Void = { _ in }) {
        self.limit = limit
        super.init(interval: interval, queueLabel: "com.macdefier.MonitorKit.RAMProcess", callback: callback)
    }

    public override func read() {
        guard limit > 0 else {
            publish([])
            return
        }
        guard shouldContinueCurrentRead else { return }

        guard let table = ProcessTableCache.recentOrCapture(maxAge: 1.5, shouldContinue: { [weak self] in
            self?.shouldContinueCurrentRead ?? false
        }) else {
            publish(nil)
            return
        }

        var candidates: [(key: ProcessRunKey, fallbackName: String, usage: Double)] = []
        candidates.reserveCapacity(table.readableRUsageCount)
        for entry in table.entries where entry.hasRUsage {
            candidates.append((
                key: entry.runKey,
                fallbackName: entry.fallbackName,
                usage: entry.footprintBytes
            ))
        }

        guard shouldContinueCurrentRead else { return }
        candidates.sort {
            if $0.usage != $1.usage { return $0.usage > $1.usage }
            return $0.key.pid < $1.key.pid
        }

        var processes: [TopProcess] = []
        processes.reserveCapacity(min(limit, candidates.count))
        for candidate in candidates {
            guard shouldContinueCurrentRead else { return }
            if let top = DarwinProcessInspector.makeTopProcess(
                key: candidate.key,
                fallbackName: candidate.fallbackName,
                usage: candidate.usage
            ) {
                processes.append(top)
                if processes.count >= limit {
                    break
                }
            }
        }
        publish(processes)
    }
}

/// Draining concurrently prevents an unexpected amount of output from filling the pipe before exit.
func readProcessOutput(
    from handle: FileHandle,
    process: Process,
    timeout: TimeInterval
) -> Data? {
    let output = ProcessOutputBox()
    let drain = DispatchGroup()
    drain.enter()
    DispatchQueue.global(qos: .utility).async {
        defer { drain.leave() }
        // Use the throwing API and keep ownership of the handle in this closure.
        // The caller may time out and return while this read is still draining;
        // closing the handle from the caller used to raise an Objective-C
        // NSFileHandle exception here and abort the whole app.
        do {
            let data = try handle.readToEnd() ?? Data()
            output.lock.lock()
            output.data = data
            output.lock.unlock()
        } catch {
            output.lock.lock()
            output.data = nil
            output.lock.unlock()
        }
    }

    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    defer { process.terminationHandler = nil }

    if process.isRunning, timeout > 0 {
        _ = exited.wait(timeout: .now() + timeout)
    }
    guard !process.isRunning else {
        process.terminate()
        // EOF is independent of process exit: a child can close stdout and
        // continue running, including after ignoring SIGTERM. Always bound its
        // termination grace period and escalate based on process liveness.
        if process.isRunning {
            _ = exited.wait(timeout: .now() + 0.5)
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            _ = exited.wait(timeout: .now() + 0.2)
        }
        _ = drain.wait(timeout: .now() + 0.5)
        return nil
    }

    guard drain.wait(timeout: .now() + 0.5) == .success else { return nil }
    output.lock.lock()
    let result = output.data
    output.lock.unlock()
    return process.terminationStatus == 0 ? result : nil
}
