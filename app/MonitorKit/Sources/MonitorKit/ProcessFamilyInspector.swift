import AppKit
import Darwin
import Foundation

public struct BootedSimulatorDevice: Codable, Equatable, Sendable, Identifiable {
    public var id: String { udid }
    public var udid: String
    public var name: String
    public var runtime: String

    public init(udid: String, name: String, runtime: String) {
        self.udid = udid
        self.name = name
        self.runtime = runtime
    }
}

public enum ProcessFamilyKind: String, Codable, Equatable, Sendable {
    case userApp
    case automatedBrowser
    case iosSimulator
    case systemService
    case cliOrDaemon
}

/// Human-friendly subprocess role used when expanding an app family in Monitor UI.
public enum ProcessSubprocessRole: String, Codable, Equatable, Sendable {
    case mainApp
    case gpuHelper
    case rendererHelper
    case extensionOrPlugin
    case languageServer
    case networkService
    case mediaService
    case utilityHelper
    case automatedBrowser
    case backgroundWorker
    case systemService
}

public enum ProcessSubprocessClassifier {
    private static let languageServerTokens: [String] = [
        "language_server",
        "language-server",
        "clangd",
        "sourcekit-lsp",
        "tsserver",
        "pyright",
        "pylance",
        "rust-analyzer",
        "gopls",
        "jdtls",
        "kotlin-language-server",
        "lua-language-server",
        "solargraph",
        "zls"
    ]

    public static func classify(
        executablePath: String,
        appPath: String?,
        bundleID: String?,
        mainExecutablePath: String?,
        arguments: [String],
        isRegularUserApp: Bool,
        isAutomatedBrowser: Bool,
        uid: uid_t,
        currentUID: uid_t,
        pid: Int32,
        currentPID: Int32
    ) -> ProcessSubprocessRole {
        if RunawayProcessClassifier.isSystemOrSelf(
            executablePath: executablePath,
            appPath: appPath,
            bundleID: bundleID,
            uid: uid,
            currentUID: currentUID,
            pid: pid,
            currentPID: currentPID
        ) {
            return .systemService
        }
        if isAutomatedBrowser {
            return .automatedBrowser
        }
        if RunawayProcessClassifier.isGPUHelper(
            executablePath: executablePath,
            appPath: appPath,
            bundleID: bundleID,
            mainExecutablePath: mainExecutablePath,
            arguments: arguments
        ) {
            return .gpuHelper
        }
        if RunawayProcessClassifier.isRendererHelper(
            executablePath: executablePath,
            appPath: appPath,
            bundleID: bundleID,
            mainExecutablePath: mainExecutablePath,
            arguments: arguments
        ) {
            return .rendererHelper
        }

        let leafLower = URL(fileURLWithPath: executablePath).lastPathComponent.lowercased()
        if languageServerTokens.contains(where: { leafLower.contains($0) })
            || arguments.contains(where: {
                let low = $0.lowercased()
                return low.contains("typescript-language-server") || low.contains("language_server") || low == "--lsp"
            }) {
            return .languageServer
        }

        if arguments.contains(where: { $0.contains("network.mojom.NetworkService") }) {
            return .networkService
        }
        if arguments.contains(where: { $0.contains("audio.mojom.AudioService") || $0.contains("video_capture.mojom.VideoCaptureService") }) {
            return .mediaService
        }
        if leafLower.contains("plugin")
            || arguments.contains(where: { $0 == "--type=extensionHost" || $0 == "--extensionHost" || $0.contains("extensionHost") }) {
            return .extensionOrPlugin
        }
        if isRegularUserApp || (mainExecutablePath != nil && !mainExecutablePath!.isEmpty && executablePath == mainExecutablePath) {
            return .mainApp
        }
        if let appPath, !appPath.isEmpty {
            let contentsPrefix = appPath.hasSuffix("/") ? appPath + "Contents/" : appPath + "/Contents/"
            if executablePath.hasPrefix(contentsPrefix)
                && (executablePath.contains("Helper")
                    || executablePath.contains(".xpc/")
                    || leafLower.contains("crashpad")
                    || arguments.contains(where: { $0.hasPrefix("--type=") })) {
                return .utilityHelper
            }
        }
        return .backgroundWorker
    }
}

public struct ProcessFamilyMember: Codable, Equatable, Sendable, Identifiable {
    public var id: String { identity?.id ?? "member:\(pid):\(startSeconds):\(startMicroseconds)" }
    public var pid: Int
    public var name: String
    public var role: ProcessSubprocessRole
    public var cpuUsage: Double
    public var gpuUsage: Double
    public var cumulativeGPUSeconds: Double
    public var footprintBytes: Double
    public var startSeconds: UInt64
    public var startMicroseconds: UInt64
    public var isMainProcess: Bool
    public var identity: MonitoredProcessIdentity?
    public var directAction: MonitorDirectProcessAction?

    public func elapsedSeconds(at now: Date = Date()) -> TimeInterval {
        guard startSeconds > 0 else { return 0 }
        let startEpoch = Double(startSeconds) + Double(startMicroseconds) / 1_000_000.0
        return max(0, now.timeIntervalSince1970 - startEpoch)
    }

