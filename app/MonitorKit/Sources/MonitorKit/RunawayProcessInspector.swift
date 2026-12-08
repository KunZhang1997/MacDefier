import AppKit
import Darwin
import Foundation

public enum RunawayProcessRole: String, Codable, Equatable, Sendable {
    /// Electron / Chromium sandboxed renderer helper (`--type=renderer`).
    /// Safe to terminate individually without quitting the host application.
    case rendererHelper
    /// Electron / Chromium sandboxed GPU helper (`--type=gpu-process`).
    /// Safe to reset individually — host app automatically respawns a fresh GPU process without closing windows.
    case gpuHelper
    /// Automated or headless browser root process.
    case automatedBrowser
    /// Standalone third-party regular GUI application.
    case userApp
    /// Other user-owned helper, daemon, or CLI process (e.g. local model runner or stuck background script).
    case cliOrHelper
}

public enum RunawayRemediationKind: String, Codable, Equatable, Sendable {
    case resetGPUProcess
    case terminateRendererSubprocess
    case terminateAutomatedBrowser
    case quitApplication
    case terminateBackgroundProcess
    case inspectOnly
}

public struct RunawayThresholds: Equatable, Sendable {
    public var minLiveCPUPercent: Double
    public var minCumulativeCPUSeconds: Double
    public var minElapsedSeconds: Double
    /// Fraction of lifetime spent pegged on a CPU core (`cumulativeCPU / elapsed`) for immediate cold-start detection.
    public var minLifetimeBurnRatioForColdStart: Double
    /// Continuous live high-CPU duration required when lifetime burn ratio is lower (e.g. an old tab that just froze).
    public var minSustainedObservedSeconds: Double
    /// Heavy lifetime CPU threshold that lowers the live observation requirement once confirmed continuously pinned.
    public var heavyLifetimeCPUSeconds: Double
    public var minObservedSecondsWithHeavyLifetimeBurn: Double
    /// Maximum combined disk read+write rate (bytes/sec) still treated as low-output idle burn.
    public var maxIdleDiskBytesPerSec: Double
    /// Maximum GPU usage (%) still treated as non-GPU idle burn (excludes active LLM/3D/video GPU workloads).
    public var maxIdleGPUPercent: Double
    /// Minimum live GPU% for an Electron/Chromium `--type=gpu-process` helper to be considered GPU-pegged.
    public var minLiveGPUPercent: Double
    /// Cumulative Metal GPU time (seconds) for immediate cold-start GPU runaway detection on `--type=gpu-process`.
    public var minCumulativeGPUSeconds: Double
    /// Continuous high-GPU duration (seconds) to flag a newly spawned/respawned `--type=gpu-process` stuck in a render loop.
    public var minSustainedHighGPUSeconds: Double

    public static let `default` = RunawayThresholds(
        minLiveCPUPercent: 80.0,
        minCumulativeCPUSeconds: 600.0,
        minElapsedSeconds: 600.0,
        minLifetimeBurnRatioForColdStart: 0.55,
        minSustainedObservedSeconds: 600.0,
        heavyLifetimeCPUSeconds: 1800.0,
        minObservedSecondsWithHeavyLifetimeBurn: 60.0,
        maxIdleDiskBytesPerSec: 65_536.0,
        maxIdleGPUPercent: 20.0,
        minLiveGPUPercent: 75.0,
        minCumulativeGPUSeconds: 300.0,
        minSustainedHighGPUSeconds: 45.0
    )

    public init(
        minLiveCPUPercent: Double = 80.0,
        minCumulativeCPUSeconds: Double = 600.0,
        minElapsedSeconds: Double = 600.0,
        minLifetimeBurnRatioForColdStart: Double = 0.55,
        minSustainedObservedSeconds: Double = 600.0,
        heavyLifetimeCPUSeconds: Double = 1800.0,
        minObservedSecondsWithHeavyLifetimeBurn: Double = 60.0,
        maxIdleDiskBytesPerSec: Double = 65_536.0,
        maxIdleGPUPercent: Double = 20.0,
        minLiveGPUPercent: Double = 75.0,
        minCumulativeGPUSeconds: Double = 300.0,
        minSustainedHighGPUSeconds: Double = 45.0
    ) {
        self.minLiveCPUPercent = minLiveCPUPercent
        self.minCumulativeCPUSeconds = minCumulativeCPUSeconds
        self.minElapsedSeconds = minElapsedSeconds
        self.minLifetimeBurnRatioForColdStart = minLifetimeBurnRatioForColdStart
        self.minSustainedObservedSeconds = minSustainedObservedSeconds
        self.heavyLifetimeCPUSeconds = heavyLifetimeCPUSeconds
        self.minObservedSecondsWithHeavyLifetimeBurn = minObservedSecondsWithHeavyLifetimeBurn
        self.maxIdleDiskBytesPerSec = maxIdleDiskBytesPerSec
        self.maxIdleGPUPercent = maxIdleGPUPercent
        self.minLiveGPUPercent = minLiveGPUPercent
        self.minCumulativeGPUSeconds = minCumulativeGPUSeconds
        self.minSustainedHighGPUSeconds = minSustainedHighGPUSeconds
    }
}

public struct RunawayProcessFinding: Codable, Equatable, Sendable, Identifiable {
    public var id: String { identity.id }
    public var identity: MonitoredProcessIdentity
    public var appName: String
    public var role: RunawayProcessRole
    public var remediation: RunawayRemediationKind
    public var cpuUsage: Double
    public var cumulativeCPUSeconds: Double
    public var gpuUsage: Double
    public var cumulativeGPUSeconds: Double
    public var elapsedSeconds: Double
    public var footprintBytes: Double
    public var diskReadBytesPerSec: Double
    public var diskWriteBytesPerSec: Double
    public var averageCoreBurnRatio: Double
    public var observedHighSeconds: Double
    public var hostRootPID: Int?
    public var hostRootIdentity: MonitoredProcessIdentity?

    public var diskTotalBytesPerSec: Double {
        diskReadBytesPerSec + diskWriteBytesPerSec
    }

