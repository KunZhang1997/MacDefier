// Structured actions from Mr. Defier — buttons that navigate to real work.
// AI never deletes/uninstalls; only opens preview / sheet for the user.

import AppKit
import CleanupKit
import Foundation
import MonitorKit

/// One tappable card under an assistant message (or diagnostic finding).
public struct DefierAction: Identifiable, Equatable, Sendable, Codable {
    public enum Kind: String, Codable, Sendable {
        case cleanup
        case openAITools
        case uninstall
        case openSoftware
        case openSoftwareServices
        case openMonitor
        case openDiagnostic
        case quitProcess
        case quitAutomatedBrowser
        case terminateRunawayRenderers
        case resetGPUProcess
        case terminateBackgroundProcess
        case shutdownSimulators
        case openSettings
        case none

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Kind(rawValue: raw) ?? .none
        }
    }

    public var id: String
    public var kind: Kind
    public var title: String
    public var detail: String
    /// For uninstall / open software
    public var appName: String?
    public var bundleID: String?
    public var appPath: String?
    /// For quit process / automated browser / runaway renderer subprocesses
    public var processPID: Int?
    public var processName: String?
    public var processIdentity: MonitoredProcessIdentity?
    public var processIdentities: [MonitoredProcessIdentity]?
    /// Optional size hint from model or rules (display only)
    public var metric: String?

    public init(
        id: String = UUID().uuidString,
        kind: Kind,
        title: String,
        detail: String = "",
        appName: String? = nil,
        bundleID: String? = nil,
        appPath: String? = nil,
        processPID: Int? = nil,
        processName: String? = nil,
        processIdentity: MonitoredProcessIdentity? = nil,
        processIdentities: [MonitoredProcessIdentity]? = nil,
        metric: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.appName = appName
        self.bundleID = bundleID
        self.appPath = appPath
        self.processPID = processPID
        self.processName = processName
        self.processIdentity = processIdentity
        self.processIdentities = processIdentities
        self.metric = metric
    }

    public var buttonLabel: String {
        if !title.isEmpty { return title }
        switch kind {
        case .cleanup: return L10n.t("act.cleanup")
        case .openAITools: return L10n.t("act.open_ai_tools")
        case .uninstall: return L10n.t("act.uninstall")
        case .openSoftware: return L10n.t("act.software")
        case .openSoftwareServices: return L10n.t("act.open_services")
        case .openMonitor: return L10n.t("act.monitor")
        case .openDiagnostic: return L10n.t("act.diagnostic")
        case .quitProcess: return L10n.t("act.quit")
        case .quitAutomatedBrowser: return L10n.t("diag.act.quit_auto_browser")
        case .terminateRunawayRenderers: return L10n.t("diag.act.quit_runaway_renderers")
        case .resetGPUProcess: return L10n.t("diag.act.reset_gpu_process")
        case .terminateBackgroundProcess: return L10n.t("diag.act.terminate_bg_process")
        case .shutdownSimulators: return L10n.t("diag.act.shutdown_sim")
        case .openSettings: return L10n.t("act.settings")
        case .none: return title
        }
    }
}

/// Payload the model should return (plus short human summary).
struct DefierActionPayload: Equatable, Sendable, Codable {
    var summary: String
    var actions: [DefierAction]

    static let empty = DefierActionPayload(summary: "", actions: [])
}