    public init(
        pid: Int,
        name: String,
        role: ProcessSubprocessRole,
        cpuUsage: Double = 0,
        gpuUsage: Double = 0,
        cumulativeGPUSeconds: Double = 0,
        footprintBytes: Double = 0,
        startSeconds: UInt64 = 0,
        startMicroseconds: UInt64 = 0,
        isMainProcess: Bool = false,
        identity: MonitoredProcessIdentity? = nil,
        directAction: MonitorDirectProcessAction? = nil
    ) {
        self.pid = pid
        self.name = name
        self.role = role
        self.cpuUsage = cpuUsage
        self.gpuUsage = gpuUsage
        self.cumulativeGPUSeconds = cumulativeGPUSeconds
        self.footprintBytes = footprintBytes
        self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds
        self.isMainProcess = isMainProcess
        self.identity = identity
        self.directAction = directAction
    }
}

public struct ProcessFamilySummary: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var kind: ProcessFamilyKind
    public var processCount: Int
    public var footprintBytes: Double
    public var cpuUsage: Double
    public var rootPID: Int?
    public var rootIdentity: MonitoredProcessIdentity?
    public var appPath: String?
    public var bundleID: String?
    public var automationHint: String?
    public var bootedSimulators: [BootedSimulatorDevice]
    public var hasActiveSimulatedOS: Bool
    /// Earliest process start timestamp (Unix seconds) observed inside this family.
    public var oldestStartSeconds: UInt64?
    /// Individual processes belonging to this family (sorted by load/memory, bounded).
    public var members: [ProcessFamilyMember]

    public func oldestElapsedSeconds(at now: Date = Date()) -> TimeInterval? {
        guard let start = oldestStartSeconds, start > 0 else { return nil }
        return max(0, now.timeIntervalSince1970 - Double(start))
    }

    public init(
        id: String,
        name: String,
        kind: ProcessFamilyKind,
        processCount: Int,
        footprintBytes: Double,
        cpuUsage: Double,
        rootPID: Int? = nil,
        rootIdentity: MonitoredProcessIdentity? = nil,
        appPath: String? = nil,
        bundleID: String? = nil,
        automationHint: String? = nil,
        bootedSimulators: [BootedSimulatorDevice] = [],
        hasActiveSimulatedOS: Bool = false,
        oldestStartSeconds: UInt64? = nil,
        members: [ProcessFamilyMember] = []
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.processCount = processCount
        self.footprintBytes = footprintBytes
        self.cpuUsage = cpuUsage
        self.rootPID = rootPID
        self.rootIdentity = rootIdentity
        self.appPath = appPath
        self.bundleID = bundleID
        self.automationHint = automationHint
        self.bootedSimulators = bootedSimulators
        self.hasActiveSimulatedOS = hasActiveSimulatedOS
        self.oldestStartSeconds = oldestStartSeconds
        self.members = members
    }
}

public struct BrowserAutomationInfo: Equatable, Sendable {
    public var debugPort: Int?
    public var profileHint: String?
    public var isHeadless: Bool

    public var displayHint: String {
        var parts: [String] = []
        if let debugPort {
            parts.append(":\(debugPort)")
        } else if isHeadless {
            parts.append("headless")
        }
        if let profileHint, !profileHint.isEmpty {
            parts.append(profileHint)
        }
        return parts.isEmpty ? "automation" : parts.joined(separator: " · ")
    }
}

public enum BrowserAutomationClassifier {
    private static let browserBundleNames: Set<String> = [
        "Google Chrome.app",
        "Google Chrome Canary.app",
        "Chromium.app",
        "Brave Browser.app",
        "Microsoft Edge.app",
        "Arc.app",
        "Vivaldi.app",
        "Opera.app",
    ]

    public static func isBrowserBundle(appPath: String?) -> Bool {
        guard let appPath else { return false }
        let leaf = URL(fileURLWithPath: appPath).lastPathComponent
        return browserBundleNames.contains(leaf)
    }

    /// Parses raw `KERN_PROCARGS2` buffer safely without unsafe pointer overreads.
    /// Rejects truncated buffers where any `argv` entry lacks a terminating NUL or `args.count != argc`.
    public static func parseProcArgs2Buffer(_ bytes: [UInt8]) -> [String]? {
        guard bytes.count > 4 else { return nil }
        let argc = Int(Int32(littleEndian: bytes.withUnsafeBytes { raw in
            raw.loadUnaligned(fromByteOffset: 0, as: Int32.self)
        }))
        guard argc >= 1, argc <= 4096 else { return nil }

        var idx = 4
        // Skip exec_path up to first NUL
        while idx < bytes.count && bytes[idx] != 0 {
            idx += 1
        }
        guard idx < bytes.count else { return nil }
        // Skip NUL alignment padding before argv[0]
        while idx < bytes.count && bytes[idx] == 0 {
            idx += 1
        }
        guard idx < bytes.count else { return nil }

        var args: [String] = []
        args.reserveCapacity(min(argc, 64))
        while idx < bytes.count && args.count < argc {
            let start = idx
            while idx < bytes.count && bytes[idx] != 0 {
                idx += 1
            }
            // Truncated buffer without NUL terminator -> reject instead of guessing partial path/flag
            guard idx < bytes.count, bytes[idx] == 0 else { return nil }
            let str = String(decoding: bytes[start..<idx], as: UTF8.self)
            args.append(str)
            idx += 1
        }
        guard args.count == argc else { return nil }
        return args
    }

    private static let systemArgMax: Int = {
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctl(&mib, 2, &value, &size, nil, 0) == 0, value > 0 {
            return min(max(Int(value), 65_536), 1_048_576)
        }
        return 1_048_576
    }()