    public init(
        identity: MonitoredProcessIdentity,
        appName: String,
        role: RunawayProcessRole,
        remediation: RunawayRemediationKind,
        cpuUsage: Double,
        cumulativeCPUSeconds: Double,
        gpuUsage: Double = 0,
        cumulativeGPUSeconds: Double = 0,
        elapsedSeconds: Double,
        footprintBytes: Double,
        diskReadBytesPerSec: Double,
        diskWriteBytesPerSec: Double,
        averageCoreBurnRatio: Double,
        observedHighSeconds: Double = 0,
        hostRootPID: Int? = nil,
        hostRootIdentity: MonitoredProcessIdentity? = nil
    ) {
        self.identity = identity
        self.appName = appName
        self.role = role
        self.remediation = remediation
        self.cpuUsage = cpuUsage
        self.cumulativeCPUSeconds = cumulativeCPUSeconds
        self.gpuUsage = gpuUsage
        self.cumulativeGPUSeconds = cumulativeGPUSeconds
        self.elapsedSeconds = elapsedSeconds
        self.footprintBytes = footprintBytes
        self.diskReadBytesPerSec = diskReadBytesPerSec
        self.diskWriteBytesPerSec = diskWriteBytesPerSec
        self.averageCoreBurnRatio = averageCoreBurnRatio
        self.observedHighSeconds = observedHighSeconds
        self.hostRootPID = hostRootPID
        self.hostRootIdentity = hostRootIdentity
    }
}

public struct RunawayProcessCandidateInput: Equatable, Sendable {
    public var pid: Int32
    public var uid: uid_t
    public var currentPID: Int32
    public var currentUID: uid_t
    public var executablePath: String
    public var appPath: String?
    public var bundleID: String?
    public var mainExecutablePath: String?
    public var arguments: [String]
    public var isRegularUserApp: Bool
    public var isAutomatedBrowser: Bool
    public var cpuUsage: Double
    public var cumulativeCPUSeconds: Double
    public var elapsedSeconds: Double
    public var diskReadBytesPerSec: Double
    public var diskWriteBytesPerSec: Double
    public var gpuUsage: Double
    public var cumulativeGPUSeconds: Double
    public var observedHighSeconds: Double
    public var observedHighGPUSeconds: Double

    public init(
        pid: Int32,
        uid: uid_t,
        currentPID: Int32,
        currentUID: uid_t,
        executablePath: String,
        appPath: String?,
        bundleID: String?,
        mainExecutablePath: String?,
        arguments: [String],
        isRegularUserApp: Bool,
        isAutomatedBrowser: Bool,
        cpuUsage: Double,
        cumulativeCPUSeconds: Double,
        elapsedSeconds: Double,
        diskReadBytesPerSec: Double,
        diskWriteBytesPerSec: Double,
        gpuUsage: Double = 0,
        cumulativeGPUSeconds: Double = 0,
        observedHighSeconds: Double = 0,
        observedHighGPUSeconds: Double = 0
    ) {
        self.pid = pid
        self.uid = uid
        self.currentPID = currentPID
        self.currentUID = currentUID
        self.executablePath = executablePath
        self.appPath = appPath
        self.bundleID = bundleID
        self.mainExecutablePath = mainExecutablePath
        self.arguments = arguments
        self.isRegularUserApp = isRegularUserApp
        self.isAutomatedBrowser = isAutomatedBrowser
        self.cpuUsage = cpuUsage
        self.cumulativeCPUSeconds = cumulativeCPUSeconds
        self.elapsedSeconds = elapsedSeconds
        self.diskReadBytesPerSec = diskReadBytesPerSec
        self.diskWriteBytesPerSec = diskWriteBytesPerSec
        self.gpuUsage = gpuUsage
        self.cumulativeGPUSeconds = cumulativeGPUSeconds
        self.observedHighSeconds = observedHighSeconds
        self.observedHighGPUSeconds = observedHighGPUSeconds
    }
}

public struct RunawayClassificationResult: Equatable, Sendable {
    public var role: RunawayProcessRole
    public var remediation: RunawayRemediationKind
    public var burnRatio: Double
}

/// Pure, deterministic classifier for sustained high-CPU, low-output runaway processes.
public enum RunawayProcessClassifier {
    public static func isSystemOrSelf(
        executablePath: String,
        appPath: String?,
        bundleID: String?,
        uid: uid_t,
        currentUID: uid_t,
        pid: Int32,
        currentPID: Int32
    ) -> Bool {
        if pid <= 1 || pid == currentPID || uid != currentUID {
            return true
        }
        if executablePath.hasPrefix("/System/")
            || executablePath.hasPrefix("/usr/libexec/")
            || executablePath.hasPrefix("/sbin/")
            || executablePath.hasPrefix("/usr/sbin/") {
            return true
        }
        if let appPath, appPath.hasPrefix("/System/") {
            return true
        }
        if let bid = bundleID?.lowercased() {
            if bid.hasPrefix("com.apple.")
                || bid == "com.macdefier.app"
                || bid.hasPrefix("com.macdefier.") {
                return true
            }
        }
        return false
    }

    /// Strict fail-closed check for Electron / Chromium sandboxed renderer helper subprocesses.
    /// Rejects missing main executable metadata, main executables, paths outside `appPath/Contents/`,
    /// GPU processes, utilities, crash handlers, and Apple/MacDefier bundles.
    public static func isRendererHelper(
        executablePath: String,
        appPath: String?,
        bundleID: String?,
        mainExecutablePath: String?,
        arguments: [String]
    ) -> Bool {
        isTypedElectronHelper(
            expectedTypeFlag: "--type=renderer",
            executablePath: executablePath,
            appPath: appPath,
            bundleID: bundleID,
            mainExecutablePath: mainExecutablePath,
            arguments: arguments
        )
    }

    /// Strict fail-closed check for Electron / Chromium sandboxed GPU helper subprocesses (`--type=gpu-process`).
    public static func isGPUHelper(
        executablePath: String,
        appPath: String?,
        bundleID: String?,
        mainExecutablePath: String?,
        arguments: [String]
    ) -> Bool {
        isTypedElectronHelper(
            expectedTypeFlag: "--type=gpu-process",
            executablePath: executablePath,
            appPath: appPath,
            bundleID: bundleID,
            mainExecutablePath: mainExecutablePath,
            arguments: arguments
        )
    }

