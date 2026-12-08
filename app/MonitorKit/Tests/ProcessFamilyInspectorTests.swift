import XCTest
@testable import MonitorKit

final class ProcessFamilyInspectorTests: XCTestCase {
    func testParseProcArgs2BufferValidAndTruncatedSafety() {
        // Construct synthetic KERN_PROCARGS2 buffer:
        // int32 argc = 4, exec_path\0, padding \0\0, argv[0]\0argv[1]\0argv[2]\0argv[3]\0
        var buf: [UInt8] = []
        var argc: Int32 = 4
        withUnsafeBytes(of: &argc) { buf.append(contentsOf: $0) }
        buf.append(contentsOf: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome".utf8)
        buf.append(contentsOf: [0, 0, 0])
        for arg in [
            "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
            "--no-startup-window",
            "--remote-debugging-port=9333",
            "--user-data-dir=/Users/demo/.maitian-data/chrome-profile"
        ] {
            buf.append(contentsOf: arg.utf8)
            buf.append(0)
        }
        buf.append(contentsOf: "HOME=/Users/demo".utf8)
        buf.append(0)

        let parsed = BrowserAutomationClassifier.parseProcArgs2Buffer(buf)
        XCTAssertEqual(parsed, [
            "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
            "--no-startup-window",
            "--remote-debugging-port=9333",
            "--user-data-dir=/Users/demo/.maitian-data/chrome-profile"
        ])

        // Truncated / malformed buffers must never crash
        XCTAssertNil(BrowserAutomationClassifier.parseProcArgs2Buffer([]))
        XCTAssertNil(BrowserAutomationClassifier.parseProcArgs2Buffer([1, 0, 0]))
        XCTAssertNil(BrowserAutomationClassifier.parseProcArgs2Buffer([0, 0, 0, 0, 65, 0]))
        var hugeArgc: [UInt8] = []
        var bad: Int32 = 99999
        withUnsafeBytes(of: &bad) { hugeArgc.append(contentsOf: $0) }
        hugeArgc.append(contentsOf: "/bin/ls\0ls\0".utf8)
        XCTAssertNil(BrowserAutomationClassifier.parseProcArgs2Buffer(hugeArgc))
    }

    func testBrowserAutomationClassifierDistinguishesMainVsAutomatedBrowsers() {
        let chromeExec = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        let chromeApp = "/Applications/Google Chrome.app"
        let home = "/Users/demo"

        // 1. User's normal primary Chrome -> nil
        XCTAssertNil(BrowserAutomationClassifier.classify(
            executablePath: chromeExec,
            appPath: chromeApp,
            arguments: [chromeExec],
            homeDirectory: home
        ))

        // 2. Developer running --remote-debugging-port OR --enable-automation on their DEFAULT profile (or omitted user-data-dir) -> nil (protect main browser!)
        XCTAssertNil(BrowserAutomationClassifier.classify(
            executablePath: chromeExec,
            appPath: chromeApp,
            arguments: [
                chromeExec,
                "--enable-automation",
                "--no-startup-window",
                "--remote-debugging-port=9222"
            ],
            homeDirectory: home
        ))
        XCTAssertNil(BrowserAutomationClassifier.classify(
            executablePath: chromeExec,
            appPath: chromeApp,
            arguments: [
                chromeExec,
                "--enable-automation",
                "--user-data-dir=/System/Volumes/Data/Users/demo/Library/Application Support/Google/Chrome"
            ],
            homeDirectory: home
        ))

        // 3. Renderer helper child process -> nil
        XCTAssertNil(BrowserAutomationClassifier.classify(
            executablePath: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper",
            appPath: chromeApp,
            arguments: ["Helper", "--type=renderer", "--enable-automation"],
            homeDirectory: home
        ))

        // 4. Background debug Chrome with custom data dir (like maitian) -> detected with sanitized hint!
        let info = BrowserAutomationClassifier.classify(
            executablePath: chromeExec,
            appPath: chromeApp,
            arguments: [
                chromeExec,
                "--no-startup-window",
                "--remote-debugging-port=9333",
                "--user-data-dir=/Users/demo/.maitian-data/chrome-profile"
            ],
            homeDirectory: home
        )
        XCTAssertNotNil(info)
        XCTAssertEqual(info?.debugPort, 9333)
        XCTAssertEqual(info?.profileHint, ".maitian-data")
        XCTAssertFalse(info?.displayHint.contains("demo") ?? true)

        // 5. Headless Chrome -> detected
        let headless = BrowserAutomationClassifier.classify(
            executablePath: chromeExec,
            appPath: chromeApp,
            arguments: [chromeExec, "--headless=new"],
            homeDirectory: home
        )
        XCTAssertEqual(headless?.isHeadless, true)
    }

    func testSimctlBootedJSONParserAndShutdownValidation() {
        let sample = """
        {
          "devices": {
            "com.apple.CoreSimulator.SimRuntime.iOS-18-6": [
              {
                "udid": "EF96C0C8-FDF7-478E-947E-987810995207",
                "name": "iPhone 16 Pro",
                "state": "Booted"
              },
              {
                "udid": "11111111-2222-3333-4444-555555555555",
                "name": "iPhone 15",
                "state": "Shutdown"
              }
            ],
            "com.apple.CoreSimulator.SimRuntime.iOS-27-1": [
              {
                "udid": "not-a-valid-uuid; rm -rf /",
                "name": "Malicious",
                "state": "Booted"
              }
            ]
          }
        }
        """.data(using: .utf8)!

        let parsed = SimulatorControl.parseSimctlBootedJSON(sample)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed.first?.name, "iPhone 16 Pro")
        XCTAssertEqual(parsed.first?.runtime, "iOS 18.6")

        // Reject non-UUID strings before ever touching xcrun
        XCTAssertEqual(SimulatorControl.shutdownBooted(udids: ["../bad"]), .invalidIdentifier)
    }