    public static func readProcessArguments(pid: Int32) -> [String]? {
        guard pid > 1 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        let maxArgBytes = systemArgMax

        // Fast single-syscall path for 99%+ of processes whose argv+env fits in 64 KiB.
        // Require `fastActual < fastCap` because XNU can silently truncate and still return 0
        // when the process argv+env fills or exceeds the buffer.
        let fastCap = 65_536
        var fastBuf = [UInt8](repeating: 0, count: fastCap)
        var fastActual = fastCap
        let fastRC = fastBuf.withUnsafeMutableBytes { raw in
            sysctl(&mib, 3, raw.baseAddress, &fastActual, nil, 0)
        }
        if fastRC == 0, fastActual > 4, fastActual < fastCap {
            fastBuf.removeSubrange(fastActual..<fastBuf.count)
            if let parsed = parseProcArgs2Buffer(fastBuf) {
                return parsed
            }
        } else if fastRC != 0 && errno != ENOMEM {
            return nil
        }

        // Full-size fallback using KERN_ARGMAX for processes with large environments (>64 KiB).
        var buffer = [UInt8](repeating: 0, count: maxArgBytes)
        var actual = maxArgBytes
        let rc = buffer.withUnsafeMutableBytes { raw in
            sysctl(&mib, 3, raw.baseAddress, &actual, nil, 0)
        }
        guard rc == 0, actual > 4, actual <= buffer.count else { return nil }
        if actual < buffer.count {
            buffer.removeSubrange(actual..<buffer.count)
        }
        return parseProcArgs2Buffer(buffer)
    }

    public static func classify(
        executablePath: String,
        appPath: String?,
        arguments: [String],
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> BrowserAutomationInfo? {
        guard isBrowserBundle(appPath: appPath) else { return nil }
        // Never classify a renderer/GPU/utility child helper directly.
        if executablePath.contains("Helper") || executablePath.contains(".xpc/") {
            return nil
        }
        if arguments.contains(where: { $0.hasPrefix("--type=") }) {
            return nil
        }

        var isHeadless = false
        var hasEnableAutomation = false
        var hasNoStartupWindow = false
        var debugPort: Int?
        var userDataDir: String?

        var i = 0
        while i < arguments.count {
            let arg = arguments[i]
            if arg == "--headless" || arg.hasPrefix("--headless=") {
                isHeadless = true
            } else if arg == "--enable-automation" || arg == "--remote-debugging-pipe" {
                hasEnableAutomation = true
            } else if arg == "--no-startup-window" {
                hasNoStartupWindow = true
            } else if let value = Self.flagValue(arg: arg, next: i + 1 < arguments.count ? arguments[i + 1] : nil, prefix: "--remote-debugging-port", consumedNext: &i) {
                if let port = Int(value), (0...65535).contains(port) {
                    debugPort = port
                }
            } else if let value = Self.flagValue(arg: arg, next: i + 1 < arguments.count ? arguments[i + 1] : nil, prefix: "--user-data-dir", consumedNext: &i) {
                userDataDir = value
            }
            i += 1
        }

        let isCustomProfile = Self.isNonDefaultBrowserDataDir(userDataDir, homeDirectory: homeDirectory)
        // CRITICAL SAFETY INVARIANT:
        // A non-headless browser running on the user's default profile (or omitted --user-data-dir)
        // shares SingletonLock with all normal user windows. NEVER classify it as an isolated background browser!
        let isAutomated = isHeadless
            || (isCustomProfile && (hasEnableAutomation || debugPort != nil || hasNoStartupWindow))

        guard isAutomated else { return nil }
        let hint = isCustomProfile ? Self.sanitizeProfileHint(userDataDir) : nil
        return BrowserAutomationInfo(debugPort: debugPort, profileHint: hint, isHeadless: isHeadless)
    }

    private static func flagValue(arg: String, next: String?, prefix: String, consumedNext: inout Int) -> String? {
        if arg.hasPrefix(prefix + "=") {
            return String(arg.dropFirst(prefix.count + 1))
        }
        if arg == prefix, let next, !next.hasPrefix("--") {
            consumedNext += 1
            return next
        }
        return nil
    }

    private static func normalizeCanonicalPath(_ raw: String) -> String {
        let resolved = URL(fileURLWithPath: raw).resolvingSymlinksInPath().standardizedFileURL.path
        if resolved.hasPrefix("/System/Volumes/Data/") {
            return String(resolved.dropFirst("/System/Volumes/Data".count))
        }
        return resolved
    }

    private static func isNonDefaultBrowserDataDir(_ rawPath: String?, homeDirectory: String) -> Bool {
        guard let rawPath, !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        let expanded: String
        if rawPath == "~" {
            expanded = homeDirectory
        } else if rawPath.hasPrefix("~/") {
            expanded = homeDirectory + String(rawPath.dropFirst(1))
        } else {
            expanded = rawPath
        }
        let std = normalizeCanonicalPath(expanded)
        let stdHome = normalizeCanonicalPath(homeDirectory)
        let defaultRoots = [
            "\(stdHome)/Library/Application Support/Google/Chrome",
            "\(stdHome)/Library/Application Support/Google/Chrome Canary",
            "\(stdHome)/Library/Application Support/Chromium",
            "\(stdHome)/Library/Application Support/BraveSoftware/Brave-Browser",
            "\(stdHome)/Library/Application Support/Microsoft Edge",
            "\(stdHome)/Library/Application Support/Arc",
            "\(stdHome)/Library/Application Support/Arc/User Data",
            "\(stdHome)/Library/Application Support/Vivaldi",
            "\(stdHome)/Library/Application Support/com.operasoftware.Opera",
            "\(stdHome)/Library/Application Support/com.operasoftware.OperaGX",
        ]
        for def in defaultRoots where std == def || std.hasPrefix(def + "/") {
            return false
        }
        return true
    }

    private static func sanitizeProfileHint(_ rawPath: String?) -> String? {
        guard let rawPath, !rawPath.isEmpty else { return nil }
        let components = URL(fileURLWithPath: rawPath).standardizedFileURL.pathComponents
            .filter { $0 != "/" && $0 != "Users" && $0 != "System" && $0 != "Volumes" && $0 != "Data" && $0 != "private" && $0 != "tmp" && $0 != "var" }
        guard let leaf = components.last else { return nil }
        let genericLeaves: Set<String> = ["chrome-profile", "profile", "Default", "user-data", "browser-profile"]
        let chosen: String
        if genericLeaves.contains(leaf), components.count >= 2 {
            chosen = components[components.count - 2]
        } else {
            chosen = leaf
        }
        let clean = chosen.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }
        guard !clean.isEmpty else { return nil }
        return String(clean.prefix(28))
    }
}