    private static func isTypedElectronHelper(
        expectedTypeFlag: String,
        executablePath: String,
        appPath: String?,
        bundleID: String?,
        mainExecutablePath: String?,
        arguments: [String]
    ) -> Bool {
        guard let appPath, !appPath.isEmpty, !appPath.hasPrefix("/System/") else { return false }
        if let bid = bundleID?.lowercased(),
           bid.hasPrefix("com.apple.") || bid == "com.macdefier.app" || bid.hasPrefix("com.macdefier.") {
            return false
        }
        guard let mainExec = mainExecutablePath, !mainExec.isEmpty, executablePath != mainExec else {
            return false
        }
        let contentsPrefix = appPath.hasSuffix("/") ? appPath + "Contents/" : appPath + "/Contents/"
        guard executablePath.hasPrefix(contentsPrefix) else { return false }
        guard executablePath.contains("Helper") else { return false }
        let typeFlags = arguments.filter { $0.hasPrefix("--type=") }
        return typeFlags == [expectedTypeFlag]
    }

    /// Safe eligibility gate for user-confirmed termination of third-party user-owned background processes
    /// (such as local model runners like `llama-server`, app helpers, or user CLI workers).
    /// Strictly blocks root/other users, Apple/system binaries, `/bin`, `/usr/bin`, and MacDefier itself.
    public static func isSafeUserBackgroundProcess(
        executablePath: String,
        appPath: String?,
        bundleID: String?,
        uid: uid_t,
        currentUID: uid_t,
        pid: Int32,
        currentPID: Int32
    ) -> Bool {
        guard !executablePath.isEmpty else { return false }
        guard !isSystemOrSelf(
            executablePath: executablePath,
            appPath: appPath,
            bundleID: bundleID,
            uid: uid,
            currentUID: currentUID,
            pid: pid,
            currentPID: currentPID
        ) else {
            return false
        }
        if executablePath.hasPrefix("/bin/") || executablePath.hasPrefix("/usr/bin/") {
            return false
        }
        return true
    }

    public static func evaluate(
        _ input: RunawayProcessCandidateInput,
        thresholds: RunawayThresholds = .default
    ) -> RunawayClassificationResult? {
        guard !isSystemOrSelf(
            executablePath: input.executablePath,
            appPath: input.appPath,
            bundleID: input.bundleID,
            uid: input.uid,
            currentUID: input.currentUID,
            pid: input.pid,
            currentPID: input.currentPID
        ) else {
            return nil
        }

        guard input.cpuUsage.isFinite, input.cpuUsage >= 0,
              input.cumulativeCPUSeconds.isFinite, input.cumulativeCPUSeconds >= 0,
              input.elapsedSeconds.isFinite, input.elapsedSeconds >= 0,
              input.diskReadBytesPerSec.isFinite, input.diskReadBytesPerSec >= 0,
              input.diskWriteBytesPerSec.isFinite, input.diskWriteBytesPerSec >= 0,
              input.gpuUsage.isFinite, input.gpuUsage >= 0,
              input.cumulativeGPUSeconds.isFinite, input.cumulativeGPUSeconds >= 0
        else {
            return nil
        }

        let burnRatio = input.elapsedSeconds > 0 ? (input.cumulativeCPUSeconds / input.elapsedSeconds) : 0

        // Path 1: Electron / Chromium `--type=gpu-process` pinned on GPU (even if CPU < 80%).
        if isGPUHelper(
            executablePath: input.executablePath,
            appPath: input.appPath,
            bundleID: input.bundleID,
            mainExecutablePath: input.mainExecutablePath,
            arguments: input.arguments
        ),
           input.gpuUsage >= thresholds.minLiveGPUPercent,
           (input.cumulativeGPUSeconds >= thresholds.minCumulativeGPUSeconds
               || input.observedHighGPUSeconds >= thresholds.minSustainedHighGPUSeconds) {
            return RunawayClassificationResult(
                role: .gpuHelper,
                remediation: .resetGPUProcess,
                burnRatio: burnRatio
            )
        }

        // Path 2: Sustained high-CPU, near-zero disk/GPU idle-burn processes.
        guard input.cpuUsage >= thresholds.minLiveCPUPercent else {
            return nil
        }

        // Active disk I/O or GPU workloads are doing real work, not zero-output idle spinning.
        if (input.diskReadBytesPerSec + input.diskWriteBytesPerSec) >= thresholds.maxIdleDiskBytesPerSec {
            return nil
        }
        if input.gpuUsage >= thresholds.maxIdleGPUPercent {
            return nil
        }

        let qualifiesColdStart = input.cumulativeCPUSeconds >= thresholds.minCumulativeCPUSeconds
            && input.elapsedSeconds >= thresholds.minElapsedSeconds
            && burnRatio >= thresholds.minLifetimeBurnRatioForColdStart
        let qualifiesHeavySustained = input.cumulativeCPUSeconds >= thresholds.heavyLifetimeCPUSeconds
            && input.observedHighSeconds >= thresholds.minObservedSecondsWithHeavyLifetimeBurn
        let qualifiesContinuousObserved = input.observedHighSeconds >= thresholds.minSustainedObservedSeconds

        guard qualifiesColdStart || qualifiesHeavySustained || qualifiesContinuousObserved else {
            return nil
        }

        if isRendererHelper(
            executablePath: input.executablePath,
            appPath: input.appPath,
            bundleID: input.bundleID,
            mainExecutablePath: input.mainExecutablePath,
            arguments: input.arguments
        ) {
            return RunawayClassificationResult(
                role: .rendererHelper,
                remediation: .terminateRendererSubprocess,
                burnRatio: burnRatio
            )
        }
        if isGPUHelper(
            executablePath: input.executablePath,
            appPath: input.appPath,
            bundleID: input.bundleID,
            mainExecutablePath: input.mainExecutablePath,
            arguments: input.arguments
        ) {
            return RunawayClassificationResult(
                role: .gpuHelper,
                remediation: .resetGPUProcess,
                burnRatio: burnRatio
            )
        }
        if input.isAutomatedBrowser {
            return RunawayClassificationResult(
                role: .automatedBrowser,
                remediation: .terminateAutomatedBrowser,
                burnRatio: burnRatio
            )
        }
        if input.isRegularUserApp {
            return RunawayClassificationResult(
                role: .userApp,
                remediation: .quitApplication,
                burnRatio: burnRatio
            )
        }
        if isSafeUserBackgroundProcess(
            executablePath: input.executablePath,
            appPath: input.appPath,
            bundleID: input.bundleID,
            uid: input.uid,
            currentUID: input.currentUID,
            pid: input.pid,
            currentPID: input.currentPID
        ) {
            return RunawayClassificationResult(
                role: .cliOrHelper,
                remediation: .terminateBackgroundProcess,
                burnRatio: burnRatio
            )
        }
        return RunawayClassificationResult(
            role: .cliOrHelper,
            remediation: .inspectOnly,
            burnRatio: burnRatio
        )
    }
}

