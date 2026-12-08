import Darwin
import Foundation
import XCTest
@testable import MonitorKit

final class RunawayProcessInspectorTests: XCTestCase {
    private let rendererExec = "/Applications/Antigravity.app/Contents/Frameworks/Antigravity Helper (Renderer).app/Contents/MacOS/Antigravity Helper (Renderer)"
    private let gpuExec = "/Applications/Antigravity.app/Contents/Frameworks/Antigravity Helper.app/Contents/MacOS/Antigravity Helper"
    private let mainExec = "/Applications/Antigravity.app/Contents/MacOS/Antigravity"
    private let appPath = "/Applications/Antigravity.app"
    private let bundleID = "com.google.antigravity"

    func testColdStartDetectsLongSpinningElectronRendererWithZeroDiskOutput() {
        let input = RunawayProcessCandidateInput(
            pid: 87776,
            uid: 501,
            currentPID: 1000,
            currentUID: 501,
            executablePath: rendererExec,
            appPath: appPath,
            bundleID: bundleID,
            mainExecutablePath: mainExec,
            arguments: [rendererExec, "--type=renderer", "--lang=zh-CN"],
            isRegularUserApp: false,
            isAutomatedBrowser: false,
            cpuUsage: 104.2,
            cumulativeCPUSeconds: 12.5 * 3600,
            elapsedSeconds: 12.6 * 3600,
            diskReadBytesPerSec: 0,
            diskWriteBytesPerSec: 0,
            gpuUsage: 0,
            observedHighSeconds: 0
        )

        let result = RunawayProcessClassifier.evaluate(input)
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.role, .rendererHelper)
        XCTAssertEqual(result?.remediation, .terminateRendererSubprocess)
        XCTAssertGreaterThan(result?.burnRatio ?? 0, 0.9)
    }

    func testActiveDiskOrGPUWorkloadIsNotFlaggedAsZeroOutputRunaway() {
        // Active disk writer (e.g., compiler / exporter / archive job) -> must NOT flag
        let diskHeavy = RunawayProcessCandidateInput(
            pid: 41001,
            uid: 501,
            currentPID: 1000,
            currentUID: 501,
            executablePath: rendererExec,
            appPath: appPath,
            bundleID: bundleID,
            mainExecutablePath: mainExec,
            arguments: [rendererExec, "--type=renderer"],
            isRegularUserApp: false,
            isAutomatedBrowser: false,
            cpuUsage: 98.0,
            cumulativeCPUSeconds: 3600,
            elapsedSeconds: 3600,
            diskReadBytesPerSec: 20_000,
            diskWriteBytesPerSec: 120_000,
            gpuUsage: 0,
            observedHighSeconds: 1200
        )
        XCTAssertNil(RunawayProcessClassifier.evaluate(diskHeavy))

        // Active GPU inference (e.g., local LLM / 3D render) -> must NOT flag
        let gpuHeavy = RunawayProcessCandidateInput(
            pid: 41002,
            uid: 501,
            currentPID: 1000,
            currentUID: 501,
            executablePath: "/usr/local/bin/ollama",
            appPath: nil,
            bundleID: nil,
            mainExecutablePath: nil,
            arguments: ["ollama", "serve"],
            isRegularUserApp: false,
            isAutomatedBrowser: false,
            cpuUsage: 110.0,
            cumulativeCPUSeconds: 3600,
            elapsedSeconds: 3600,
            diskReadBytesPerSec: 0,
            diskWriteBytesPerSec: 0,
            gpuUsage: 65.0,
            observedHighSeconds: 1200
        )
        XCTAssertNil(RunawayProcessClassifier.evaluate(gpuHeavy))
    }

    func testShortSpikesAndHealthyWindowsAreNotFlagged() {
        // Healthy main window renderer: low live CPU even if cumulative CPU is large
        let healthyWindow = RunawayProcessCandidateInput(
            pid: 47510,
            uid: 501,
            currentPID: 1000,
            currentUID: 501,
            executablePath: rendererExec,
            appPath: appPath,
            bundleID: bundleID,
            mainExecutablePath: mainExec,
            arguments: [rendererExec, "--type=renderer"],
            isRegularUserApp: false,
            isAutomatedBrowser: false,
            cpuUsage: 6.9,
            cumulativeCPUSeconds: 2.5 * 3600,
            elapsedSeconds: 23.7 * 3600,
            diskReadBytesPerSec: 0,
            diskWriteBytesPerSec: 0
        )
        XCTAssertNil(RunawayProcessClassifier.evaluate(healthyWindow))

        // Short 2-minute CPU burst on a newly spawned process -> not runaway yet
        let shortBurst = RunawayProcessCandidateInput(
            pid: 51200,
            uid: 501,
            currentPID: 1000,
            currentUID: 501,
            executablePath: rendererExec,
            appPath: appPath,
            bundleID: bundleID,
            mainExecutablePath: mainExec,
            arguments: [rendererExec, "--type=renderer"],
            isRegularUserApp: false,
            isAutomatedBrowser: false,
            cpuUsage: 100.0,
            cumulativeCPUSeconds: 120,
            elapsedSeconds: 120,
            diskReadBytesPerSec: 0,
            diskWriteBytesPerSec: 0,
            observedHighSeconds: 120
        )
        XCTAssertNil(RunawayProcessClassifier.evaluate(shortBurst))

        // Long-lived 48h app spiking for 10s (low lifetime burn ratio) -> not flagged yet
        var oldTabSpiking = RunawayProcessCandidateInput(
            pid: 51201,
            uid: 501,
            currentPID: 1000,
            currentUID: 501,
            executablePath: rendererExec,
            appPath: appPath,
            bundleID: bundleID,
            mainExecutablePath: mainExec,
            arguments: [rendererExec, "--type=renderer"],
            isRegularUserApp: false,
            isAutomatedBrowser: false,
            cpuUsage: 96.0,
            cumulativeCPUSeconds: 2400, // 40m over 48h -> burnRatio ~0.014
            elapsedSeconds: 48 * 3600,
            diskReadBytesPerSec: 0,
            diskWriteBytesPerSec: 0,
            observedHighSeconds: 10
        )
        XCTAssertNil(RunawayProcessClassifier.evaluate(oldTabSpiking))

        // Once continuously pinned >= 60s with heavy cumulative burn -> flagged!
        oldTabSpiking.observedHighSeconds = 65
        let confirmed = RunawayProcessClassifier.evaluate(oldTabSpiking)
        XCTAssertEqual(confirmed?.role, .rendererHelper)
        XCTAssertEqual(confirmed?.remediation, .terminateRendererSubprocess)
    }

    func testRoleSafetyProtectsGPUUtilityMainAppAppleAndMacDefierSelf() {
        // CPU-spinning GPU helper maps to lossless resetGPUProcess (never renderer kill)
        let gpuHelper = RunawayProcessCandidateInput(
            pid: 47491,
            uid: 501,
            currentPID: 1000,
            currentUID: 501,
            executablePath: gpuExec,
            appPath: appPath,
            bundleID: bundleID,
            mainExecutablePath: mainExec,
            arguments: [gpuExec, "--type=gpu-process"],
            isRegularUserApp: false,
            isAutomatedBrowser: false,
            cpuUsage: 96.0,
            cumulativeCPUSeconds: 13 * 3600,
            elapsedSeconds: 23 * 3600,
            diskReadBytesPerSec: 0,
            diskWriteBytesPerSec: 0,
            observedHighSeconds: 120
        )
        let gpuRes = RunawayProcessClassifier.evaluate(gpuHelper)
        XCTAssertEqual(gpuRes?.role, .gpuHelper)
        XCTAssertEqual(gpuRes?.remediation, .resetGPUProcess)

        // Third-party user CLI/utility helper maps to terminateBackgroundProcess
        let utilityHelper = RunawayProcessCandidateInput(
            pid: 47492,
            uid: 501,
            currentPID: 1000,
            currentUID: 501,
            executablePath: gpuExec,
            appPath: appPath,
            bundleID: bundleID,
            mainExecutablePath: mainExec,
            arguments: [gpuExec, "--type=utility"],
            isRegularUserApp: false,
            isAutomatedBrowser: false,
            cpuUsage: 96.0,
            cumulativeCPUSeconds: 13 * 3600,
            elapsedSeconds: 23 * 3600,
            diskReadBytesPerSec: 0,
            diskWriteBytesPerSec: 0,
            observedHighSeconds: 120
        )
        let utilRes = RunawayProcessClassifier.evaluate(utilityHelper)
        XCTAssertEqual(utilRes?.role, .cliOrHelper)
        XCTAssertEqual(utilRes?.remediation, .terminateBackgroundProcess)

        // System /usr/bin/* tool stays inspectOnly (blocked from direct background termination)
        let usrBinTool = RunawayProcessCandidateInput(
            pid: 47493,
            uid: 501,
            currentPID: 1000,
            currentUID: 501,
            executablePath: "/usr/bin/python3",
            appPath: nil,
            bundleID: nil,
            mainExecutablePath: nil,
            arguments: ["/usr/bin/python3", "spin.py"],
            isRegularUserApp: false,
            isAutomatedBrowser: false,
            cpuUsage: 99.0,
            cumulativeCPUSeconds: 3600,
            elapsedSeconds: 3600,
            diskReadBytesPerSec: 0,
            diskWriteBytesPerSec: 0,
            observedHighSeconds: 120
        )
        let usrBinRes = RunawayProcessClassifier.evaluate(usrBinTool)
        XCTAssertEqual(usrBinRes?.role, .cliOrHelper)
        XCTAssertEqual(usrBinRes?.remediation, .inspectOnly)

        // Regular GUI third-party app gets quitApplication (not surgical renderer kill)
        let regularApp = RunawayProcessCandidateInput(
            pid: 51193,
            uid: 501,
            currentPID: 1000,
            currentUID: 501,
            executablePath: "/Applications/SpeakSend.app/Contents/MacOS/SpeakSend",
            appPath: "/Applications/SpeakSend.app",
            bundleID: "com.example.speaksend",
            mainExecutablePath: "/Applications/SpeakSend.app/Contents/MacOS/SpeakSend",
            arguments: ["/Applications/SpeakSend.app/Contents/MacOS/SpeakSend"],
            isRegularUserApp: true,
            isAutomatedBrowser: false,
            cpuUsage: 92.0,
            cumulativeCPUSeconds: 3600,
            elapsedSeconds: 4000,
            diskReadBytesPerSec: 0,
            diskWriteBytesPerSec: 0
        )
        let appRes = RunawayProcessClassifier.evaluate(regularApp)
        XCTAssertEqual(appRes?.role, .userApp)
        XCTAssertEqual(appRes?.remediation, .quitApplication)

        // System, Apple bundle, MacDefier self, different UID, and current PID are strictly excluded
        var appleProc = regularApp
        appleProc.bundleID = "com.apple.Safari"
        XCTAssertNil(RunawayProcessClassifier.evaluate(appleProc))

        var selfBundle = regularApp
        selfBundle.bundleID = "com.macdefier.app"
        XCTAssertNil(RunawayProcessClassifier.evaluate(selfBundle))

        var rootOwned = regularApp
        rootOwned.uid = 0
        XCTAssertNil(RunawayProcessClassifier.evaluate(rootOwned))

        var selfPID = regularApp
        selfPID.pid = 1000
        XCTAssertNil(RunawayProcessClassifier.evaluate(selfPID))

        // Strict isRendererHelper & isGPUHelper reject malformed dual --type flags, missing mainExecutablePath, and paths outside Contents/
        XCTAssertFalse(RunawayProcessClassifier.isRendererHelper(
            executablePath: rendererExec,
            appPath: appPath,
            bundleID: bundleID,
            mainExecutablePath: mainExec,
            arguments: [rendererExec, "--type=renderer", "--type=gpu-process"]
        ))
        XCTAssertFalse(RunawayProcessClassifier.isRendererHelper(
            executablePath: rendererExec,
            appPath: appPath,
            bundleID: bundleID,
            mainExecutablePath: nil,
            arguments: [rendererExec, "--type=renderer"]
        ))
        XCTAssertFalse(RunawayProcessClassifier.isRendererHelper(
            executablePath: "/tmp/Fake Helper",
            appPath: appPath,
            bundleID: bundleID,
            mainExecutablePath: mainExec,
            arguments: ["/tmp/Fake Helper", "--type=renderer"]
        ))
        XCTAssertTrue(RunawayProcessClassifier.isGPUHelper(
            executablePath: gpuExec,
            appPath: appPath,
            bundleID: bundleID,
            mainExecutablePath: mainExec,
            arguments: [gpuExec, "--type=gpu-process", "--gpu-sandbox-start-early"]
        ))
        XCTAssertFalse(RunawayProcessClassifier.isGPUHelper(
            executablePath: gpuExec,
            appPath: appPath,
            bundleID: bundleID,
            mainExecutablePath: nil,
            arguments: [gpuExec, "--type=gpu-process"]
        ))
        XCTAssertFalse(RunawayProcessClassifier.isGPUHelper(
            executablePath: mainExec,
            appPath: appPath,
            bundleID: bundleID,
            mainExecutablePath: mainExec,
            arguments: [mainExec, "--type=gpu-process"]
        ))
    }

    func testGPUPinnedHelperDetectedEvenWithLowCPUAndRespawnSustainedLoad() {
        // Long-running GPU helper pegged at 97% GPU with 33.7h cumulative GPU time and low CPU -> cold-start detect!
        let pinnedGPU = RunawayProcessCandidateInput(
            pid: 47491,
            uid: 501,
            currentPID: 1000,
            currentUID: 501,
            executablePath: gpuExec,
            appPath: appPath,
            bundleID: bundleID,
            mainExecutablePath: mainExec,
            arguments: [gpuExec, "--type=gpu-process"],
            isRegularUserApp: false,
            isAutomatedBrowser: false,
            cpuUsage: 18.0,
            cumulativeCPUSeconds: 1800,
            elapsedSeconds: 36 * 3600,
            diskReadBytesPerSec: 0,
            diskWriteBytesPerSec: 0,
            gpuUsage: 97.0,
            cumulativeGPUSeconds: 33.7 * 3600,
            observedHighSeconds: 0,
            observedHighGPUSeconds: 0
        )
        let res = RunawayProcessClassifier.evaluate(pinnedGPU)
        XCTAssertEqual(res?.role, .gpuHelper)
        XCTAssertEqual(res?.remediation, .resetGPUProcess)

        // Freshly respawned GPU helper spiking briefly (10s) -> wait before flagging
        var respawned = pinnedGPU
        respawned.pid = 7528
        respawned.gpuUsage = 82.0
        respawned.cumulativeGPUSeconds = 12.0
        respawned.observedHighGPUSeconds = 10.0
        XCTAssertNil(RunawayProcessClassifier.evaluate(respawned))

        // Sustained >= 45s on respawned GPU helper -> flagged for reset!
        respawned.observedHighGPUSeconds = 50.0
        let respawnRes = RunawayProcessClassifier.evaluate(respawned)
        XCTAssertEqual(respawnRes?.role, .gpuHelper)
        XCTAssertEqual(respawnRes?.remediation, .resetGPUProcess)

        // Non-GPU-helper active GPU inference (e.g. llama-server) must NOT be falsely flagged as runaway
        let llamaServer = RunawayProcessCandidateInput(
            pid: 1402,
            uid: 501,
            currentPID: 1000,
            currentUID: 501,
            executablePath: "/Applications/Ollama.app/Contents/Resources/llama-server",
            appPath: "/Applications/Ollama.app",
            bundleID: "com.electron.ollama",
            mainExecutablePath: "/Applications/Ollama.app/Contents/MacOS/Ollama",
            arguments: ["llama-server", "--model", "qwen"],
            isRegularUserApp: false,
            isAutomatedBrowser: false,
            cpuUsage: 42.0,
            cumulativeCPUSeconds: 4000,
            elapsedSeconds: 10000,
            diskReadBytesPerSec: 0,
            diskWriteBytesPerSec: 0,
            gpuUsage: 90.0,
            cumulativeGPUSeconds: 5000,
            observedHighSeconds: 0,
            observedHighGPUSeconds: 600
        )
        XCTAssertNil(RunawayProcessClassifier.evaluate(llamaServer))
    }

    func testSafeUserBackgroundProcessGate() {
        XCTAssertTrue(RunawayProcessClassifier.isSafeUserBackgroundProcess(
            executablePath: "/Applications/Ollama.app/Contents/Resources/llama-server",
            appPath: "/Applications/Ollama.app",
            bundleID: "com.electron.ollama",
            uid: 501,
            currentUID: 501,
            pid: 1402,
            currentPID: 1000
        ))
        XCTAssertTrue(RunawayProcessClassifier.isSafeUserBackgroundProcess(
            executablePath: "/opt/homebrew/bin/node",
            appPath: nil,
            bundleID: nil,
            uid: 501,
            currentUID: 501,
            pid: 1403,
            currentPID: 1000
        ))
        XCTAssertFalse(RunawayProcessClassifier.isSafeUserBackgroundProcess(
            executablePath: "/usr/bin/python3",
            appPath: nil,
            bundleID: nil,
            uid: 501,
            currentUID: 501,
            pid: 1404,
            currentPID: 1000
        ))
        XCTAssertFalse(RunawayProcessClassifier.isSafeUserBackgroundProcess(
            executablePath: "/bin/zsh",
            appPath: nil,
            bundleID: nil,
            uid: 501,
            currentUID: 501,
            pid: 1405,
            currentPID: 1000
        ))
        XCTAssertFalse(RunawayProcessClassifier.isSafeUserBackgroundProcess(
            executablePath: "/System/Library/CoreServices/WindowServer",
            appPath: nil,
            bundleID: "com.apple.WindowServer",
            uid: 501,
            currentUID: 501,
            pid: 1406,
            currentPID: 1000
        ))
        XCTAssertFalse(RunawayProcessClassifier.isSafeUserBackgroundProcess(
            executablePath: "/Applications/MacDefier.app/Contents/MacOS/MacDefier",
            appPath: "/Applications/MacDefier.app",
            bundleID: "com.macdefier.app",
            uid: 501,
            currentUID: 501,
            pid: 1407,
            currentPID: 1000
        ))
        XCTAssertFalse(RunawayProcessClassifier.isSafeUserBackgroundProcess(
            executablePath: "/opt/homebrew/bin/node",
            appPath: nil,
            bundleID: nil,
            uid: 0,
            currentUID: 501,
            pid: 1408,
            currentPID: 1000
        ))
    }

    func testObservationTrackerIsIdempotentOnSameTimestampAndRespectsDynamicGap() {
        let tracker = RunawayObservationTracker(maxGapSeconds: 30)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        let d0 = tracker.record(highRunKeys: ["10:1:0"], at: t0)
        XCTAssertEqual(d0["10:1:0"], 0)

        // Repeated read with exact same telemetry timestamp must NOT advance duration
        let d0Repeat = tracker.record(highRunKeys: ["10:1:0"], at: t0)
        XCTAssertEqual(d0Repeat["10:1:0"], 0)

        let d1 = tracker.record(highRunKeys: ["10:1:0"], at: t0.addingTimeInterval(20))
        XCTAssertEqual(d1["10:1:0"], 20)
        let d1Repeat = tracker.record(highRunKeys: ["10:1:0"], at: t0.addingTimeInterval(20))
        XCTAssertEqual(d1Repeat["10:1:0"], 20)

        // Dynamic gap (e.g. 30s monitor refresh interval -> 75s tolerance) preserves continuity across 40s tick
        let dDynamic = tracker.record(highRunKeys: ["10:1:0"], at: t0.addingTimeInterval(60), maxGapSeconds: 75)
        XCTAssertEqual(dDynamic["10:1:0"], 60)

        // Drop below threshold -> cleared
        _ = tracker.record(highRunKeys: [], at: t0.addingTimeInterval(65))
        let d2 = tracker.record(highRunKeys: ["10:1:0"], at: t0.addingTimeInterval(70))
        XCTAssertEqual(d2["10:1:0"], 0)

        // Sleep gap > 30s -> resets
        let d3 = tracker.record(highRunKeys: ["10:1:0"], at: t0.addingTimeInterval(140))
        XCTAssertEqual(d3["10:1:0"], 0)
    }

    func testRunawaySubprocessExitRejectsSelfAndInvalidSignals() {
        guard let selfID = MonitoredProcessIdentity.read(pid: getpid()) else {
            XCTFail("Expected current process identity")
            return
        }
        XCTAssertNil(RunawaySubprocessExit.validatedRendererIdentity(pid: getpid(), expected: selfID))
        XCTAssertEqual(RunawaySubprocessExit.terminateRenderer(selfID, signal: SIGTERM), .unavailable)
        XCTAssertEqual(RunawaySubprocessExit.terminateRenderer(selfID, signal: SIGHUP), .unavailable)

        XCTAssertNil(RunawaySubprocessExit.validatedGPUHelperIdentity(pid: getpid(), expected: selfID))
        XCTAssertEqual(RunawaySubprocessExit.resetGPUProcess(selfID, signal: SIGTERM), .unavailable)
        XCTAssertEqual(RunawaySubprocessExit.resetGPUProcess(selfID, signal: SIGHUP), .unavailable)

        XCTAssertNil(RunawaySubprocessExit.validatedBackgroundProcessIdentity(pid: getpid(), expected: selfID))
        XCTAssertEqual(RunawaySubprocessExit.terminateBackgroundProcess(selfID, signal: SIGTERM), .unavailable)
        XCTAssertEqual(RunawaySubprocessExit.terminateBackgroundProcess(selfID, signal: SIGHUP), .unavailable)

        XCTAssertNil(MonitorDirectProcessAction.resolve(pid: getpid()))
        XCTAssertNil(MonitorDirectProcessAction.resolve(pid: 1))
    }

    func testEvaluateGPURestartOutcomePreventsFakeGreenCheckmark() {
        let original = MonitoredProcessIdentity(
            pid: 7528,
            startSeconds: 1_750_000_000,
            startMicroseconds: 0,
            executable: gpuExec,
            appPath: appPath,
            bundleID: bundleID,
            ownerName: "Antigravity"
        )

        // 1. Original PID did not exit yet -> stillRunning
        XCTAssertEqual(
            MonitorDirectProcessAction.evaluateGPURestartOutcome(
                originalIdentity: original,
                originalStillAlive: true,
                appPath: appPath,
                topGPU: [],
                gpuFamilies: []
            ),
            .stillRunning(pid: 7528)
        )

        // 2. Original PID exited, but newly respawned GPU helper PID 11458 immediately jumped to 77% GPU -> respawnedStillHot
        let respawnedHot = GPUProcessUsage(
            pid: 11458,
            name: "Antigravity Helper",
            ownerName: "Antigravity",
            usage: 77.0,
            accumulatedSeconds: 15.0,
            appPath: appPath
        )
        XCTAssertEqual(
            MonitorDirectProcessAction.evaluateGPURestartOutcome(
                originalIdentity: original,
                originalStillAlive: false,
                appPath: appPath,
                topGPU: [respawnedHot],
                gpuFamilies: []
            ),
            .respawnedStillHot(newPID: 11458, liveGPUPercent: 77.0)
        )

        // 3. Family rollup still hot even if individual PID wasn't matched -> respawnedStillHot(nil)
        let hotFamily = GPUAppFamilyUsage(
            id: "app:\(appPath)",
            name: "Antigravity",
            processCount: 1,
            usage: 68.0,
            appPath: appPath
        )
        XCTAssertEqual(
            MonitorDirectProcessAction.evaluateGPURestartOutcome(
                originalIdentity: original,
                originalStillAlive: false,
                appPath: appPath,
                topGPU: [],
                gpuFamilies: [hotFamily]
            ),
            .respawnedStillHot(newPID: nil, liveGPUPercent: 68.0)
        )

        // 4. Respawned GPU helper stayed calm (3.2% GPU) -> calmedDown
        let calmRespawn = GPUProcessUsage(
            pid: 11459,
            name: "Antigravity Helper",
            ownerName: "Antigravity",
            usage: 3.2,
            accumulatedSeconds: 1.0,
            appPath: appPath
        )
        XCTAssertEqual(
            MonitorDirectProcessAction.evaluateGPURestartOutcome(
                originalIdentity: original,
                originalStillAlive: false,
                appPath: appPath,
                topGPU: [calmRespawn],
                gpuFamilies: [GPUAppFamilyUsage(id: "app:\(appPath)", name: "Antigravity", processCount: 1, usage: 3.2, appPath: appPath)]
            ),
            .calmedDown
        )
    }
}