public enum SimulatorControl {
    public enum ShutdownResult: Equatable, Sendable {
        case shutDown(count: Int)
        case noneBooted
        case invalidIdentifier
        case failed
    }

    private static let cacheLock = NSLock()
    private static var cachedDevices: (at: Date, signature: Set<ProcessRunKey>?, devices: [BootedSimulatorDevice])?

    /// Guard against invoking `/usr/bin/xcrun` on Macs without CoreSimulator/Xcode, which would trigger a system CLT install dialog.
    public static var isSimulatorEnvironmentInstalled: Bool {
        FileManager.default.fileExists(atPath: "/Library/Developer/CoreSimulator")
            && FileManager.default.isExecutableFile(atPath: "/usr/bin/xcrun")
    }

    public static func parseSimctlBootedJSON(_ data: Data) -> [BootedSimulatorDevice] {
        struct Root: Decodable {
            struct Device: Decodable {
                let udid: String
                let name: String
                let state: String
            }
            let devices: [String: [Device]]
        }
        guard let decoded = try? JSONDecoder().decode(Root.self, from: data) else { return [] }
        var list: [BootedSimulatorDevice] = []
        for (runtimeKey, entries) in decoded.devices {
            let runtimeLabel = Self.humanRuntimeLabel(from: runtimeKey)
            for dev in entries where dev.state == "Booted" && UUID(uuidString: dev.udid) != nil {
                list.append(BootedSimulatorDevice(udid: dev.udid, name: dev.name, runtime: runtimeLabel))
            }
        }
        return list.sorted {
            if $0.name != $1.name { return $0.name < $1.name }
            return $0.udid < $1.udid
        }
    }

    public static func listBootedDevices(useCache: Bool = true) -> [BootedSimulatorDevice] {
        listBootedDevices(useCache: useCache, simulatorSignature: nil)
    }

    /// Signature-aware lookup: skips spawning `xcrun simctl` when the live set of booted
    /// `launchd_sim` / simulated-OS root processes is unchanged (refreshing at most once per 60s).
    static func listBootedDevices(
        useCache: Bool = true,
        simulatorSignature: Set<ProcessRunKey>?
    ) -> [BootedSimulatorDevice] {
        guard isSimulatorEnvironmentInstalled else { return [] }
        let now = Date()
        if useCache {
            cacheLock.lock()
            if let cached = cachedDevices {
                let age = now.timeIntervalSince(cached.at)
                if let sig = simulatorSignature, !sig.isEmpty, cached.signature == sig {
                    // Only honor the long 60s signature TTL when simctl confirmed every booted root;
                    // if a simulator was mid-boot (empty or fewer devices than launchd_sim roots),
                    // fall back to the short 4s TTL so it appears promptly once boot completes.
                    let ttl: TimeInterval = (!cached.devices.isEmpty && cached.devices.count >= sig.count) ? 60.0 : 4.0
                    if age <= ttl {
                        cacheLock.unlock()
                        return cached.devices
                    }
                }
                if simulatorSignature == nil, age <= 4.0 {
                    cacheLock.unlock()
                    return cached.devices
                }
            }
            cacheLock.unlock()
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        proc.arguments = ["simctl", "list", "devices", "booted", "-j"]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return []
        }
        guard let data = readProcessOutput(from: outPipe.fileHandleForReading, process: proc, timeout: 2.0) else {
            return []
        }
        let devices = parseSimctlBootedJSON(data)
        cacheLock.lock()
        cachedDevices = (now, simulatorSignature, devices)
        cacheLock.unlock()
        return devices
    }

    public static func invalidateCache() {
        cacheLock.lock()
        cachedDevices = nil
        cacheLock.unlock()
    }