/// Tracks continuous high-CPU observation durations per unique process run key (`pid:startSec:startUsec`).
/// Idempotent when called repeatedly with the same telemetry sample timestamp so cached reads cannot fabricate burn time.
final class RunawayObservationTracker: @unchecked Sendable {
    private struct Tracked {
        var firstHighAt: Date
        var lastSeenAt: Date
    }

    private let lock = NSLock()
    private var entries: [String: Tracked] = [:]
    private var lastSampleAt: Date?
    private let defaultMaxGapSeconds: TimeInterval

    init(maxGapSeconds: TimeInterval = 35) {
        self.defaultMaxGapSeconds = maxGapSeconds
    }

    func record(
        highRunKeys: Set<String>,
        at sampledAt: Date,
        maxGapSeconds: TimeInterval? = nil
    ) -> [String: Double] {
        lock.lock()
        defer { lock.unlock() }

        let gapLimit = max(1, maxGapSeconds ?? defaultMaxGapSeconds)
        if let prevSample = lastSampleAt {
            if sampledAt == prevSample {
                // Idempotent read of the exact same telemetry sample: never fabricate additional elapsed time.
                var durations: [String: Double] = [:]
                durations.reserveCapacity(highRunKeys.count)
                for key in highRunKeys {
                    if let existing = entries[key] {
                        durations[key] = max(0, sampledAt.timeIntervalSince(existing.firstHighAt))
                    } else {
                        durations[key] = 0
                    }
                }
                return durations
            }
            if sampledAt < prevSample || sampledAt.timeIntervalSince(prevSample) > gapLimit {
                entries.removeAll()
            }
        }
        lastSampleAt = sampledAt

        // Prune keys that dropped below threshold or went stale beyond gap tolerance.
        for (key, state) in entries {
            if !highRunKeys.contains(key)
                || sampledAt.timeIntervalSince(state.lastSeenAt) > gapLimit
                || sampledAt < state.lastSeenAt {
                entries.removeValue(forKey: key)
            }
        }

        var durations: [String: Double] = [:]
        durations.reserveCapacity(highRunKeys.count)
        for key in highRunKeys {
            if var existing = entries[key] {
                existing.lastSeenAt = sampledAt
                entries[key] = existing
                durations[key] = max(0, sampledAt.timeIntervalSince(existing.firstHighAt))
            } else {
                entries[key] = Tracked(firstHighAt: sampledAt, lastSeenAt: sampledAt)
                durations[key] = 0
            }
        }
        return durations
    }

    func reset() {
        lock.lock()
        entries.removeAll()
        lastSampleAt = nil
        lock.unlock()
    }
}

public enum RunawayProcessInspector {
    private static let tracker = RunawayObservationTracker()
    private static let gpuTracker = RunawayObservationTracker()

    public static func resetObservationHistory() {
        tracker.reset()
        gpuTracker.reset()
    }

    /// Returns `nil` when neither fresh CPU telemetry nor fresh GPU stats exist yet (never conflates missing telemetry with an all-clear `[]`).
    public static func captureWithFreshness(
        gpuStatsByPID: [Int: (usage: Double, accumulatedSeconds: Double)] = [:],
        gpuSampledAt: Date? = nil,
        thresholds: RunawayThresholds = .default,
        telemetryMaxAge: TimeInterval = 25,
        observationMaxGap: TimeInterval = 35,
        now: Date = Date(),
        limit: Int = 24
    ) -> (sampledAt: Date, findings: [RunawayProcessFinding])? {
        let cpuSnapshot = CPUProcessSampler.recentPerProcessTelemetrySnapshot(maxAge: telemetryMaxAge)
        let hasFreshGPU = gpuSampledAt.map { now.timeIntervalSince($0) >= 0 && now.timeIntervalSince($0) <= telemetryMaxAge } ?? false
        guard cpuSnapshot != nil || hasFreshGPU else {
            return nil
        }
        let sampledAt = max(cpuSnapshot?.sampledAt ?? .distantPast, hasFreshGPU ? (gpuSampledAt ?? .distantPast) : .distantPast)
        let findings = capture(
            telemetry: cpuSnapshot?.map ?? [:],
            telemetrySampledAt: cpuSnapshot?.sampledAt,
            gpuStatsByPID: hasFreshGPU ? gpuStatsByPID : [:],
            gpuSampledAt: hasFreshGPU ? gpuSampledAt : nil,
            thresholds: thresholds,
            observationMaxGap: observationMaxGap,
            now: now,
            limit: limit
        )
        return (sampledAt, findings)
    }

