import Foundation
import MonitorKit
import Network
import XCTest
@testable import MacDefier

private final class LoopbackHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.macdefier.AITransportTests")
    private let handler: (String) -> String
    private let lock = NSLock()
    private var requests: [String] = []

    init(handler: @escaping (String) -> String) throws {
        self.handler = handler
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests.count
    }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            connection.start(queue: self.queue)
            self.receive(connection, accumulated: Data())
        }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.listener.stateUpdateHandler = nil
                    continuation.resume(returning: self.listener.port!.rawValue)
                case .failed(let error):
                    self.listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    private func receive(_ connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] chunk, _, complete, error in
            guard let self else { connection.cancel(); return }
            var data = accumulated
            if let chunk { data.append(chunk) }
            if let request = String(data: data, encoding: .utf8),
               let separator = request.range(of: "\r\n\r\n") {
                let header = String(request[..<separator.lowerBound])
                let lengthHeader = header.components(separatedBy: "\r\n").first {
                    $0.lowercased().hasPrefix("content-length:")
                }
                let expectedLength = lengthHeader.flatMap {
                    Int($0.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces))
                } ?? 0
                if request[separator.upperBound...].utf8.count >= expectedLength {
                    self.lock.lock()
                    self.requests.append(request)
                    self.lock.unlock()
                    let response = self.handler(request)
                    connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                    return
                }
            }
            guard !complete, error == nil, data.count < 65_536 else { connection.cancel(); return }
            self.receive(connection, accumulated: data)
        }
    }
}

final class AIRequestTransportTests: XCTestCase {
    private static func httpResponse(_ status: Int, body: String = "", location: String? = nil) -> String {
        let locationHeader = location.map { "Location: \($0)\r\n" } ?? ""
        return "HTTP/1.1 \(status) Test\r\n\(locationHeader)Content-Type: application/json\r\nCache-Control: no-store\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
    }