    func testLiveCaptureProducesPositiveFamiliesAndRejectsSelfTermination() {
        let families = ProcessFamilyInspector.capture(querySimulators: false, limit: 12)
        XCTAssertFalse(families.isEmpty)
        XCTAssertTrue(families.allSatisfy { $0.processCount >= 1 && $0.footprintBytes >= 0 && !$0.members.isEmpty })

        // Terminating our own PID or a non-automated process must be refused.
        if let selfIdentity = MonitoredProcessIdentity.read(pid: getpid()) {
            XCTAssertEqual(AutomatedBrowserExit.terminate(selfIdentity), .unavailable)
        }
    }

    func testSubprocessClassifierMapsAllHumanRolesAndProtectsSystemAndSelf() {
        let appPath = "/Applications/Antigravity.app"
        let mainExec = "/Applications/Antigravity.app/Contents/MacOS/Antigravity"
        let helperExec = "/Applications/Antigravity.app/Contents/Frameworks/Antigravity Helper.app/Contents/MacOS/Antigravity Helper"
        let rendererExec = "/Applications/Antigravity.app/Contents/Frameworks/Antigravity Helper (Renderer).app/Contents/MacOS/Antigravity Helper (Renderer)"
        let pluginExec = "/Applications/Antigravity.app/Contents/Frameworks/Antigravity Helper (Plugin).app/Contents/MacOS/Antigravity Helper (Plugin)"
        let lspExec = "/Applications/Antigravity.app/Contents/Resources/app/extensions/antigravity/bin/language_server_macos_arm"
        let bid = "com.google.antigravity"

        XCTAssertEqual(ProcessSubprocessClassifier.classify(
            executablePath: mainExec, appPath: appPath, bundleID: bid, mainExecutablePath: mainExec,
            arguments: [mainExec], isRegularUserApp: true, isAutomatedBrowser: false,
            uid: 501, currentUID: 501, pid: 47485, currentPID: 1000
        ), .mainApp)

        XCTAssertEqual(ProcessSubprocessClassifier.classify(
            executablePath: helperExec, appPath: appPath, bundleID: bid, mainExecutablePath: mainExec,
            arguments: [helperExec, "--type=gpu-process"], isRegularUserApp: false, isAutomatedBrowser: false,
            uid: 501, currentUID: 501, pid: 11458, currentPID: 1000
        ), .gpuHelper)

        XCTAssertEqual(ProcessSubprocessClassifier.classify(
            executablePath: rendererExec, appPath: appPath, bundleID: bid, mainExecutablePath: mainExec,
            arguments: [rendererExec, "--type=renderer"], isRegularUserApp: false, isAutomatedBrowser: false,
            uid: 501, currentUID: 501, pid: 47510, currentPID: 1000
        ), .rendererHelper)

        XCTAssertEqual(ProcessSubprocessClassifier.classify(
            executablePath: lspExec, appPath: appPath, bundleID: bid, mainExecutablePath: mainExec,
            arguments: [lspExec], isRegularUserApp: false, isAutomatedBrowser: false,
            uid: 501, currentUID: 501, pid: 47502, currentPID: 1000
        ), .languageServer)

        XCTAssertEqual(ProcessSubprocessClassifier.classify(
            executablePath: helperExec, appPath: appPath, bundleID: bid, mainExecutablePath: mainExec,
            arguments: [helperExec, "--type=utility", "--utility-sub-type=network.mojom.NetworkService"],
            isRegularUserApp: false, isAutomatedBrowser: false,
            uid: 501, currentUID: 501, pid: 47492, currentPID: 1000
        ), .networkService)

        XCTAssertEqual(ProcessSubprocessClassifier.classify(
            executablePath: helperExec, appPath: appPath, bundleID: bid, mainExecutablePath: mainExec,
            arguments: [helperExec, "--type=utility", "--utility-sub-type=audio.mojom.AudioService"],
            isRegularUserApp: false, isAutomatedBrowser: false,
            uid: 501, currentUID: 501, pid: 47520, currentPID: 1000
        ), .mediaService)

        XCTAssertEqual(ProcessSubprocessClassifier.classify(
            executablePath: pluginExec, appPath: appPath, bundleID: bid, mainExecutablePath: mainExec,
            arguments: [pluginExec, "--type=utility"], isRegularUserApp: false, isAutomatedBrowser: false,
            uid: 501, currentUID: 501, pid: 47530, currentPID: 1000
        ), .extensionOrPlugin)

        XCTAssertEqual(ProcessSubprocessClassifier.classify(
            executablePath: helperExec, appPath: appPath, bundleID: bid, mainExecutablePath: mainExec,
            arguments: [helperExec, "--type=utility"], isRegularUserApp: false, isAutomatedBrowser: false,
            uid: 501, currentUID: 501, pid: 47531, currentPID: 1000
        ), .utilityHelper)

        XCTAssertEqual(ProcessSubprocessClassifier.classify(
            executablePath: "/Applications/Ollama.app/Contents/Resources/llama-server",
            appPath: "/Applications/Ollama.app", bundleID: "com.electron.ollama",
            mainExecutablePath: "/Applications/Ollama.app/Contents/MacOS/Ollama",
            arguments: ["llama-server"], isRegularUserApp: false, isAutomatedBrowser: false,
            uid: 501, currentUID: 501, pid: 1402, currentPID: 1000
        ), .backgroundWorker)

        XCTAssertEqual(ProcessSubprocessClassifier.classify(
            executablePath: "/System/Library/CoreServices/WindowServer",
            appPath: nil, bundleID: "com.apple.WindowServer", mainExecutablePath: nil,
            arguments: [], isRegularUserApp: false, isAutomatedBrowser: false,
            uid: 88, currentUID: 501, pid: 164, currentPID: 1000
        ), .systemService)

        XCTAssertEqual(ProcessSubprocessClassifier.classify(
            executablePath: "/Applications/MacDefier.app/Contents/MacOS/MacDefier",
            appPath: "/Applications/MacDefier.app", bundleID: "com.macdefier.app",
            mainExecutablePath: "/Applications/MacDefier.app/Contents/MacOS/MacDefier",
            arguments: [], isRegularUserApp: true, isAutomatedBrowser: false,
            uid: 501, currentUID: 501, pid: 1000, currentPID: 1000
        ), .systemService)
    }