    /// Inspects only currently high-CPU or high-GPU processes from recent sampler telemetry.
    /// Zero per-process syscalls are issued when no process exceeds CPU or GPU thresholds.
    public static func capture(
        telemetry: [String: ProcessTelemetrySample]? = nil,
        telemetrySampledAt: Date? = nil,
        gpuStatsByPID: [Int: (usage: Double, accumulatedSeconds: Double)] = [:],
        gpuSampledAt: Date? = nil,
        thresholds: RunawayThresholds = .default,
        observationMaxGap: TimeInterval = 35,
        now: Date = Date(),
        limit: Int = 24
    ) -> [RunawayProcessFinding] {
        guard limit > 0 else { return [] }
        let resolvedSamples: [String: ProcessTelemetrySample]
        let cpuSampleTime: Date?
        if let telemetry {
            resolvedSamples = telemetry
            cpuSampleTime = telemetrySampledAt ?? now
        } else if let snap = CPUProcessSampler.recentPerProcessTelemetrySnapshot() {
            resolvedSamples = snap.map
            cpuSampleTime = snap.sampledAt
        } else {
            resolvedSamples = [:]
            cpuSampleTime = nil
        }

        let highCPUCandidates = resolvedSamples.filter { $0.value.cpuPercent >= thresholds.minLiveCPUPercent }
        let observedCPUDurations: [String: Double]
        if let cpuSampleTime {
            observedCPUDurations = tracker.record(
                highRunKeys: Set(highCPUCandidates.keys),
                at: cpuSampleTime,
                maxGapSeconds: observationMaxGap
            )
        } else {
            observedCPUDurations = [:]
        }

        // Map PID -> (runKey, sample) for CPU telemetry lookup when a process is triggered via GPU.
        var cpuByPID: [Int32: (runKey: String, sample: ProcessTelemetrySample)] = [:]
        for (rk, sample) in resolvedSamples {
            let parts = rk.split(separator: ":")
            if parts.count == 3, let pid = Int32(parts[0]) {
                cpuByPID[pid] = (rk, sample)
            }
        }

        let currentPID = getpid()
        let currentUID = getuid()
        let highGPUPIDs = gpuStatsByPID.filter { $0.value.usage >= thresholds.minLiveGPUPercent }

        // Resolve live run keys for high-GPU processes so gpuTracker tracks exact PID+startTime identities.
        var gpuRunKeyByPID: [Int32: String] = [:]
        if !highGPUPIDs.isEmpty {
            for (pidInt, _) in highGPUPIDs {
                guard let pid = Int32(exactly: pidInt), pid > 1, pid != currentPID else { continue }
                if let existing = cpuByPID[pid] {
                    gpuRunKeyByPID[pid] = existing.runKey
                } else {
                    var bsd = proc_bsdinfo()
                    let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
                    if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, bsdSize) == bsdSize,
                       bsd.pbi_uid == currentUID {
                        gpuRunKeyByPID[pid] = "\(pid):\(bsd.pbi_start_tvsec):\(bsd.pbi_start_tvusec)"
                    }
                }
            }
        }

        let observedGPUDurations: [String: Double]
        if let gpuSampledAt {
            observedGPUDurations = gpuTracker.record(
                highRunKeys: Set(gpuRunKeyByPID.values),
                at: gpuSampledAt,
                maxGapSeconds: observationMaxGap
            )
        } else if !gpuRunKeyByPID.isEmpty {
            observedGPUDurations = gpuTracker.record(
                highRunKeys: Set(gpuRunKeyByPID.values),
                at: now,
                maxGapSeconds: observationMaxGap
            )
        } else {
            observedGPUDurations = [:]
        }

        var candidateKeys = Set(highCPUCandidates.keys)
        candidateKeys.formUnion(gpuRunKeyByPID.values)
        guard !candidateKeys.isEmpty else { return [] }

        let nowEpoch = now.timeIntervalSince1970

        func mainExecutablePath(for appPath: String) -> String? {
            ProcessMetadataCache.bundleMetadata(for: appPath).mainExecutablePath
        }

        var hostRootCache: [String: MonitoredProcessIdentity?] = [:]
        func hostRootIdentity(for appPath: String, bundleID: String?, childPPID: Int32) -> MonitoredProcessIdentity? {
            if let cached = hostRootCache[appPath] { return cached }
            let targetExec = mainExecutablePath(for: appPath)
            if childPPID > 1,
               let parent = MonitoredProcessIdentity.read(pid: childPPID),
               parent.appPath == appPath,
               targetExec == nil || parent.executable == targetExec {
                hostRootCache[appPath] = .some(parent)
                return parent
            }
            if let bid = bundleID, !bid.isEmpty {
                for running in NSRunningApplication.runningApplications(withBundleIdentifier: bid) {
                    if running.activationPolicy == .regular,
                       running.bundleURL?.resolvingSymlinksInPath().path == appPath,
                       let id = MonitoredProcessIdentity.read(pid: running.processIdentifier) {
                        hostRootCache[appPath] = .some(id)
                        return id
                    }
                }
            }
            hostRootCache[appPath] = .some(nil)
            return nil
        }

        var findings: [RunawayProcessFinding] = []
        findings.reserveCapacity(min(limit, candidateKeys.count))

        for runKey in candidateKeys {
            let parts = runKey.split(separator: ":")
            guard parts.count == 3,
                  let pid = Int32(parts[0]),
                  let expectedStartSec = UInt64(parts[1]),
                  let expectedStartUsec = UInt64(parts[2]),
                  pid > 1,
                  pid != currentPID
            else {
                continue
            }

            var bsd = proc_bsdinfo()
            let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, bsdSize) == bsdSize,
                  bsd.pbi_start_tvsec == expectedStartSec,
                  bsd.pbi_start_tvusec == expectedStartUsec,
                  bsd.pbi_uid == currentUID
            else {
                continue
            }

            guard let identity = MonitoredProcessIdentity.read(pid: pid),
                  identity.startSeconds == expectedStartSec,
                  identity.startMicroseconds == expectedStartUsec
            else {
                continue
            }