/// 行动白名单闸门：AI/规则按钮进 UI 前洗一遍，防幻觉 path、乱杀进程。
enum DefierActionGuard {
    /// 已知安装 path 集合（可选）；nil 时只做文件系统存在性校验。
    static func sanitize(_ action: DefierAction, knownAppPaths: Set<String>? = nil) -> DefierAction {
        var a = action
        switch a.kind {
        case .uninstall, .openSoftware:
            if let p = a.appPath?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
                let okExt = p.hasSuffix(".app")
                let exists = FileManager.default.fileExists(atPath: p)
                let inList = knownAppPaths.map { $0.contains(p) } ?? true
                if !okExt || !exists || !inList {
                    a.appPath = nil // 交给 bundle/name 查找；不跳幽灵路径
                }
            } else {
                a.appPath = nil
            }
            if a.appName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
                a.appName = nil
            }
            if a.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
                a.bundleID = nil
            }
            // uninstall 至少要有一个定位线索，否则降级 openSoftware
            if a.kind == .uninstall, a.appPath == nil, a.bundleID == nil, a.appName == nil {
                a.kind = .openSoftware
                if a.title.isEmpty { a.title = L10n.t("act.open_software") }
            }
        case .openSoftwareServices:
            a.appPath = nil
            a.processPID = nil
            a.processIdentity = nil
            if let bid = a.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
               UserLaunchAgentService.isValidLabel(bid) {
                a.bundleID = bid
            } else {
                a.bundleID = nil
            }
            if let name = a.appName?
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty {
                a.appName = String(name.prefix(120))
            } else {
                a.appName = nil
            }
        case .quitProcess:
            guard let pid = a.processPID,
                  let resolved = validatedQuitIdentity(pid: pid, expected: a.processIdentity, expectedName: a.processName)
            else {
                a.kind = .openMonitor
                a.title = a.title.isEmpty ? L10n.t("act.open_monitor") : a.title
                a.detail = L10n.t("diag.quit.blocked")
                a.processPID = nil
                a.processIdentity = nil
                return a
            }
            a.processIdentity = resolved
        case .quitAutomatedBrowser:
            guard let pid = a.processPID,
                  let resolved = validatedAutomatedBrowserIdentity(pid: pid, expected: a.processIdentity)
            else {
                a.kind = .openMonitor
                a.title = a.title.isEmpty ? L10n.t("act.open_monitor") : a.title
                a.detail = L10n.t("diag.quit.blocked")
                a.processPID = nil
                a.processIdentity = nil
                return a
            }
            a.processIdentity = resolved
        case .terminateRunawayRenderers:
            let verified = validatedRunawayRendererIdentities(
                identities: a.processIdentities,
                fallbackIdentity: a.processIdentity
            )
            guard !verified.isEmpty else {
                a.kind = .openMonitor
                a.title = a.title.isEmpty ? L10n.t("act.open_monitor") : a.title
                a.detail = L10n.t("diag.quit.blocked")
                a.processPID = nil
                a.processIdentity = nil
                a.processIdentities = nil
                return a
            }
            a.processIdentities = verified
            a.processIdentity = verified.first
            a.processPID = verified.first.map { Int($0.pid) }
        case .resetGPUProcess:
            guard let expected = a.processIdentity,
                  let verified = RunawaySubprocessExit.validatedGPUHelperIdentity(pid: expected.pid, expected: expected)
            else {
                a.kind = .openMonitor
                a.title = a.title.isEmpty ? L10n.t("act.open_monitor") : a.title
                a.detail = L10n.t("diag.quit.blocked")
                a.processPID = nil
                a.processIdentity = nil
                a.processIdentities = nil
                return a
            }
            a.processIdentity = verified
            a.processPID = Int(verified.pid)
        case .terminateBackgroundProcess:
            guard let expected = a.processIdentity,
                  let verified = RunawaySubprocessExit.validatedBackgroundProcessIdentity(pid: expected.pid, expected: expected)
            else {
                a.kind = .openMonitor
                a.title = a.title.isEmpty ? L10n.t("act.open_monitor") : a.title
                a.detail = L10n.t("diag.quit.blocked")
                a.processPID = nil
                a.processIdentity = nil
                a.processIdentities = nil
                return a
            }
            a.processIdentity = verified
            a.processPID = Int(verified.pid)
        case .shutdownSimulators:
            guard SimulatorControl.isSimulatorEnvironmentInstalled else {
                a.kind = .openMonitor
                a.title = a.title.isEmpty ? L10n.t("act.open_monitor") : a.title
                return a
            }
        default:
            break
        }
        return a
    }

    static func sanitizeAll(_ actions: [DefierAction], knownAppPaths: Set<String>? = nil) -> [DefierAction] {
        actions.map { sanitize($0, knownAppPaths: knownAppPaths) }
    }

    static func validatedQuitIdentity(
        pid: Int,
        expected: MonitoredProcessIdentity? = nil,
        expectedName: String? = nil
    ) -> MonitoredProcessIdentity? {
        guard pid > 1, let pid32 = pid_t(exactly: pid), pid32 != getpid() else { return nil }
        if let expected {
            guard expected.pid == pid32, expected.isCurrent() else { return nil }
        }
        guard let app = NSRunningApplication(processIdentifier: pid32),
              app != NSRunningApplication.current,
              app.activationPolicy == .regular,
              let bid = app.bundleIdentifier,
              !bid.lowercased().hasPrefix("com.apple."),
              !bid.lowercased().hasPrefix("com.macdefier."),
              let identity = expected ?? MonitoredProcessIdentity.read(pid: pid32),
              identity.bundleID == bid,
              app.bundleURL?.resolvingSymlinksInPath().path == identity.appPath,
              app.executableURL?.resolvingSymlinksInPath().path == identity.executable
        else {
            return nil
        }
        if expected == nil, let rawExpected = expectedName?.trimmingCharacters(in: .whitespacesAndNewlines), !rawExpected.isEmpty {
            let liveNames = [app.localizedName, identity.ownerName].compactMap { $0?.lowercased() }
            let needle = rawExpected.lowercased()
            guard liveNames.contains(where: { $0 == needle || $0.contains(needle) || needle.contains($0) }) else {
                return nil
            }
        }
        return identity
    }

    static func validatedAutomatedBrowserIdentity(
        pid: Int,
        expected: MonitoredProcessIdentity? = nil
    ) -> MonitoredProcessIdentity? {
        guard pid > 1, let pid32 = pid_t(exactly: pid), pid32 != getpid() else { return nil }
        if let expected {
            guard expected.pid == pid32, expected.isCurrent() else { return nil }
        }
        guard let identity = expected ?? MonitoredProcessIdentity.read(pid: pid32),
              let args = BrowserAutomationClassifier.readProcessArguments(pid: pid32),
              BrowserAutomationClassifier.classify(
                  executablePath: identity.executable,
                  appPath: identity.appPath,
                  arguments: args
              ) != nil
        else {
            return nil
        }
        return identity
    }

    /// Requires explicit captured `MonitoredProcessIdentity` (never accepts bare integer PIDs from untrusted sources).
    static func validatedRunawayRendererIdentities(
        identities: [MonitoredProcessIdentity]?,
        fallbackIdentity: MonitoredProcessIdentity? = nil
    ) -> [MonitoredProcessIdentity] {
        var out: [MonitoredProcessIdentity] = []
        var seen = Set<String>()
        if let identities, !identities.isEmpty {
            for candidate in identities {
                if let verified = RunawaySubprocessExit.validatedRendererIdentity(pid: candidate.pid, expected: candidate),
                   seen.insert(verified.id).inserted {
                    out.append(verified)
                }
            }
            return out
        }
        if let fallbackIdentity,
           let verified = RunawaySubprocessExit.validatedRendererIdentity(pid: fallbackIdentity.pid, expected: fallbackIdentity) {
            return [verified]
        }
        return []
    }

    static func isSafeAutomatedBrowser(pid: Int, expected: MonitoredProcessIdentity? = nil) -> Bool {
        validatedAutomatedBrowserIdentity(pid: pid, expected: expected) != nil
    }

    static func isSafeToQuit(pid: Int, expected: MonitoredProcessIdentity? = nil) -> Bool {
        validatedQuitIdentity(pid: pid, expected: expected) != nil
    }
}

