import AppKit
import Darwin
import Foundation

/// Identity is captured at sample time, never reconstructed from a historical PID alone.
public struct MonitoredProcessIdentity: Codable, Hashable, Sendable, Identifiable {
    public var pid: Int32
    public var startSeconds: UInt64
    public var startMicroseconds: UInt64
    public var executable: String
    public var appPath: String?
    public var bundleID: String?
    public var ownerName: String
    public var id: String { "\(pid):\(startSeconds):\(startMicroseconds):\(executable)" }

    public var startDate: Date {
        Date(timeIntervalSince1970: Double(startSeconds) + Double(startMicroseconds) / 1_000_000.0)
    }

    public func elapsedSeconds(at now: Date = Date()) -> TimeInterval {
        guard startSeconds > 0 else { return 0 }
        return max(0, now.timeIntervalSince(startDate))
    }

    public init(
        pid: Int32,
        startSeconds: UInt64,
        startMicroseconds: UInt64,
        executable: String,
        appPath: String? = nil,
        bundleID: String? = nil,
        ownerName: String
    ) {
        self.pid = pid
        self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds
        self.executable = executable
        self.appPath = appPath
        self.bundleID = bundleID
        self.ownerName = ownerName
    }

    public static func read(pid: Int32) -> Self? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard let rawPath = ProcessMetadataCache.readRawProcessPath(pid: pid, buffer: &buffer) else { return nil }
        let meta = ProcessMetadataCache.resolveExecutable(rawPath: rawPath)
        return .init(
            pid: pid,
            startSeconds: info.pbi_start_tvsec,
            startMicroseconds: info.pbi_start_tvusec,
            executable: meta.resolvedExecutable,
            appPath: meta.appPath,
            bundleID: meta.bundleID,
            ownerName: meta.ownerName
        )
    }

    /// Live-verifies PID, start timestamp, and canonical executable path without relying on caches.
    public func isCurrent() -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_start_tvsec == startSeconds,
              info.pbi_start_tvusec == startMicroseconds
        else {
            return false
        }
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard let rawPath = ProcessMetadataCache.readRawProcessPath(pid: pid, buffer: &buffer) else {
            return false
        }
        return ProcessMetadataCache.canonicalPath(rawPath) == executable
    }
}

/// The application supplies already-scanned CLI package roots. MonitorKit has no CleanupKit dependency.
public enum ProcessOwnerRegistry {
    private static let lock = NSLock()
    private static var roots: [String: String] = [:]
    public static func replaceCLIInventory(_ inventory: [String: String]) {
        let resolved = inventory.reduce(into: [String: String]()) { result, item in
            let path = ProcessMetadataCache.canonicalPath(item.key)
            if path != "/", !path.isEmpty { result[path] = item.value }
        }
        lock.lock(); roots = resolved; lock.unlock()
        ProcessMetadataCache.bumpOwnerRegistryGeneration()
    }
    static func owner(for path: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return roots.filter { path == $0.key || path.hasPrefix($0.key + "/") }
            .max(by: { $0.key.count < $1.key.count })?.value
    }
}

/// Shared normal-quit primitive. Callers show confirmation before invoking it.
@MainActor public enum MonitoredApplicationExit {
    public enum Result: String, Codable, Sendable { case requested, identityChanged, unavailable, rejected }
    public static func request(_ identity: MonitoredProcessIdentity) -> Result {
        guard identity.isCurrent() else { return .identityChanged }
        guard identity.pid > 1, identity.pid != getpid(),
              let app = NSRunningApplication(processIdentifier: identity.pid),
              app.activationPolicy == .regular,
              let bid = app.bundleIdentifier, bid == identity.bundleID,
              !bid.hasPrefix("com.apple."), !bid.hasPrefix("com.macdefier."),
              app.bundleURL?.resolvingSymlinksInPath().path == identity.appPath,
              app.executableURL?.resolvingSymlinksInPath().path == identity.executable else { return .unavailable }
        // Recheck after resolving AppKit metadata as well as after the user's confirmation.
        guard identity.isCurrent() else { return .identityChanged }
        return app.terminate() ? .requested : .rejected
    }
}