            let sample: ProcessTelemetrySample = {
                if let existing = resolvedSamples[runKey] { return existing }
                var usage = rusage_info_current()
                let rc = withUnsafeMutablePointer(to: &usage) { ptr in
                    ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                        proc_pid_rusage(pid, RUSAGE_INFO_CURRENT, rebound)
                    }
                }
                let footprint = rc == 0 ? Double(usage.ri_phys_footprint) : 0
                return ProcessTelemetrySample(
                    cpuPercent: 0,
                    cumulativeCPUSeconds: 0,
                    diskReadBytesPerSec: 0,
                    diskWriteBytesPerSec: 0,
                    footprintBytes: footprint
                )
            }()

            let gpuStat = gpuStatsByPID[Int(pid)]
            let startEpoch = Double(expectedStartSec) + (Double(expectedStartUsec) / 1_000_000.0)
            let elapsed = max(0, nowEpoch - startEpoch)
            let mainExec = identity.appPath.flatMap { mainExecutablePath(for: $0) }
            let args = BrowserAutomationClassifier.readProcessArguments(pid: pid) ?? []
            let isAutomatedBrowser = BrowserAutomationClassifier.classify(
                executablePath: identity.executable,
                appPath: identity.appPath,
                arguments: args
            ) != nil
            let runningApp = NSRunningApplication(processIdentifier: pid)
            let isRegularUserApp = runningApp?.activationPolicy == .regular
                && (mainExec == nil || identity.executable == mainExec)
                && identity.bundleID != nil

            let candidate = RunawayProcessCandidateInput(
                pid: pid,
                uid: bsd.pbi_uid,
                currentPID: currentPID,
                currentUID: currentUID,
                executablePath: identity.executable,
                appPath: identity.appPath,
                bundleID: identity.bundleID,
                mainExecutablePath: mainExec,
                arguments: args,
                isRegularUserApp: isRegularUserApp,
                isAutomatedBrowser: isAutomatedBrowser,
                cpuUsage: sample.cpuPercent,
                cumulativeCPUSeconds: sample.cumulativeCPUSeconds,
                elapsedSeconds: elapsed,
                diskReadBytesPerSec: sample.diskReadBytesPerSec,
                diskWriteBytesPerSec: sample.diskWriteBytesPerSec,
                gpuUsage: gpuStat?.usage ?? 0,
                cumulativeGPUSeconds: gpuStat?.accumulatedSeconds ?? 0,
                observedHighSeconds: observedCPUDurations[runKey] ?? 0,
                observedHighGPUSeconds: observedGPUDurations[runKey] ?? 0
            )

            guard let classified = RunawayProcessClassifier.evaluate(candidate, thresholds: thresholds) else {
                continue
            }

            let displayName: String = {
                if let loc = runningApp?.localizedName, !loc.isEmpty { return loc }
                if let appPath = identity.appPath {
                    return ProcessMetadataCache.bundleMetadata(for: appPath).displayName
                }
                return identity.ownerName
            }()

            let hostRoot: MonitoredProcessIdentity? = {
                guard classified.role == .rendererHelper || classified.role == .gpuHelper || classified.role == .cliOrHelper,
                      let appPath = identity.appPath else { return nil }
                return hostRootIdentity(
                    for: appPath,
                    bundleID: identity.bundleID,
                    childPPID: Int32(bitPattern: bsd.pbi_ppid)
                )
            }()

            findings.append(RunawayProcessFinding(
                identity: identity,
                appName: displayName,
                role: classified.role,
                remediation: classified.remediation,
                cpuUsage: sample.cpuPercent,
                cumulativeCPUSeconds: sample.cumulativeCPUSeconds,
                gpuUsage: gpuStat?.usage ?? 0,
                cumulativeGPUSeconds: gpuStat?.accumulatedSeconds ?? 0,
                elapsedSeconds: elapsed,
                footprintBytes: sample.footprintBytes,
                diskReadBytesPerSec: sample.diskReadBytesPerSec,
                diskWriteBytesPerSec: sample.diskWriteBytesPerSec,
                averageCoreBurnRatio: classified.burnRatio,
                observedHighSeconds: max(observedCPUDurations[runKey] ?? 0, observedGPUDurations[runKey] ?? 0),
                hostRootPID: hostRoot.map { Int($0.pid) },
                hostRootIdentity: hostRoot
            ))
        }

        findings.sort { a, b in
            let ra = Self.remediationRank(a.remediation)
            let rb = Self.remediationRank(b.remediation)
            if ra != rb { return ra < rb }
            let loadA = max(a.gpuUsage, a.cpuUsage)
            let loadB = max(b.gpuUsage, b.cpuUsage)
            if loadA != loadB { return loadA > loadB }
            if a.cumulativeCPUSeconds != b.cumulativeCPUSeconds { return a.cumulativeCPUSeconds > b.cumulativeCPUSeconds }
            return a.identity.pid < b.identity.pid
        }
        return Array(findings.prefix(limit))
    }

    private static func remediationRank(_ kind: RunawayRemediationKind) -> Int {
        switch kind {
        case .resetGPUProcess: return 0
        case .terminateRendererSubprocess: return 1
        case .terminateAutomatedBrowser: return 2
        case .quitApplication: return 3
        case .terminateBackgroundProcess: return 4
        case .inspectOnly: return 5
        }
    }
}

/// Surgical termination primitive for verified third-party `--type=renderer` helper subprocesses.
/// Re-verifies UID, start timestamp, bundle safety, executable role, and live `KERN_PROCARGS2` before signalling.
public enum RunawaySubprocessExit {
    public struct BatchResult: Equatable, Sendable {
        public var requested: [Int32] = []
        public var identityChanged: [Int32] = []
        public var unavailable: [Int32] = []
        public var rejected: [Int32] = []

        public init(
            requested: [Int32] = [],
            identityChanged: [Int32] = [],
            unavailable: [Int32] = [],
            rejected: [Int32] = []
        ) {
            self.requested = requested
            self.identityChanged = identityChanged
            self.unavailable = unavailable
            self.rejected = rejected
        }
    }