    func testProcessRuntimeElapsedSecondsComputesMultiDayAndClampsFuture() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let threeDaysFourHoursAgo = UInt64(1_750_000_000 - (3 * 86_400 + 4 * 3600))
        let futureStart = UInt64(1_750_000_000 + 120)

        let id = MonitoredProcessIdentity(
            pid: 47510,
            startSeconds: threeDaysFourHoursAgo,
            startMicroseconds: 0,
            executable: "/Applications/Antigravity.app/Contents/MacOS/Antigravity",
            appPath: "/Applications/Antigravity.app",
            bundleID: "com.google.antigravity",
            ownerName: "Antigravity"
        )
        XCTAssertEqual(id.elapsedSeconds(at: now), Double(3 * 86_400 + 4 * 3600), accuracy: 1.0)

        let futureMember = ProcessFamilyMember(pid: 99, name: "future", role: .backgroundWorker, startSeconds: futureStart)
        XCTAssertEqual(futureMember.elapsedSeconds(at: now), 0)

        let fam = ProcessFamilySummary(
            id: "app:/Applications/Antigravity.app",
            name: "Antigravity",
            kind: .userApp,
            processCount: 20,
            footprintBytes: 4_000_000_000,
            cpuUsage: 120,
            oldestStartSeconds: threeDaysFourHoursAgo
        )
        XCTAssertEqual(fam.oldestElapsedSeconds(at: now) ?? 0, Double(3 * 86_400 + 4 * 3600), accuracy: 1.0)

        let gpuFam = GPUAppFamilyUsage(
            id: "app:/Applications/Antigravity.app",
            name: "Antigravity",
            processCount: 2,
            usage: 77,
            oldestStartSeconds: threeDaysFourHoursAgo
        )
        XCTAssertEqual(gpuFam.oldestElapsedSeconds(at: now) ?? 0, Double(3 * 86_400 + 4 * 3600), accuracy: 1.0)
    }
}
