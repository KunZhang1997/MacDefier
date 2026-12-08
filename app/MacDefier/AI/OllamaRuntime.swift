import CryptoKit
import Foundation

/// Reuses the existing daemon/CLI, then falls back to an app-managed runtime.
/// Version and SHA-256 use SpeakSend's pinned official macOS archive.
@MainActor
enum OllamaRuntime {
    static let version = "v0.33.1"
    static let archiveURL = URL(string: "https://github.com/ollama/ollama/releases/download/v0.33.1/ollama-darwin.tgz")!
    static let archiveSHA256 = "6c4ff73ee47b1d8971cf80df3b7db4fc4284cfcdffdfe09c014e12cd72bacf83"
    private static var daemons: [String: Process] = [:]
    private static var inFlightInstallTask: Task<URL, Error>?

    private static var managedRuntimeRoot: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.macdefier.app", isDirectory: true)
            .appendingPathComponent("runtime/ollama", isDirectory: true)
    }

    private static func existingLocalExecutable() -> URL? {
        let paths = ["/opt/homebrew/bin/ollama", "/usr/local/bin/ollama",
                     "/Applications/Ollama.app/Contents/Resources/ollama"]
        if let path = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return URL(fileURLWithPath: path)
        }
        let target = managedRuntimeRoot.appendingPathComponent(version, isDirectory: true)
        return locateExecutable(in: target)
    }

    /// Lightweight wake for interactive chat: starts an ALREADY-INSTALLED local Ollama daemon
    /// if stopped, but NEVER initiates a network runtime download from GitHub in the background.
    static func wakeInstalledDaemonIfAvailable(endpoint: String) async throws {
        guard let probe = try? OllamaEndpoint.apiURL(endpoint, path: "tags") else { return }
        if await reachable(probe) { return }
        try Task.checkCancellation()
        guard probe.scheme == "http", probe.port == 11_434, probe.path == "/api/tags" else { return }
        guard let executable = existingLocalExecutable() else { return }
        try await startDaemonIfNeeded(executable: executable, probe: probe)
    }

    static func ensureReady(endpoint: String,
                            onStage: @escaping @MainActor (OllamaModelManager.Stage) -> Void) async throws {
        let probe = try OllamaEndpoint.apiURL(endpoint, path: "tags")
        if await reachable(probe) { return }
        try Task.checkCancellation()
        // A custom endpoint belongs to its configured server; never start a
        // different default daemon and pretend it fulfilled that configuration.
        guard probe.scheme == "http", probe.port == 11_434,
              probe.path == "/api/tags" else { throw OllamaModelFailure.unavailable }
        let executable: URL
        if let existing = existingLocalExecutable() {
            executable = existing
        } else {
            onStage(.runtimeDownload)
            executable = try await installRuntime()
        }
        try Task.checkCancellation()
        onStage(.starting)
        try await startDaemonIfNeeded(executable: executable, probe: probe)
    }

    private static func startDaemonIfNeeded(executable: URL, probe: URL) async throws {
        let host = probe.host ?? "127.0.0.1"
        let address = "\(host.contains(":") ? "[\(host)]" : host):11434"
        if daemons[address]?.isRunning != true {
            let process = Process()
            process.executableURL = executable
            process.arguments = ["serve"]
            var env = ProcessInfo.processInfo.environment
            env["OLLAMA_HOST"] = address
            env.removeValue(forKey: "OLLAMA_MODELS") // reuse the user's existing library
            // Conservative Apple Silicon performance tuning (respect user-defined overrides).
            #if arch(arm64)
            if env["OLLAMA_FLASH_ATTENTION"] == nil { env["OLLAMA_FLASH_ATTENTION"] = "1" }
            #endif
            if env["OLLAMA_MAX_LOADED_MODELS"] == nil { env["OLLAMA_MAX_LOADED_MODELS"] = "1" }
            process.environment = env
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do { try process.run() }
            catch { throw OllamaModelFailure.runtimeStart }
            daemons[address] = process
        }
        // Exponential backoff probe (100ms → 500ms) cuts cold daemon start wait 3-4x.
        let delaysMs: [UInt64] = [100, 150, 200, 300, 400]
        for attempt in 0..<45 {
            try Task.checkCancellation()
            if await reachable(probe) { return }
            let delay = attempt < delaysMs.count ? delaysMs[attempt] : 500
            try await Task.sleep(nanoseconds: delay * 1_000_000)
        }
        throw OllamaModelFailure.runtimeStart
    }

    static func shutdown() {
        // Only processes started by this MacDefier instance are owned here.
        for process in daemons.values where process.isRunning { process.terminate() }
        daemons.removeAll()
    }

    private static func reachable(_ url: URL) async -> Bool {
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        // A redirect is not proof that the intended local daemon is running.
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, http.url == url else { return false }
        return http.statusCode == 200
    }

    private static func installRuntime() async throws -> URL {
        let root = managedRuntimeRoot
        let target = root.appendingPathComponent(version, isDirectory: true)
        if let existing = locateExecutable(in: target) { return existing }
        // Coalesce concurrent installs so two callers never race on the same target directory.
        if let running = inFlightInstallTask {
            return try await withTaskCancellationHandler {
                try await running.value
            } onCancel: {
                // Do not cancel the shared download if another caller still needs it.
            }
        }
        let task = Task<URL, Error> {
            var request = URLRequest(url: archiveURL)
            request.timeoutInterval = 120
            let downloaded: URL
            do {
                let (file, response) = try await URLSession.shared.download(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    try? FileManager.default.removeItem(at: file)
                    throw OllamaModelFailure.runtimeDownload
                }
                downloaded = file
            } catch is CancellationError { throw CancellationError() }
            catch { throw OllamaModelFailure.runtimeDownload }
            defer { try? FileManager.default.removeItem(at: downloaded) }
            let expectedDigest = archiveSHA256
            // Run blocking tar extraction on a GCD utility queue instead of the Swift Concurrency cooperative pool.
            let cancelledBox = CancellationBox()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async {
                        do {
                            let url = try installArchive(
                                downloaded,
                                root: root,
                                target: target,
                                expectedSHA256: expectedDigest,
                                isCancelled: { cancelledBox.isCancelled }
                            )
                            continuation.resume(returning: url)
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            } onCancel: {
                cancelledBox.cancel()
            }
        }
        inFlightInstallTask = task
        defer { inFlightInstallTask = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private final class CancellationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return flag
        }
        func cancel() {
            lock.lock()
            flag = true
            lock.unlock()
        }
    }

    nonisolated static func installArchive(_ archive: URL, root: URL, target: URL,
                                           expectedSHA256: String,
                                           isCancelled: () -> Bool = { Task.isCancelled }) throws -> URL {
        let fm = FileManager.default
        let handle = try FileHandle(forReadingFrom: archive)
        defer { try? handle.close() }
        var hash = SHA256()
        while let bytes = try handle.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            if isCancelled() { throw CancellationError() }
            hash.update(data: bytes)
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == expectedSHA256.lowercased() else { throw OllamaModelFailure.runtimeChecksum }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let stage = root.appendingPathComponent(".install-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-xzf", archive.path, "-C", stage.path]
        tar.standardOutput = FileHandle.nullDevice
        tar.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        tar.terminationHandler = { _ in exited.signal() }
        defer { tar.terminationHandler = nil }
        do { try tar.run() }
        catch { throw OllamaModelFailure.runtimeInstall }
        let deadline = Date().addingTimeInterval(120)
        while tar.isRunning {
            if isCancelled() || Date() > deadline {
                tar.terminate()
                _ = exited.wait(timeout: .now() + 1.0)
                if tar.isRunning {
                    kill(tar.processIdentifier, SIGKILL)
                    _ = exited.wait(timeout: .now() + 0.5)
                }
                if isCancelled() { throw CancellationError() }
                throw OllamaModelFailure.runtimeInstall
            }
            if exited.wait(timeout: .now() + 0.25) == .success { break }
        }
        guard tar.terminationStatus == 0, locateExecutable(in: stage) != nil else {
            throw OllamaModelFailure.runtimeInstall
        }
        if isCancelled() { throw CancellationError() }
        if let existing = locateExecutable(in: target) { return existing }
        // An incomplete previous install is retained until the verified one is in place.
        let previous = root.appendingPathComponent(".previous-" + UUID().uuidString)
        let hadPrevious = fm.fileExists(atPath: target.path)
        if hadPrevious { try fm.moveItem(at: target, to: previous) }
        do { try fm.moveItem(at: stage, to: target) }
        catch {
            if hadPrevious { try? fm.moveItem(at: previous, to: target) }
            throw OllamaModelFailure.runtimeInstall
        }
        if hadPrevious { try? fm.removeItem(at: previous) }
        guard let installed = locateExecutable(in: target) else { throw OllamaModelFailure.runtimeInstall }
        return installed
    }

    nonisolated private static func locateExecutable(in directory: URL) -> URL? {
        let fm = FileManager.default
        guard let entries = fm.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey],
                                          options: [.skipsHiddenFiles]) else { return nil }
        let files = entries.compactMap { $0 as? URL }
        // Current archive needs its companion runner, not just a CLI binary.
        guard files.contains(where: { $0.lastPathComponent == "llama-server" && fm.isExecutableFile(atPath: $0.path) }) else { return nil }
        return files.first { $0.lastPathComponent == "ollama" && fm.isExecutableFile(atPath: $0.path) }
    }
}