    public static func validatedRendererIdentity(
        pid: Int32,
        expected: MonitoredProcessIdentity? = nil
    ) -> MonitoredProcessIdentity? {
        guard pid > 1, pid != getpid() else { return nil }
        if let expected {
            guard expected.pid == pid, expected.isCurrent() else { return nil }
        }
        var bsd = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, expectedSize) == expectedSize,
              bsd.pbi_uid == getuid()
        else {
            return nil
        }
        guard let identity = expected ?? MonitoredProcessIdentity.read(pid: pid),
              identity.startSeconds == bsd.pbi_start_tvsec,
              identity.startMicroseconds == bsd.pbi_start_tvusec,
              !RunawayProcessClassifier.isSystemOrSelf(
                  executablePath: identity.executable,
                  appPath: identity.appPath,
                  bundleID: identity.bundleID,
                  uid: bsd.pbi_uid,
                  currentUID: getuid(),
                  pid: pid,
                  currentPID: getpid()
              ),
              let appPath = identity.appPath
        else {
            return nil
        }
        let mainExec = Bundle(path: appPath)?.executableURL?.resolvingSymlinksInPath().path
        if NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular {
            return nil
        }
        guard let args = BrowserAutomationClassifier.readProcessArguments(pid: pid),
              RunawayProcessClassifier.isRendererHelper(
                  executablePath: identity.executable,
                  appPath: identity.appPath,
                  bundleID: identity.bundleID,
                  mainExecutablePath: mainExec,
                  arguments: args
              )
        else {
            return nil
        }
        return identity.isCurrent() ? identity : nil
    }

    public static func terminateRenderer(
        _ identity: MonitoredProcessIdentity,
        signal: Int32 = SIGTERM
    ) -> MonitoredApplicationExit.Result {
        guard signal == SIGTERM || signal == SIGKILL else { return .unavailable }
        guard identity.pid > 1, identity.pid != getpid() else { return .unavailable }
        guard identity.isCurrent() else { return .identityChanged }
        guard let verified = validatedRendererIdentity(pid: identity.pid, expected: identity) else {
            return identity.isCurrent() ? .unavailable : .identityChanged
        }
        guard verified.isCurrent() else { return .identityChanged }
        return kill(verified.pid, signal) == 0 ? .requested : .rejected
    }

    public static func terminateRenderers(
        _ identities: [MonitoredProcessIdentity],
        signal: Int32 = SIGTERM
    ) -> BatchResult {
        var result = BatchResult()
        var seen = Set<String>()
        for identity in identities where seen.insert(identity.id).inserted {
            switch terminateRenderer(identity, signal: signal) {
            case .requested: result.requested.append(identity.pid)
            case .identityChanged: result.identityChanged.append(identity.pid)
            case .unavailable: result.unavailable.append(identity.pid)
            case .rejected: result.rejected.append(identity.pid)
            }
        }
        return result
    }

    public static func validatedGPUHelperIdentity(
        pid: Int32,
        expected: MonitoredProcessIdentity? = nil
    ) -> MonitoredProcessIdentity? {
        guard pid > 1, pid != getpid() else { return nil }
        if let expected {
            guard expected.pid == pid, expected.isCurrent() else { return nil }
        }
        var bsd = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, expectedSize) == expectedSize,
              bsd.pbi_uid == getuid()
        else {
            return nil
        }
        guard let identity = expected ?? MonitoredProcessIdentity.read(pid: pid),
              identity.startSeconds == bsd.pbi_start_tvsec,
              identity.startMicroseconds == bsd.pbi_start_tvusec,
              !RunawayProcessClassifier.isSystemOrSelf(
                  executablePath: identity.executable,
                  appPath: identity.appPath,
                  bundleID: identity.bundleID,
                  uid: bsd.pbi_uid,
                  currentUID: getuid(),
                  pid: pid,
                  currentPID: getpid()
              ),
              let appPath = identity.appPath
        else {
            return nil
        }
        let mainExec = Bundle(path: appPath)?.executableURL?.resolvingSymlinksInPath().path
        if NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular {
            return nil
        }
        guard let args = BrowserAutomationClassifier.readProcessArguments(pid: pid),
              RunawayProcessClassifier.isGPUHelper(
                  executablePath: identity.executable,
                  appPath: identity.appPath,
                  bundleID: identity.bundleID,
                  mainExecutablePath: mainExec,
                  arguments: args
              )
        else {
            return nil
        }
        return identity.isCurrent() ? identity : nil
    }

    public static func resetGPUProcess(
        _ identity: MonitoredProcessIdentity,
        signal: Int32 = SIGTERM
    ) -> MonitoredApplicationExit.Result {
        guard signal == SIGTERM || signal == SIGKILL else { return .unavailable }
        guard identity.pid > 1, identity.pid != getpid() else { return .unavailable }
        guard identity.isCurrent() else { return .identityChanged }
        guard let verified = validatedGPUHelperIdentity(pid: identity.pid, expected: identity) else {
            return identity.isCurrent() ? .unavailable : .identityChanged
        }
        guard verified.isCurrent() else { return .identityChanged }
        return kill(verified.pid, signal) == 0 ? .requested : .rejected
    }

    /// Verifies a current-user third-party non-system background process (e.g. `llama-server`, app helpers, user CLI workers).
    /// Excludes regular GUI apps (use `MonitoredApplicationExit`), Apple/system processes, `/bin`, `/usr/bin`, and MacDefier itself.
    public static func validatedBackgroundProcessIdentity(
        pid: Int32,
        expected: MonitoredProcessIdentity? = nil
    ) -> MonitoredProcessIdentity? {
        guard pid > 1, pid != getpid() else { return nil }
        if let expected {
            guard expected.pid == pid, expected.isCurrent() else { return nil }
        }
        var bsd = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, expectedSize) == expectedSize,
              bsd.pbi_uid == getuid()
        else {
            return nil
        }
        guard let identity = expected ?? MonitoredProcessIdentity.read(pid: pid),
              identity.startSeconds == bsd.pbi_start_tvsec,
              identity.startMicroseconds == bsd.pbi_start_tvusec,
              RunawayProcessClassifier.isSafeUserBackgroundProcess(
                  executablePath: identity.executable,
                  appPath: identity.appPath,
                  bundleID: identity.bundleID,
                  uid: bsd.pbi_uid,
                  currentUID: getuid(),
                  pid: pid,
                  currentPID: getpid()
              )
        else {
            return nil
        }
        if NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular {
            return nil
        }
        return identity.isCurrent() ? identity : nil
    }

    public static func terminateBackgroundProcess(
        _ identity: MonitoredProcessIdentity,
        signal: Int32 = SIGTERM
    ) -> MonitoredApplicationExit.Result {
        guard signal == SIGTERM || signal == SIGKILL else { return .unavailable }
        guard identity.pid > 1, identity.pid != getpid() else { return .unavailable }
        guard identity.isCurrent() else { return .identityChanged }
        guard let verified = validatedBackgroundProcessIdentity(pid: identity.pid, expected: identity) else {
            return identity.isCurrent() ? .unavailable : .identityChanged
        }
        guard verified.isCurrent() else { return .identityChanged }
        return kill(verified.pid, signal) == 0 ? .requested : .rejected
    }
}

