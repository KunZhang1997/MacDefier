// Routes chat utterances to feature modules. Chat does not own business prompts —
// it only picks which module's existing AI/rules pipeline to run.

import Foundation

enum LiveStatusQuery: String, Equatable, Sendable {
    case cpu
    case memory
    case diskSpace
    case publicIP
    case topProcesses
    case openMonitor
    case openSettings
    case openAITools
}

enum ChatModuleIntent: Equatable, Sendable {
    /// Tier-0 <1ms local deterministic telemetry / navigation (zero LLM round-trip).
    case liveStatus(LiveStatusQuery)
    /// Home diagnostic: rules + DiagnosticScanService module prompt.
    case diagnostic
    /// CleanupAIScan module prompt.
    case cleanup
    /// SoftwareAIScan module prompt.
    case software
    /// Fallback free-form chat (generic assistant prompt only).
    case freeChat
}

/// Shared chat payload from any feature module (display + navigate only).
struct ModuleChatResult: Sendable {
    var summary: String
    var actions: [DefierAction]
    var errorHint: String?
    var wasBusy: Bool

    static func busy(_ message: String, open: DefierAction? = nil) -> ModuleChatResult {
        ModuleChatResult(
            summary: message,
            actions: open.map { [$0] } ?? [],
            errorHint: nil,
            wasBusy: true
        )
    }
}