enum DefierActionParser {
    private static let closedFenceRegex = try? NSRegularExpression(pattern: #"(?is)```[\s\S]*?```"#)
    private static let unclosedFenceRegex = try? NSRegularExpression(pattern: #"(?is)```[\s\S]*$"#)
    private static let lineJunkRegexes: [NSRegularExpression] = [
        #"(?m)^\s*`{1,3}\s*(?:defier-json|json)?\s*`{0,3}\s*$"#,
        #"(?im)^\s*defier-json\s*$"#,
        #"(?i)`+defier-json`+"#,
        #"(?i)defier-json"#
    ].compactMap { try? NSRegularExpression(pattern: $0) }
    private static let closedJSONFenceRegex = try? NSRegularExpression(pattern: #"(?is)```(?:defier-json|json)?\s*(\{[\s\S]*?\})\s*```"#)
    private static let unclosedJSONFenceRegex = try? NSRegularExpression(pattern: #"(?is)```(?:defier-json|json)?\s*(\{[\s\S]*)"#)

    /// 给人看的正文：去掉 fence / 裸 JSON 块 / 过重 markdown，避免气泡只剩残片。
    static func userVisibleProse(_ raw: String) -> String {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return "" }

        // 1) Complete fenced blocks ```…```
        if let re = closedFenceRegex {
            let range = NSRange(t.startIndex..<t.endIndex, in: t)
            t = re.stringByReplacingMatches(in: t, options: [], range: range, withTemplate: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // 2) Unclosed fence from first ``` / ''' to end (model often stops mid-json)
        if let re = unclosedFenceRegex {
            let range = NSRange(t.startIndex..<t.endIndex, in: t)
            t = re.stringByReplacingMatches(in: t, options: [], range: range, withTemplate: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // 3) Lone fence / language tag lines: ```defier-json / `defier-json` / defier-json
        for re in lineJunkRegexes {
            let range = NSRange(t.startIndex..<t.endIndex, in: t)
            t = re.stringByReplacingMatches(in: t, options: [], range: range, withTemplate: "")
        }
        t = t.replacingOccurrences(of: "```", with: "")
        t = t.replacingOccurrences(of: "``", with: "")

        // 4) Drop a trailing / whole-message JSON object that looks like action payload
        if t.contains("\"actions\"") || t.contains("\"summary\"") {
            if let start = t.firstIndex(of: "{"), let end = t.lastIndex(of: "}"), start < end {
                let before = String(t[..<start]).trimmingCharacters(in: .whitespacesAndNewlines)
                let after = t[t.index(after: end)...].trimmingCharacters(in: .whitespacesAndNewlines)
                let joined = [before, String(after)].filter { !$0.isEmpty }.joined(separator: "\n")
                if !joined.isEmpty {
                    t = joined
                } else if t.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
                    t = ""
                }
            }
        }

        // 5) Light markdown
        t = t.replacingOccurrences(of: "**", with: "")
        t = t.replacingOccurrences(of: "__", with: "")
        while t.contains("\n\n\n") {
            t = t.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Extract ```defier-json … ``` or bare JSON object with "actions".
    static func parse(from raw: String) -> (displayText: String, payload: DefierActionPayload?) {
        let strippedThink = AIReplyParser.displayText(from: raw)
        let text = strippedThink.answer
        var payload: DefierActionPayload?

        // Fenced block (complete)
        if let re = closedJSONFenceRegex {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if let match = re.firstMatch(in: text, options: [], range: range),
               match.numberOfRanges > 1,
               let r = Range(match.range(at: 1), in: text) {
                let jsonStr = String(text[r])
                if let p = decodePayload(jsonStr) {
                    payload = p
                }
            }
        }

        // Unclosed fence: ```defier-json { ... }  (maybe no closing ```)
        if payload == nil, let re = unclosedJSONFenceRegex {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if let match = re.firstMatch(in: text, options: [], range: range),
               match.numberOfRanges > 1,
               let r = Range(match.range(at: 1), in: text) {
                var jsonStr = String(text[r])
                // trim trailing fence if any
                if let cut = jsonStr.range(of: "```") {
                    jsonStr = String(jsonStr[..<cut.lowerBound])
                }
                // try decode from first { to last }
                if let s = jsonStr.firstIndex(of: "{"), let e = jsonStr.lastIndex(of: "}"), s < e {
                    if let p = decodePayload(String(jsonStr[s...e])) {
                        payload = p
                    }
                }
            }
        }

        // Whole message is JSON
        if payload == nil {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{"), let p = decodePayload(trimmed) {
                payload = p
            }
        }

        // Heuristic: first { ... "actions" ... }
        if payload == nil,
           let start = text.firstIndex(of: "{"),
           let end = text.lastIndex(of: "}"),
           start < end {
            let jsonStr = String(text[start...end])
            if jsonStr.contains("\"actions\""), let p = decodePayload(jsonStr) {
                payload = p
            }
        }

        // Display = prose only (never show fence tags)
        var display = userVisibleProse(text)
        if display.isEmpty, let s = payload?.summary, !s.isEmpty {
            display = s
        }
        // Prefer short summary only when prose is missing or leaked raw defier-json markers
        if let s = payload?.summary.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            if display.isEmpty || display.localizedCaseInsensitiveContains("defier-json") {
                display = s
            }
        }
        return (display, payload)
    }

    private static func decodePayload(_ jsonStr: String) -> DefierActionPayload? {
        guard let data = jsonStr.data(using: .utf8) else { return nil }
        // Flexible decode: allow type alias field
        struct LooseAction: Codable {
            var id: String?
            var type: String?
            var kind: String?
            var title: String?
            var detail: String?
            var appName: String?
            var name: String?
            var bundleID: String?
            var bundleId: String?
            var label: String?
            var serviceLabel: String?
            var path: String?
            var appPath: String?
            var pid: Int?
            var processPID: Int?
            var processName: String?
            var metric: String?
        }
        struct LoosePayload: Codable {
            var summary: String?
            var message: String?
            var actions: [LooseAction]?
        }
        guard let loose = try? JSONDecoder().decode(LoosePayload.self, from: data) else {
            return nil
        }
        let actions = (loose.actions ?? []).compactMap { a -> DefierAction? in
            let typeRaw = (a.type ?? a.kind ?? "none").lowercased()
            let kind: DefierAction.Kind
            switch typeRaw {
            case "cleanup", "clean", "junk": kind = .cleanup
            case "open_ai_tools", "openaitools", "ai_tools", "aitools": kind = .openAITools
            case "uninstall", "remove_app", "removeapp": kind = .uninstall
            case "open_software", "software", "apps": kind = .openSoftware
            case "open_software_services", "background_services", "services", "launch_agents": kind = .openSoftwareServices
            case "open_monitor", "monitor": kind = .openMonitor
            case "open_diagnostic", "diagnostic", "home": kind = .openDiagnostic
            case "quit_process", "quit", "kill": kind = .quitProcess
            case "quit_automated_browser", "quitautomatedbrowser": kind = .quitAutomatedBrowser
            // Never allow untrusted LLM JSON to synthesize direct subprocess terminations by bare PID;
            // redirect any such model suggestion safely to the live monitor view instead.
            case "terminate_runaway_renderers", "quit_runaway_renderers", "kill_runaway_renderers",
                 "reset_gpu_process", "resetgpuprocess", "kill_gpu_process",
                 "terminate_background_process", "kill_background_process", "stop_background_process":
                kind = .openMonitor
            case "shutdown_simulators", "shutdownsimulators", "stop_simulator": kind = .shutdownSimulators
            case "open_settings", "settings": kind = .openSettings
            default: kind = .none
            }
            guard kind != .none else { return nil }
            let title = (a.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = (a.detail ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let appName = a.appName ?? a.name
            let bundleID = a.bundleID ?? a.bundleId ?? a.label ?? a.serviceLabel
            let path = a.appPath ?? a.path
            let pid = a.processPID ?? a.pid
            let resolvedTitle: String = {
                if !title.isEmpty { return title }
                switch kind {
                case .cleanup: return L10n.t("act.open_cleanup")
                case .openAITools: return L10n.t("act.open_ai_tools")
                case .uninstall: return appName.map { L10n.t("act.uninstall_named", $0) } ?? L10n.t("act.uninstall")
                case .openSoftware: return L10n.t("act.open_software")
                case .openSoftwareServices: return L10n.t("act.open_services")
                case .openMonitor: return L10n.t("act.open_monitor")
                case .openDiagnostic: return L10n.t("act.open_diagnostic")
                case .quitProcess: return L10n.t("act.quit_process")
                case .quitAutomatedBrowser: return L10n.t("diag.act.quit_auto_browser")
                case .terminateRunawayRenderers: return L10n.t("diag.act.quit_runaway_renderers")
                case .resetGPUProcess: return L10n.t("diag.act.reset_gpu_process")
                case .terminateBackgroundProcess: return L10n.t("diag.act.terminate_bg_process")
                case .shutdownSimulators: return L10n.t("diag.act.shutdown_sim")
                case .openSettings: return L10n.t("act.open_settings")
                case .none: return L10n.t("act.go_look")
                }
            }()
            return DefierAction(
                id: a.id ?? UUID().uuidString,
                kind: kind,
                title: resolvedTitle,
                detail: detail,
                appName: appName,
                bundleID: bundleID,
                appPath: path,
                processPID: pid,
                processName: a.processName,
                metric: a.metric
            )
        }
        let summary = (loose.summary ?? loose.message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if actions.isEmpty && summary.isEmpty { return nil }
        return DefierActionPayload(summary: summary, actions: actions)
    }
}