/// Result of post-restart verification for an Electron/Chromium `--type=gpu-process` helper.
/// Prevents false-positive "all clear" feedback when a sibling renderer immediately drives the respawned GPU process back to high load.
public enum GPURestartVerificationOutcome: Equatable, Sendable {
    /// Original GPU helper PID did not exit yet; caller may escalate to force-stop (`SIGKILL`).
    case stillRunning(pid: Int32)
    /// Original GPU helper exited and the app's GPU load fell below threshold.
    case calmedDown
    /// Original GPU helper exited, but the app's respawned GPU helper / family is still pegged >= threshold.
    case respawnedStillHot(newPID: Int?, liveGPUPercent: Double)
}

/// Unified safe action descriptor for Monitor process rows (GPU / CPU / RAM).
public enum MonitorDirectProcessAction: Codable, Equatable, Sendable {
    case resetGPUProcess(MonitoredProcessIdentity)
    case terminateRenderer(MonitoredProcessIdentity)
    case terminateAutomatedBrowser(MonitoredProcessIdentity)
    case quitApplication(MonitoredProcessIdentity)
    case terminateBackgroundProcess(MonitoredProcessIdentity)

    public var identity: MonitoredProcessIdentity {
        switch self {
        case .resetGPUProcess(let id),
             .terminateRenderer(let id),
             .terminateAutomatedBrowser(let id),
             .quitApplication(let id),
             .terminateBackgroundProcess(let id):
            return id
        }
    }

    /// Inspects a live PID and returns the narrowest safe remediation, or `nil` for system/Apple/MacDefier/root processes.
    /// Single-pass live verification avoids cascading redundant syscalls while keeping full TOCTOU safety.
    public static func resolve(pid: Int32) -> MonitorDirectProcessAction? {
        let currentPID = getpid()
        let currentUID = getuid()
        guard pid > 1, pid != currentPID else { return nil }
        var bsd = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, expectedSize) == expectedSize,
              bsd.pbi_uid == currentUID
        else {
            return nil
        }
        guard let identity = MonitoredProcessIdentity.read(pid: pid),
              identity.startSeconds == bsd.pbi_start_tvsec,
              identity.startMicroseconds == bsd.pbi_start_tvusec,
              !RunawayProcessClassifier.isSystemOrSelf(
                  executablePath: identity.executable,
                  appPath: identity.appPath,
                  bundleID: identity.bundleID,
                  uid: bsd.pbi_uid,
                  currentUID: currentUID,
                  pid: pid,
                  currentPID: currentPID
              )
        else {
            return nil
        }

        let runningApp = NSRunningApplication(processIdentifier: pid)
        let isRegularApp = runningApp?.activationPolicy == .regular
        let mainExec = identity.appPath.flatMap { ProcessMetadataCache.bundleMetadata(for: $0).mainExecutablePath }
        let args = BrowserAutomationClassifier.readProcessArguments(pid: pid)

        if !isRegularApp, let args {
            if RunawayProcessClassifier.isGPUHelper(
                executablePath: identity.executable,
                appPath: identity.appPath,
                bundleID: identity.bundleID,
                mainExecutablePath: mainExec,
                arguments: args
            ) {
                return identity.isCurrent() ? .resetGPUProcess(identity) : nil
            }
            if RunawayProcessClassifier.isRendererHelper(
                executablePath: identity.executable,
                appPath: identity.appPath,
                bundleID: identity.bundleID,
                mainExecutablePath: mainExec,
                arguments: args
            ) {
                return identity.isCurrent() ? .terminateRenderer(identity) : nil
            }
        }

        if let args,
           BrowserAutomationClassifier.classify(
               executablePath: identity.executable,
               appPath: identity.appPath,
               arguments: args
           ) != nil {
            return identity.isCurrent() ? .terminateAutomatedBrowser(identity) : nil
        }

        if isRegularApp,
           let app = runningApp,
           let bid = app.bundleIdentifier,
           bid == identity.bundleID,
           !bid.lowercased().hasPrefix("com.apple."),
           !bid.lowercased().hasPrefix("com.macdefier."),
           app.bundleURL.map({ ProcessMetadataCache.canonicalPath($0.path) }) == identity.appPath,
           app.executableURL.map({ ProcessMetadataCache.canonicalPath($0.path) }) == identity.executable {
            return identity.isCurrent() ? .quitApplication(identity) : nil
        }

        if !isRegularApp,
           RunawayProcessClassifier.isSafeUserBackgroundProcess(
               executablePath: identity.executable,
               appPath: identity.appPath,
               bundleID: identity.bundleID,
               uid: bsd.pbi_uid,
               currentUID: currentUID,
               pid: pid,
               currentPID: currentPID
           ) {
            return identity.isCurrent() ? .terminateBackgroundProcess(identity) : nil
        }
        return nil
    }

    /// Evaluates whether restarting a GPU helper actually relieved the app's GPU load.
    public static func evaluateGPURestartOutcome(
        originalIdentity: MonitoredProcessIdentity,
        originalStillAlive: Bool,
        appPath: String?,
        topGPU: [GPUProcessUsage],
        gpuFamilies: [GPUAppFamilyUsage],
        hotThresholdPercent: Double = 50.0
    ) -> GPURestartVerificationOutcome {
        if originalStillAlive {
            return .stillRunning(pid: originalIdentity.pid)
        }
        let targetAppPath = appPath ?? originalIdentity.appPath
        if let targetAppPath, !targetAppPath.isEmpty {
            let hotRespawn = topGPU
                .filter { $0.pid != Int(originalIdentity.pid) && $0.appPath == targetAppPath && $0.usage >= hotThresholdPercent }
                .max { $0.usage < $1.usage }
            if let hotRespawn {
                return .respawnedStillHot(newPID: hotRespawn.pid, liveGPUPercent: hotRespawn.usage)
            }
            if let hotFamily = gpuFamilies.first(where: { $0.appPath == targetAppPath && $0.usage >= hotThresholdPercent }) {
                return .respawnedStillHot(newPID: nil, liveGPUPercent: hotFamily.usage)
            }
        }
        return .calmedDown
    }
}