enum ChatIntentRouter {
    private static let freeSpaceRegex = try? NSRegularExpression(pattern: #"free.?up space"#)
    private static let whichOccupiesRegex = try? NSRegularExpression(pattern: #"哪个.*占"#)
    private static let whatWrongRegex = try? NSRegularExpression(pattern: #"what.?wrong"#)

    /// Empty-state phrase chips (labels + send text follow UI language).
    static var examplePhrases: [(label: String, text: String)] {
        [
            (L10n.t("chat.chip.slow"), L10n.t("chat.chip.slow.text")),
            (L10n.t("chat.chip.space"), L10n.t("chat.chip.space.text")),
            (L10n.t("chat.chip.apps"), L10n.t("chat.chip.apps.text")),
            (L10n.t("chat.chip.check"), L10n.t("chat.chip.check.text"))
        ]
    }

    /// Lightweight keyword routing. Tier-0 live status (<1ms) first, then specific feature modules.
    static func resolve(_ text: String) -> ChatModuleIntent {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return .freeChat }
        let lower = t.lowercased()

        // Tier-0: Direct local telemetry & navigation (<1ms, zero LLM latency).
        // Never hijack troubleshooting / explanation / cleanup / negation questions into raw metric dumps.
        let isExplanationOrAction = containsAny(lower, [
            "why", "how", "what is", "explain", "fix", "clean", "reduce", "clear", "don't", "do not", "not ",
            "为什么", "为啥", "怎么", "如何", "什么是", "解释", "清理", "解决", "降低", "释放", "别", "不要", "不是", "不能", "无法"
        ])
        if t.count <= 48 && !isExplanationOrAction {
            let trimmedNav = lower.trimmingCharacters(in: CharacterSet(charactersIn: "？?。!！., "))
            if ["打开监控", "去监控", "看监控", "帮我打开监控", "open monitor", "show monitor"].contains(trimmedNav) {
                return .liveStatus(.openMonitor)
            }
            if ["打开设置", "去设置", "帮我打开设置", "open settings", "show settings"].contains(trimmedNav) {
                return .liveStatus(.openSettings)
            }
            if ["打开ai工具", "打开 ai 工具", "ai工具清理", "去ai工具", "open ai tools", "show ai tools"].contains(trimmedNav) {
                return .liveStatus(.openAITools)
            }
            if containsAny(lower, ["公网ip", "公网 ip", "出口ip", "出口 ip", "我的ip", "what is my ip", "public ip"]) {
                return .liveStatus(.publicIP)
            }
            if containsAny(lower, ["谁最占", "哪个进程", "什么占内存", "谁占内存", "什么占cpu", "谁占cpu", "top process", "using the most cpu", "using the most ram", "using the most memory"]) {
                return .liveStatus(.topProcesses)
            }
            if containsAny(lower, ["cpu多少", "cpu 多少", "cpu占用", "cpu 占用", "cpu使用率", "cpu usage"]) {
                return .liveStatus(.cpu)
            }
            if containsAny(lower, ["内存多少", "内存 多少", "内存用了多少", "内存压力", "内存占用", "memory usage", "ram usage", "memory pressure"]) {
                return .liveStatus(.memory)
            }
            if containsAny(lower, ["磁盘还剩", "硬盘还剩", "还剩多少空间", "剩余空间", "可用空间", "disk space", "free space", "how much space"]) {
                return .liveStatus(.diskSpace)
            }
        }

        // Cleanup first (junk / trash / cache).（去掉裸 "clean"/"缓存"：会误路由 "clean architecture"、"DNS 缓存" 类技术问答）
        if containsAny(lower, [
            "清理", "清垃圾", "扫垃圾", "清一下", "腾空间", "腾点空间", "腾出空间",
            "废纸篓", "清空废纸篓", "清缓存", "清理缓存", "垃圾", "太满了", "磁盘满", "空间不够",
            "junk", "cleanup", "clean up", "out of space"
        ]) || matchesRegex(freeSpaceRegex, in: lower) {
            return .cleanup
        }

        // Software inventory / uninstall preview.
        // Avoid hijacking code/git/file deletion questions ("怎么删除 git 分支", "删除文件") or RAM-process questions.
        let nonAppDeleteTerms = ["git", "分支", "branch", "文件", "目录", "文件夹", "代码", "记录", "日志", "缓存", "数据库", "表", "行", "进程", "内存"]
        let isLikelyNonAppDelete = containsAny(lower, nonAppDeleteTerms)
        if containsAny(lower, [
            "卸载", "卸掉", "卸了", "删掉应用", "删软件", "移除应用",
            "大软件", "大应用", "软件太大", "应用太大",
            "占空间", "占地方", "装了什么", "已装软件", "软件列表", "应用列表",
            "uninstall", "remove app", "delete app", "installed apps", "big app",
            "large apps", "largest apps", "biggest apps", "take the most space", "taking the most space", "most space"
        ]) || (!isLikelyNonAppDelete && (
            containsAny(lower, ["删除", "删掉", "删了"])
            || matchesRegex(whichOccupiesRegex, in: lower)
        )) {
            return .software
        }

        // Avoid hijacking programming/dev questions ("为什么 Python 很慢", "check git status") into system diagnostic.
        let nonSystemContext = containsAny(lower, ["python", "swift", "rust", "node", "git", "sql", "docker", "算法", "代码", "函数", "接口", "网络请求", "网页"])
        if containsAny(lower, [
            "诊断", "体检", "扫一下", "扫一扫", "扫描",
            "帮我看", "看看电脑", "有什么问题", "哪里有问题",
            "卡不卡", "卡顿", "好卡", "卡了", "很卡", "发烫", "风扇", "为什么卡",
            "健康", "状况", "电脑怎么了",
            "diagnos", "mac health", "lagging"
        ]) || (!nonSystemContext && (
            containsAny(lower, ["检查", "好慢", "太慢", "出了什么", "怎么样了", "check", "scan", "health", "slow", "lag", "look over"])
            || matchesRegex(whatWrongRegex, in: lower)
        )) {
            return .diagnostic
        }

        // Short imperative “帮我查一下 / 查一下吧”
        if t.count <= 24, !nonSystemContext, containsAny(lower, ["查一下", "看一下", "测一下", "帮我查", "帮我看", "帮我扫", "查查"]) {
            return .diagnostic
        }

        return .freeChat
    }

    private static func containsAny(_ text: String, _ keys: [String]) -> Bool {
        for k in keys where text.contains(k) { return true }
        return false
    }

    private static func matchesRegex(_ re: NSRegularExpression?, in text: String) -> Bool {
        guard let re else { return false }
        return re.firstMatch(in: text, options: [], range: NSRange(text.startIndex..<text.endIndex, in: text)) != nil
    }
}