    private func makeRequest(_ port: UInt16, path: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/\(path)")!)
        request.httpMethod = "POST"
        request.httpBody = Data("SYNTHETIC_PRIVATE_SUMMARY".utf8)
        request.setValue("Bearer SYNTHETIC_KEY", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 5
        return request
    }

    func testBlocksAllHTTPRedirectsAndPreservesNormalPOST() async throws {
        let destination = try LoopbackHTTPServer { _ in
            Self.httpResponse(200, body: "{\"leaked\":true}")
        }
        let destinationPort = try await destination.start()
        defer { destination.stop() }
        let target = "http://localhost:\(destinationPort)/unconfigured-receiver"

        let source = try LoopbackHTTPServer { incoming in
            let path = incoming.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            if path == "/success" {
                let valid = incoming.hasPrefix("POST ")
                    && incoming.contains("SYNTHETIC_PRIVATE_SUMMARY")
                    && incoming.contains("Bearer SYNTHETIC_KEY")
                return Self.httpResponse(valid ? 200 : 422, body: "{\"ok\":true}")
            }
            if path == "/unsupported-options" {
                return Self.httpResponse(400, body: "{\"error\":\"unsupported options\"}")
            }
            let code = Int(path.dropFirst()) ?? 500
            return Self.httpResponse(code, body: "{\"redirect\":true}", location: target)
        }
        let sourcePort = try await source.start()
        defer { source.stop() }

        let (data, success) = try await AIRequestTransport.data(for: makeRequest(sourcePort, path: "success"))
        XCTAssertEqual((success as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(String(data: data, encoding: .utf8), "{\"ok\":true}")

        for code in [301, 302, 303, 307, 308] {
            let (_, blocked) = try await AIRequestTransport.data(for: makeRequest(sourcePort, path: "\(code)"))
            XCTAssertEqual((blocked as? HTTPURLResponse)?.statusCode, code, "HTTP \(code) must remain at configured endpoint")
            XCTAssertEqual(blocked.url?.port, Int(sourcePort))
            XCTAssertEqual(destination.requestCount, 0, "redirect target must receive no request or synthetic body")
        }

        let (_, unsupported) = try await AIRequestTransport.data(for: makeRequest(sourcePort, path: "unsupported-options"))
        XCTAssertEqual((unsupported as? HTTPURLResponse)?.statusCode, 400)
        let (_, retryRedirect) = try await AIRequestTransport.data(for: makeRequest(sourcePort, path: "307"))
        XCTAssertEqual((retryRedirect as? HTTPURLResponse)?.statusCode, 307)
        XCTAssertEqual(source.requestCount, 8)
        XCTAssertEqual(destination.requestCount, 0)
    }

    func testBytesStreamAlsoBlocksHTTPRedirects() async throws {
        let destination = try LoopbackHTTPServer { _ in
            Self.httpResponse(200, body: "{\"leaked\":true}")
        }
        let destinationPort = try await destination.start()
        defer { destination.stop() }
        let target = "http://localhost:\(destinationPort)/stream-leak"

        let source = try LoopbackHTTPServer { _ in
            Self.httpResponse(307, body: "{\"redirect\":true}", location: target)
        }
        let sourcePort = try await source.start()
        defer { source.stop() }

        let (bytes, response) = try await AIRequestTransport.bytes(for: makeRequest(sourcePort, path: "307"))
        bytes.task.cancel()
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 307)
        XCTAssertEqual(response.url?.port, Int(sourcePort))
        XCTAssertEqual(destination.requestCount, 0)
    }

    func testReplyParserNeverLeaksThinkTagsOrClobbersCodeFencesAndBrandProse() {
        // Streaming token 1: bare <think> or partial <th must never leak into chat bubbles.
        XCTAssertEqual(AIReplyParser.displayText(from: "<think>").answer, "")
        XCTAssertEqual(AIReplyParser.displayText(from: "<thinking>\n").answer, "")
        XCTAssertEqual(AIReplyParser.liveStreamPreview(from: "<"), "")
        XCTAssertEqual(AIReplyParser.liveStreamPreview(from: "<thi"), "")
        XCTAssertEqual(AIReplyParser.liveStreamPreview(from: "<think>checking cpu"), "")
        XCTAssertEqual(AIReplyParser.liveStreamPreview(from: "CPU looks calm<thi"), "CPU looks calm")
        XCTAssertEqual(AIReplyParser.liveStreamPreview(from: "Done ``"), "Done")

        // Normal code block closing fence must stay intact.
        let codeReply = "Run this:\n```swift\nlet x = 1\n```"
        XCTAssertTrue(AIReplyParser.displayText(from: codeReply).answer.contains("```swift\nlet x = 1\n```"))

        // Prose mentioning "MacDefier" must not be replaced by short summary.
        let branded = """
        MacDefier checked your system and everything looks healthy right now.
        ```defier-json
        {"summary":"Short summary","actions":[{"type":"open_monitor","title":"Open Monitor"}]}
        ```
        """
        let parsed = DefierActionParser.parse(from: branded)
        XCTAssertTrue(parsed.displayText.contains("MacDefier checked your system"))
        XCTAssertEqual(parsed.payload?.actions.count, 1)
    }

    func testChatIntentRouterGuardsTroubleshootingAndRoutesEnglishLargeApps() {
        // Troubleshooting / explanation / negation must NOT be hijacked into Tier-0 raw metrics.
        XCTAssertNotEqual(ChatIntentRouter.resolve("Why is my CPU usage high?"), .liveStatus(.cpu))
        XCTAssertNotEqual(ChatIntentRouter.resolve("如何降低内存占用"), .liveStatus(.memory))
        XCTAssertNotEqual(ChatIntentRouter.resolve("为什么不能打开设置"), .liveStatus(.openSettings))
        XCTAssertNotEqual(ChatIntentRouter.resolve("What is memory pressure?"), .liveStatus(.memory))

        // Short direct queries still hit Tier-0 fast path.
        XCTAssertEqual(ChatIntentRouter.resolve("CPU usage"), .liveStatus(.cpu))
        XCTAssertEqual(ChatIntentRouter.resolve("内存用了多少"), .liveStatus(.memory))
        XCTAssertEqual(ChatIntentRouter.resolve("打开设置"), .liveStatus(.openSettings))

        // English large-app question routes to software inventory.
        XCTAssertEqual(ChatIntentRouter.resolve("Which apps take the most space?"), .software)
    }

    func testHistoryTrendSeriesPreservesMinuteSamplesGapsAndFinalPoint() {
        let base = Date(timeIntervalSinceReferenceDate: 1_000_000)
        func makeFrame(_ offsetSec: TimeInterval, cpu: Double, gap: Bool = false) -> MonitorHistoryFrame {
            var snap = MonitorSnapshot()
            let t = base.addingTimeInterval(offsetSec)
            var cpuLoad = CPULoad(sampledAt: t)
            cpuLoad.systemLoad = cpu * 0.3
            cpuLoad.userLoad = cpu * 0.7
            cpuLoad.idleLoad = 1 - cpu
            cpuLoad.totalUsage = cpu
            snap.cpu = cpuLoad
            return MonitorHistoryFrame(snapshot: snap, time: t, gap: gap)
        }

        // 120 minute-sampled frames (60s apart) must stay in 1 contiguous segment with gapThreshold = 120s.
        let twoHours = (0..<120).map { makeFrame(Double($0) * 60.0, cpu: 0.25) }
        let twoHourSeries = HistoryTrendSeries.build(frames: twoHours, gapThreshold: 120) { $0.cpu.map { $0 * 100 } }
        XCTAssertEqual(twoHourSeries.points.count, 120)
        XCTAssertEqual(Set(twoHourSeries.points.map(\.segment)).count, 1)
        XCTAssertFalse(twoHourSeries.points.contains(where: \.isIsolated))

        // 400 minute-sampled frames split by a 10-minute gap + 1 isolated point:
        // decimation must preserve distinct segments, retain the final point, and flag isolated singletons.
        var dense: [MonitorHistoryFrame] = []
        for i in 0..<200 { dense.append(makeFrame(Double(i) * 60.0, cpu: i == 199 ? 0.92 : 0.20)) }
        dense.append(makeFrame(200.0 * 60.0 + 600.0, cpu: 0.77)) // isolated single point after 10-min gap
        for i in 0..<199 { dense.append(makeFrame(215.0 * 60.0 + Double(i) * 60.0, cpu: i == 198 ? 0.88 : 0.30)) }

        let decimated = HistoryTrendSeries.build(frames: dense, gapThreshold: 120) { $0.cpu.map { $0 * 100 } }
        XCTAssertEqual(Set(decimated.points.map(\.segment)).count, 3)
        XCTAssertTrue(decimated.points.contains { $0.isIsolated && abs($0.value - 77.0) < 0.01 })
        XCTAssertEqual(decimated.points.last?.time, dense.last?.time)
    }
}