    public static func shutdownBooted(udids: [String]? = nil) -> ShutdownResult {
        if let udids, !udids.isEmpty {
            for id in udids where UUID(uuidString: id) == nil {
                return .invalidIdentifier
            }
        }
        guard isSimulatorEnvironmentInstalled else { return .failed }

        let targets: [String]
        if let udids, !udids.isEmpty {
            targets = udids
        } else {
            let booted = listBootedDevices(useCache: false)
            if booted.isEmpty {
                return .noneBooted
            }
            targets = booted.map(\.udid)
        }

        var okCount = 0
        for udid in targets {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            proc.arguments = ["simctl", "shutdown", udid]
            let outPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
            } catch {
                continue
            }
            if readProcessOutput(from: outPipe.fileHandleForReading, process: proc, timeout: 5.0) != nil {
                okCount += 1
            }
        }
        invalidateCache()
        return okCount > 0 ? .shutDown(count: okCount) : .failed
    }

    private static func humanRuntimeLabel(from key: String) -> String {
        let suffix = key.components(separatedBy: "SimRuntime.").last ?? key
        let parts = suffix.split(separator: "-").map(String.init)
        guard let os = parts.first, parts.count >= 2 else { return suffix }
        let ver = parts.dropFirst().joined(separator: ".")
        return "\(os) \(ver)"
    }
}

public enum AutomatedBrowserExit {
    /// Terminates ONLY a verified automated/headless browser root process owned by the current user.
    /// Re-verifies start time, executable path, UID, and live `KERN_PROCARGS2` automation flags to eliminate PID-reuse risk.
    public static func terminate(_ identity: MonitoredProcessIdentity) -> MonitoredApplicationExit.Result {
        guard identity.pid > 1, identity.pid != getpid() else { return .unavailable }
        guard identity.isCurrent() else { return .identityChanged }

        var bsd = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(identity.pid, PROC_PIDTBSDINFO, 0, &bsd, expectedSize) == expectedSize,
              bsd.pbi_uid == getuid(),
              bsd.pbi_start_tvsec == identity.startSeconds,
              bsd.pbi_start_tvusec == identity.startMicroseconds
        else {
            return .identityChanged
        }

        guard let args = BrowserAutomationClassifier.readProcessArguments(pid: identity.pid),
              BrowserAutomationClassifier.classify(
                  executablePath: identity.executable,
                  appPath: identity.appPath,
                  arguments: args
              ) != nil
        else {
            return .unavailable
        }

        guard identity.isCurrent() else { return .identityChanged }
        return kill(identity.pid, SIGTERM) == 0 ? .requested : .rejected
    }
}

public enum ProcessFamilyInspector {
    private struct ProcRecord {
        let pid: Int32
        let ppid: Int32
        let uid: uid_t
        let startSec: UInt64
        let startUsec: UInt64
        let footprint: Double
        let rawPath: String
        let path: String
        let fallbackName: String
        let appPath: String?
        let bundleID: String?
        let ownerName: String

        var runKey: ProcessRunKey {
            ProcessRunKey(pid: pid, startSeconds: startSec, startMicroseconds: startUsec)
        }
    }

    public static func capture(
        cpuByPID: [Int: Double] = [:],
        gpuStatsByPID: [Int: (usage: Double, accumulatedSeconds: Double)] = [:],
        querySimulators: Bool = true,
        limit: Int = 16
    ) -> [ProcessFamilySummary] {
        guard limit > 0 else { return [] }
        guard let table = ProcessTableCache.recentOrCapture(maxAge: 2.0) else { return [] }

        var records: [Int32: ProcRecord] = [:]
        records.reserveCapacity(table.entries.count)

        var pathBuf = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        for entry in table.entries {
            let pid = entry.pid
            let rawPath = ProcessMetadataCache.readRawProcessPath(pid: pid, buffer: &pathBuf) ?? ""
            let resolvedPath: String
            let appPath: String?
            let bundleID: String?
            let ownerName: String
            if !rawPath.isEmpty {
                let meta = ProcessMetadataCache.resolveExecutable(rawPath: rawPath)
                resolvedPath = meta.resolvedExecutable
                if Self.isSimulatedOSProcess(path: resolvedPath) {
                    appPath = nil
                } else if let simApp = meta.simulatorAppPath {
                    appPath = simApp
                } else {
                    appPath = meta.appPath
                }
                bundleID = appPath == meta.appPath ? meta.bundleID : appPath.flatMap { ProcessMetadataCache.bundleMetadata(for: $0).bundleID }
                ownerName = meta.ownerName
            } else {
                resolvedPath = ""
                appPath = nil
                bundleID = nil
                ownerName = entry.fallbackName
            }

            records[pid] = ProcRecord(
                pid: pid,
                ppid: entry.ppid,
                uid: entry.uid,
                startSec: entry.startSeconds,
                startUsec: entry.startMicroseconds,
                footprint: entry.footprintBytes,
                rawPath: rawPath,
                path: resolvedPath,
                fallbackName: entry.fallbackName,
                appPath: appPath,
                bundleID: bundleID,
                ownerName: ownerName
            )
        }

        func mainExecutablePath(for appPath: String) -> String? {
            ProcessMetadataCache.bundleMetadata(for: appPath).mainExecutablePath
        }

        // Resolve browser root PIDs for multi-instance separation without merging independent main instances.
        func browserRootPID(for rec: ProcRecord) -> Int32 {
            guard let appPath = rec.appPath else { return rec.pid }
            let bundleExec = mainExecutablePath(for: appPath)
            var current = rec.pid
            var visited: Set<Int32> = [current]
            var hops = 0
            while hops < 16, let curRec = records[current] {
                if let bundleExec, curRec.path == bundleExec, !curRec.path.contains("Helper") {
                    break
                }
                let parent = curRec.ppid
                guard parent > 1, !visited.contains(parent),
                      let parentRec = records[parent],
                      parentRec.appPath == appPath
                else {
                    break
                }
                visited.insert(parent)
                current = parent
                hops += 1
            }
            return current
        }

        var browserAutomationByRoot: [Int32: BrowserAutomationInfo?] = [:]
        let currentUID = getuid()
        func automationInfo(forBrowserRoot rootPID: Int32) -> BrowserAutomationInfo? {
            if let cached = browserAutomationByRoot[rootPID] {
                return cached
            }
            guard let rootRec = records[rootPID], rootRec.uid == currentUID else {
                browserAutomationByRoot[rootPID] = .some(nil)
                return nil
            }
            let args = ProcessMetadataCache.cachedArguments(for: rootRec.runKey, rawPath: rootRec.rawPath)
            guard !args.isEmpty else {
                browserAutomationByRoot[rootPID] = .some(nil)
                return nil
            }
            let info = BrowserAutomationClassifier.classify(
                executablePath: rootRec.path,
                appPath: rootRec.appPath,
                arguments: args
            )
            browserAutomationByRoot[rootPID] = .some(info)
            return info
        }

        struct Bucket {
            var id: String
            var name: String
            var kind: ProcessFamilyKind
            var count: Int = 0
            var footprint: Double = 0
            var cpu: Double = 0
            var gpu: Double = 0
            var rootPID: Int32?
            var rootIsRegularApp: Bool = false
            var appPath: String?
            var bundleID: String?
            var automationHint: String?
            var hasSimulatedVolumeProcess: Bool = false
            var oldestStartSec: UInt64?
            var members: [(rec: ProcRecord, cpu: Double, gpu: Double, gpuAccSec: Double)] = []
        }

        let currentPID = getpid()
        let recentRunCPU = CPUProcessSampler.recentPerProcessCPU()
        var buckets: [String: Bucket] = [:]
        var simRootSignature: Set<ProcessRunKey> = []
        // Deterministic sorted PID order prevents hash-seed flip-flopping of rootPID.
        for pid in records.keys.sorted() {
            guard let rec = records[pid] else { continue }
            let runKey = "\(rec.pid):\(rec.startSec):\(rec.startUsec)"
            let procCPU = recentRunCPU[runKey] ?? cpuByPID[Int(rec.pid)] ?? 0
            let gpuStat = gpuStatsByPID[Int(rec.pid)]
            let procGPU = gpuStat?.usage ?? 0
            let procGPUAcc = gpuStat?.accumulatedSeconds ?? 0

            func appendMember(_ b: inout Bucket) {
                b.count += 1
                b.footprint += rec.footprint
                b.cpu += procCPU
                b.gpu += procGPU
                if rec.startSec > 0 {
                    if let cur = b.oldestStartSec {
                        if rec.startSec < cur { b.oldestStartSec = rec.startSec }
                    } else {
                        b.oldestStartSec = rec.startSec
                    }
                }
                b.members.append((rec: rec, cpu: procCPU, gpu: procGPU, gpuAccSec: procGPUAcc))
            }

            if Self.isSimulatorFamilyProcess(path: rec.path) {
                let key = "simulator:ios"
                var b = buckets[key] ?? Bucket(id: key, name: "iOS Simulator", kind: .iosSimulator)
                appendMember(&b)
                if Self.isSimulatedOSProcess(path: rec.path) {
                    b.hasSimulatedVolumeProcess = true
                    if rec.path.hasSuffix("/launchd_sim") || rec.ppid == 1 {
                        simRootSignature.insert(rec.runKey)
                    }
                }
                if rec.path.hasSuffix("/Simulator.app/Contents/MacOS/Simulator") {
                    b.rootPID = rec.pid
                    b.appPath = rec.appPath
                }
                buckets[key] = b
                continue
            }

            if let appPath = rec.appPath {
                let bundleMeta = ProcessMetadataCache.bundleMetadata(for: appPath)
                if BrowserAutomationClassifier.isBrowserBundle(appPath: appPath) {
                    let root = browserRootPID(for: rec)
                    let baseName = bundleMeta.displayName
                    if let autoInfo = automationInfo(forBrowserRoot: root), let rootRec = records[root] {
                        let key = "automated-browser:\(root):\(rootRec.startSec)"
                        var b = buckets[key] ?? Bucket(
                            id: key,
                            name: baseName,
                            kind: .automatedBrowser,
                            rootPID: root,
                            appPath: appPath,
                            bundleID: bundleMeta.bundleID,
                            automationHint: autoInfo.displayHint
                        )
                        appendMember(&b)
                        buckets[key] = b
                        continue
                    }
                }

                let bundleID = bundleMeta.bundleID
                let isAppleSystem = appPath.hasPrefix("/System/")
                    || ((bundleID ?? "").hasPrefix("com.apple.") && appPath != "/Applications/Xcode.app")
                let kind: ProcessFamilyKind = isAppleSystem ? .systemService : .userApp
                let key = "app:\(appPath)"
                var b = buckets[key] ?? Bucket(
                    id: key,
                    name: bundleMeta.displayName,
                    kind: kind,
                    appPath: appPath,
                    bundleID: bundleID
                )
                appendMember(&b)
                if let bundleExec = bundleMeta.mainExecutablePath, rec.path == bundleExec {
                    let isRegular = NSRunningApplication(processIdentifier: rec.pid)?.activationPolicy == .regular
                    if b.rootPID == nil || (isRegular && !b.rootIsRegularApp) {
                        b.rootPID = rec.pid
                        b.rootIsRegularApp = isRegular
                    }
                }
                buckets[key] = b
                continue
            }

            if rec.path.hasSuffix("/WindowServer") {
                let key = "sys:WindowServer"
                var b = buckets[key] ?? Bucket(id: key, name: "WindowServer", kind: .systemService, rootPID: rec.pid)
                appendMember(&b)
                buckets[key] = b
                continue
            }

            let owner = rec.ownerName
            let isSys = rec.uid == 0 || rec.path.hasPrefix("/System/") || rec.path.hasPrefix("/usr/libexec/") || rec.path.hasPrefix("/sbin/") || rec.path.hasPrefix("/usr/sbin/")
            let kind: ProcessFamilyKind = isSys ? .systemService : .cliOrDaemon
            let key = "\(kind.rawValue):\(owner):\(rec.pid)"
            var b = Bucket(
                id: key,
                name: owner,
                kind: kind,
                rootPID: rec.pid
            )
            appendMember(&b)
            buckets[key] = b
        }

        // Only query `xcrun simctl` if simulated volume processes were actually seen, gated on launchd_sim signature.
        var bootedDevices: [BootedSimulatorDevice] = []
        if querySimulators, let simBucket = buckets["simulator:ios"], simBucket.hasSimulatedVolumeProcess {
            bootedDevices = SimulatorControl.listBootedDevices(
                useCache: true,
                simulatorSignature: simRootSignature.isEmpty ? nil : simRootSignature
            )
        }
        // Drop idle simulator bucket when no simulated OS processes are booted.
        if let simBucket = buckets["simulator:ios"], !simBucket.hasSimulatedVolumeProcess, bootedDevices.isEmpty {
            buckets.removeValue(forKey: "simulator:ios")
        }

        let sortedBuckets = buckets.values.sorted {
            if $0.footprint != $1.footprint { return $0.footprint > $1.footprint }
            if $0.cpu != $1.cpu { return $0.cpu > $1.cpu }
            return $0.id < $1.id
        }

        var selectedBuckets: [Bucket] = []
        var seenIDs: Set<String> = []
        for b in sortedBuckets.prefix(limit) {
            seenIDs.insert(b.id)
            selectedBuckets.append(b)
        }
        for b in sortedBuckets.dropFirst(min(limit, sortedBuckets.count)) {
            let mustKeep = b.cpu >= 15.0 || b.gpu >= 5.0 || b.kind == .iosSimulator || b.kind == .automatedBrowser
            if mustKeep, seenIDs.insert(b.id).inserted {
                selectedBuckets.append(b)
            }
        }

        func buildMembers(for bucket: Bucket) -> [ProcessFamilyMember] {
            guard !bucket.members.isEmpty else { return [] }
            let mainExec = bucket.appPath.flatMap { mainExecutablePath(for: $0) }
            // Keep top active/memory members + oldest long-running members (bounded to 48 for UI responsiveness).
            let byLoad = bucket.members.sorted { a, b in
                let loadA = a.gpu * 2.0 + a.cpu
                let loadB = b.gpu * 2.0 + b.cpu
                if loadA != loadB { return loadA > loadB }
                if a.rec.footprint != b.rec.footprint { return a.rec.footprint > b.rec.footprint }
                return a.rec.pid < b.rec.pid
            }
            var chosen: [(rec: ProcRecord, cpu: Double, gpu: Double, gpuAccSec: Double)] = []
            var seenPIDs: Set<Int32> = []
            for item in byLoad.prefix(40) {
                if seenPIDs.insert(item.rec.pid).inserted {
                    chosen.append(item)
                }
            }
            if bucket.members.count > chosen.count {
                let byOldest = bucket.members
                    .filter { $0.rec.startSec > 0 }
                    .sorted { $0.rec.startSec < $1.rec.startSec }
                for item in byOldest where chosen.count < 48 {
                    if seenPIDs.insert(item.rec.pid).inserted {
                        chosen.append(item)
                    }
                }
            }

            var built: [ProcessFamilyMember] = []
            built.reserveCapacity(chosen.count)
            for item in chosen {
                let rec = item.rec
                let leaf = !rec.path.isEmpty ? ProcessMetadataCache.lastPathComponent(rec.path) : rec.fallbackName
                let identity: MonitoredProcessIdentity? = !rec.path.isEmpty ? MonitoredProcessIdentity(
                    pid: rec.pid,
                    startSeconds: rec.startSec,
                    startMicroseconds: rec.startUsec,
                    executable: rec.path,
                    appPath: rec.appPath,
                    bundleID: bucket.bundleID,
                    ownerName: bucket.name
                ) : nil

                let isMainExec = (mainExec != nil && rec.path == mainExec)
                let runningApp = isMainExec ? NSRunningApplication(processIdentifier: rec.pid) : nil
                let isRegularApp = runningApp?.activationPolicy == .regular
                    && bucket.bundleID != nil
                    && runningApp?.bundleIdentifier == bucket.bundleID
                    && runningApp?.bundleURL.map({ ProcessMetadataCache.canonicalPath($0.path) }) == rec.appPath
                    && runningApp?.executableURL.map({ ProcessMetadataCache.canonicalPath($0.path) }) == rec.path
                let isAutoBrowserRoot = (bucket.kind == .automatedBrowser && bucket.rootPID == rec.pid)

                // Read argv via lifetime cache keyed by (pid, startSec, startUsec, rawPath).
                let args: [String]
                if rec.uid == currentUID, rec.pid != currentPID, !isRegularApp, !rec.path.isEmpty {
                    args = ProcessMetadataCache.cachedArguments(for: rec.runKey, rawPath: rec.rawPath)
                } else {
                    args = []
                }

                let role = ProcessSubprocessClassifier.classify(
                    executablePath: rec.path,
                    appPath: rec.appPath,
                    bundleID: bucket.bundleID,
                    mainExecutablePath: mainExec,
                    arguments: args,
                    isRegularUserApp: isRegularApp,
                    isAutomatedBrowser: isAutoBrowserRoot,
                    uid: rec.uid,
                    currentUID: currentUID,
                    pid: rec.pid,
                    currentPID: currentPID
                )

                let directAction: MonitorDirectProcessAction? = {
                    guard let identity,
                          rec.uid == currentUID,
                          rec.pid > 1,
                          rec.pid != currentPID
                    else { return nil }
                    switch role {
                    case .systemService:
                        return nil
                    case .gpuHelper:
                        return .resetGPUProcess(identity)
                    case .rendererHelper:
                        return .terminateRenderer(identity)
                    case .automatedBrowser:
                        return .terminateAutomatedBrowser(identity)
                    case .mainApp:
                        if isRegularApp,
                           let bid = bucket.bundleID?.lowercased(),
                           !bid.hasPrefix("com.apple."),
                           !bid.hasPrefix("com.macdefier.") {
                            return .quitApplication(identity)
                        }
                        return nil
                    case .extensionOrPlugin, .languageServer, .networkService, .mediaService, .utilityHelper, .backgroundWorker:
                        guard !isRegularApp,
                              RunawayProcessClassifier.isSafeUserBackgroundProcess(
                                  executablePath: rec.path,
                                  appPath: rec.appPath,
                                  bundleID: bucket.bundleID,
                                  uid: rec.uid,
                                  currentUID: currentUID,
                                  pid: rec.pid,
                                  currentPID: currentPID
                              )
                        else { return nil }
                        return .terminateBackgroundProcess(identity)
                    }
                }()

                built.append(ProcessFamilyMember(
                    pid: Int(rec.pid),
                    name: leaf,
                    role: role,
                    cpuUsage: item.cpu,
                    gpuUsage: item.gpu,
                    cumulativeGPUSeconds: item.gpuAccSec,
                    footprintBytes: rec.footprint,
                    startSeconds: rec.startSec,
                    startMicroseconds: rec.startUsec,
                    isMainProcess: role == .mainApp || bucket.rootPID == rec.pid,
                    identity: identity,
                    directAction: directAction
                ))
            }
            return built
        }

        var result: [ProcessFamilySummary] = []
        result.reserveCapacity(selectedBuckets.count)
        for b in selectedBuckets {
            let rootIdentity: MonitoredProcessIdentity? = b.rootPID.flatMap { rootPID in
                if let rec = records[rootPID], !rec.path.isEmpty {
                    return MonitoredProcessIdentity(
                        pid: rec.pid,
                        startSeconds: rec.startSec,
                        startMicroseconds: rec.startUsec,
                        executable: rec.path,
                        appPath: rec.appPath,
                        bundleID: rec.bundleID ?? b.bundleID,
                        ownerName: rec.ownerName
                    )
                }
                return MonitoredProcessIdentity.read(pid: rootPID)
            }
            let hasActiveSim = b.kind == .iosSimulator && (b.hasSimulatedVolumeProcess || !bootedDevices.isEmpty)
            result.append(ProcessFamilySummary(
                id: b.id,
                name: b.name,
                kind: b.kind,
                processCount: b.count,
                footprintBytes: b.footprint,
                cpuUsage: b.cpu,
                rootPID: b.rootPID.map(Int.init),
                rootIdentity: rootIdentity,
                appPath: b.appPath,
                bundleID: b.bundleID,
                automationHint: b.automationHint,
                bootedSimulators: b.kind == .iosSimulator ? bootedDevices : [],
                hasActiveSimulatedOS: hasActiveSim,
                oldestStartSeconds: b.oldestStartSec,
                members: buildMembers(for: b)
            ))
        }
        return result
    }

    private static func safeTupleString<T>(_ tuple: T) -> String? {
        withUnsafeBytes(of: tuple) { raw in
            let prefix = raw.prefix { $0 != 0 }
            guard !prefix.isEmpty else { return nil }
            return String(decoding: prefix, as: UTF8.self)
        }
    }

    static func isSimulatedOSProcess(path: String) -> Bool {
        path.hasPrefix("/Library/Developer/CoreSimulator/Volumes/")
            || path.contains("/CoreSimulator/Profiles/Runtimes/")
    }

    static func isSimulatorHostGUI(path: String) -> Bool {
        path.hasSuffix("/Applications/Simulator.app/Contents/MacOS/Simulator")
            || path.contains("/Applications/Simulator.app/Contents/")
    }

    static func isSimulatorFamilyProcess(path: String) -> Bool {
        isSimulatedOSProcess(path: path) || isSimulatorHostGUI(path: path)
    }

    private static func displayAppName(appPath: String) -> String {
        if let bundle = Bundle(path: appPath) {
            if let disp = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, !disp.isEmpty {
                return disp
            }
            if let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String, !name.isEmpty {
                return name
            }
        }
        return URL(fileURLWithPath: appPath).deletingPathExtension().lastPathComponent
    }
}
