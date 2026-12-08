import SwiftUI
import AppKit
import Combine
import MonitorKit
import CleanupKit

/// Findings first; read-only live detail stays visible below the diagnosis.
struct DiagnosticView: View {
    @EnvironmentObject private var monitor: MonitorService
    @ObservedObject private var scan = DiagnosticScanService.shared
    @ObservedObject private var avatarStore = LocalIdentity.AvatarStore.shared
    /// Drive re-localization of baked finding strings when Settings language changes.
    @AppStorage(AppLanguage.storageKey) private var appLanguageRaw: String = AppLanguage.systemPreferred.rawValue

    var onOpenMonitor: (DiagnosticFinding?) -> Void
    var onOpenCleanupAndScan: (DiagnosticFinding?) -> Void
    var onOpenSoftware: (DiagnosticFinding?) -> Void
    var onOpenMister: () -> Void

    @State private var aiSettings = AISettingsStore.load()
    @State private var quitMessage: String?
    @State private var isActionInFlight = false

    private var aiConfigured: Bool {
        AIClient.resolveEndpoint(aiSettings) != nil && aiSettings.enabled && aiSettings.mode != .off
    }

    var body: some View {
        let breakdown = scoreBreakdown
        ScrollView {
            VStack(alignment: .leading, spacing: MDTheme.sectionSpacing) {
                header
                pendingOverview(breakdown: breakdown)
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(L10n.t("workbench.live_details"))
                            .font(.headline)
                            .accessibilityIdentifier("diagnostic.liveDetails")
                        Spacer()
                    }
                    WorkbenchLiveReadings()
                    overviewAndReasons(breakdown: breakdown)
                }
            }
            .mdScrollPageTop()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear {
            avatarStore.loadIfNeeded()
            aiSettings = AISettingsStore.load()
            // Always resolve finding copy into current UI language (scan may have been Chinese).
            scan.relocalizeForCurrentLanguage(monitor: monitor)
            // 结果不新鲜（含首次 / 超过 TTL）自动规则重扫；不打 AI、不耗 API。
            // Manual refresh and optional AI review remain in the diagnosis menu.
            if !scan.hasFreshResult, !scan.isScanning {
                Task { await scan.scan(monitor: monitor, useAI: false, force: false) }
            }
        }
        .onChange(of: appLanguageRaw) { _, _ in
            scan.relocalizeForCurrentLanguage(monitor: monitor)
        }
        .onReceive(NotificationCenter.default.publisher(for: .macDefierRefreshCurrentRoute)) { _ in
            guard !scan.isScanning else { return }
            Task { await scan.scan(monitor: monitor, useAI: false, force: true) }
        }
        .alert(L10n.t("diag.quit_process"), isPresented: Binding(
            get: { quitMessage != nil },
            set: { if !$0 { quitMessage = nil } }
        )) {
            Button(L10n.t("common.ok"), role: .cancel) { quitMessage = nil }
        } message: {
            Text(quitMessage ?? "")
        }
    }

    // MARK: - Header（问候、状态与次要操作菜单）

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            accountAvatar

            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t("diag.hello", LocalIdentity.shortName))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(MDTheme.label)
                    .lineLimit(1)
                    .layoutPriority(1)
            }

            Spacer(minLength: 8)

            if scan.isScanning {
                ProgressView().controlSize(.small).fixedSize()
                Text(scan.phaseHint)
                    .font(.caption)
                    .foregroundStyle(MDTheme.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(-1)
                    .help(scan.phaseHint)
                    .accessibilityLabel(scan.phaseHint)
            } else if scan.report.scannedAt != .distantPast {
                Text(scan.report.scannedAt, format: .dateTime.hour().minute())
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(MDTheme.tertiary)
                    .help(L10n.t("workbench.last_diagnosis"))
            }

            MDOverflowMenu(
                label: L10n.t("workbench.diagnosis_options"),
                systemImage: "ellipsis",
                controlSize: 26,
                iconSize: 13
            ) {
                Button(L10n.t("common.rescan")) {
                    Task { await scan.scan(monitor: monitor, useAI: false, force: true) }
                }
                if aiConfigured {
                    Button(L10n.t("common.ai_review")) {
                        Task { await scan.scan(monitor: monitor, useAI: true, force: true) }
                    }
                }
            }
            .layoutPriority(1)
            .accessibilityIdentifier("diagnostic.options")
            .disabled(scan.isScanning)
        }
    }

    /// 真头像才画圆；拿不到不画剪影/字母（禁 monogram 假头像）
    @ViewBuilder
    private var accountAvatar: some View {
        if let img = avatarStore.image {
            Image(nsImage: img)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fill)
                .frame(width: 28, height: 28)
                .clipShape(Circle())
                .overlay(Circle().stroke(MDTheme.border.opacity(0.35), lineWidth: 0.5))
        }
    }

    // MARK: - Findings

    private func pendingOverview(breakdown: DiagnosticScoreBreakdown) -> some View {
        let actionableCount = scan.report.findings.reduce(0) { $0 + ($1.kind != .ok ? 1 : 0) }
        return VStack(alignment: .leading, spacing: 16) {
            Text(scan.isScanning && scan.report.scannedAt == .distantPast
                 ? L10n.t("common.scanning")
                 : actionableCount == 0
                    ? L10n.t(breakdown.statusKey)
                    : L10n.t("workbench.diagnosis_count", actionableCount))
                .font(.system(size: 22, weight: .bold))
                .accessibilityIdentifier("diagnostic.summary")
            findingsSection
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var findingsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let err = scan.lastError {
                Text(err)
                    .font(.system(size: 12))
                    .foregroundStyle(MDTheme.warning)
                    .lineLimit(2)
            }

            if scan.report.findings.isEmpty && !scan.isScanning {
                MDCard(padding: 12) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(scan.report.scannedAt == .distantPast
                             ? L10n.t("diag.empty_never")
                             : L10n.t("diag.empty_round"))
                            .font(.system(size: 13))
                            .foregroundStyle(MDTheme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                // U5：按 kind 归组，同类一张卡
                VStack(spacing: 8) {
                    ForEach(groupedFindings, id: \.kind) { group in
                        findingGroupCard(group)
                    }
                }
            }
        }
    }

    /// 组顺序：组内最高严重度优先，同级 monitor → cleanup → software → ok
    private var groupedFindings: [(kind: FindingKind, items: [DiagnosticFinding])] {
        let order: [FindingKind] = [.monitor, .cleanup, .software, .ok]
        let dict = Dictionary(grouping: scan.report.findings, by: \.kind)
        return order.compactMap { kind -> (FindingKind, [DiagnosticFinding])? in
            guard let items = dict[kind], !items.isEmpty else { return nil }
            return (kind, items)
        }
        .sorted { a, b in
            let sa = a.items.map(\.severity).max() ?? .info
            let sb = b.items.map(\.severity).max() ?? .info
            if sa != sb { return sa > sb }
            let ia = order.firstIndex(of: a.kind) ?? 99
            let ib = order.firstIndex(of: b.kind) ?? 99
            return ia < ib
        }
    }

    private func findingGroupCard(_ group: (kind: FindingKind, items: [DiagnosticFinding])) -> some View {
        let reserveOverflowSlot = group.items.contains { !rowSecondaryActions($0).isEmpty }
        return MDCard(padding: 14) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(group.kind.title)
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(MDTheme.surfaceInset, in: Capsule())
                        .foregroundStyle(MDTheme.secondary)
                    Text(L10n.t("diag.group.count", group.items.count))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(MDTheme.tertiary)
                    Spacer(minLength: 8)
                }

                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(group.items.enumerated()), id: \.element.id) { idx, f in
                        findingRow(f, reserveOverflowSlot: reserveOverflowSlot)
                        if idx < group.items.count - 1 {
                            MDRowSeparator(leading: 17)
                                .padding(.vertical, 4)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// F · 发现行：7pt 克制状态圆点 + 结论与白话说明 + 中性等宽读数 + 原生中性动作按钮 + 图标式溢出菜单
    private func findingRow(_ f: DiagnosticFinding, reserveOverflowSlot: Bool) -> some View {
        let secondaryActions = rowSecondaryActions(f)
        return HStack(alignment: .center, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                MDStatusDot(
                    color: severityDotColor(f.severity),
                    size: 7,
                    accessibilityLabelText: f.severity.label
                )
                .padding(.top, 5)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(f.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(MDTheme.label)
                            .lineLimit(2)

                        if f.id.hasPrefix("ai-") {
                            MDTag(text: L10n.t("common.ai"), tone: .neutral)
                                .help(L10n.t("diag.source_ai_help"))
                        }
                    }

                    if !f.detail.isEmpty {
                        Text(f.detail)
                            .font(.system(size: 12))
                            .foregroundStyle(MDTheme.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(alignment: .center, spacing: 10) {
                if let m = f.metric {
                    Text(m)
                        .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(f.severity == .info ? MDTheme.secondary : MDTheme.label)
                        .lineLimit(1)
                        .frame(minWidth: 68, alignment: .trailing)
                }

                if f.action != .none {
                    Button(f.actionTitle) { runAction(f.action, finding: f) }
                        .buttonStyle(.bordered)
                        .tint(nil)
                        .controlSize(.small)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                        .fixedSize()
                        .frame(minWidth: 100, alignment: .trailing)
                }

                if !secondaryActions.isEmpty {
                    MDOverflowMenu(
                        label: L10n.t("workbench.finding_options", f.title),
                        systemImage: "ellipsis",
                        controlSize: 24,
                        iconSize: 11.5
                    ) {
                        ForEach(secondaryActions) { item in
                            Button(item.title) { runAction(item.action, finding: f) }
                        }
                    }
                } else if reserveOverflowSlot {
                    Color.clear.frame(width: 24, height: 24)
                }
            }
            .layoutPriority(1)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .mdRowHover(cornerRadius: 6)
        .contextMenu {
            if f.action != .none {
                Button(f.actionTitle) { runAction(f.action, finding: f) }
            }
            ForEach(secondaryActions) { item in
                Button(item.title) { runAction(item.action, finding: f) }
            }
            Divider()
            Button {
                let summary = [f.title, f.metric, f.detail]
                    .compactMap { $0 }
                    .filter { !$0.isEmpty }
                    .joined(separator: " · ")
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(summary, forType: .string)
            } label: {
                Label(L10n.t("context.copy_finding"), systemImage: "doc.on.doc")
            }
            Button {
                onOpenMister()
            } label: {
                Label(L10n.t("context.ask_mister"), systemImage: "sparkles")
            }
        }
    }

    private struct RowAction: Identifiable {
        var id: String { title }
        let title: String
        let action: FindingAction
    }

    private func rowSecondaryActions(_ f: DiagnosticFinding) -> [RowAction] {
        guard let action = f.secondaryAction,
              let title = f.secondaryActionTitle,
              action != f.action else { return [] }
        return [RowAction(title: title, action: action)]
    }

    // MARK: - Score and live signals

    private func overviewAndReasons(breakdown: DiagnosticScoreBreakdown) -> some View {
        MDEqualSplit(spacing: 10) {
            MDCard(padding: 14, fillHeight: true) {
                VStack(alignment: .leading, spacing: 12) {
                    MDSectionTitle(title: L10n.t("diag.score.title"))
                        .help(scoreMeta(for: breakdown))
                    HStack(spacing: 18) {
                        MDRing(
                            progress: Double(breakdown.total ?? 0) / 100,
                            lineWidth: 6.5,
                            size: 92,
                            tint: overallTint(for: breakdown),
                            center: breakdown.total.map(String.init) ?? "—",
                            caption: L10n.t(breakdown.statusKey)
                        )
                        VStack(alignment: .leading, spacing: 10) {
                            scoreLine(name: L10n.t("diag.score.load"), score: breakdown.loadScore.map(Double.init))
                            scoreLine(name: L10n.t("diag.score.space"), score: breakdown.spaceScore.map(Double.init))
                            scoreLine(name: L10n.t("diag.score.memory"), score: breakdown.memoryScore.map(Double.init))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        } right: {
            MDCard(padding: 14, fillHeight: true) {
                VStack(alignment: .leading, spacing: 10) {
                    MDSectionTitle(title: L10n.t("diag.live.title"))
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(liveHints, id: \.self) { line in
                            HStack(alignment: .top, spacing: 8) {
                                Circle()
                                    .fill(MDTheme.tertiary.opacity(0.75))
                                    .frame(width: 4, height: 4)
                                    .padding(.top, 6)
                                Text(line)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(MDTheme.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
    }

    // MARK: - Actions

    private func runAction(_ action: FindingAction, finding: DiagnosticFinding) {
        switch action {
        case .openMonitor: onOpenMonitor(finding)
        case .openCleanupAndScan: onOpenCleanupAndScan(finding)
        case .openAITools: AppNavigator.shared.openAIToolsStorage()
        case .openSoftware: onOpenSoftware(finding)
        case .openSoftwareServices: AppNavigator.shared.openSoftwareServices(focusLabel: finding.serviceFocusLabel)
        case .quitProcess:
            quitProcess(pid: finding.processPID, name: finding.processName, expectedIdentity: finding.processIdentity)
        case .quitAutomatedBrowser:
            quitAutomatedBrowser(pid: finding.processPID, name: finding.processName, expectedIdentity: finding.processIdentity)
        case .terminateRunawayRenderers:
            terminateRunawayRenderers(targets: finding.runawayTargets, appName: finding.processName, fallbackIdentity: finding.processIdentity)
        case .resetGPUProcess:
            resetGPUProcess(identity: finding.processIdentity ?? finding.runawayTargets.first?.identity, name: finding.processName)
        case .terminateBackgroundProcess:
            terminateBackgroundProcess(identity: finding.processIdentity ?? finding.runawayTargets.first?.identity, name: finding.processName)
        case .shutdownSimulators:
            shutdownSimulators()
        case .openMister: onOpenMister()
        case .none: break
        }
    }

    private func quitAutomatedBrowser(pid: Int?, name: String?, expectedIdentity: MonitoredProcessIdentity?) {
        guard !isActionInFlight else { return }
        guard let pid,
              let identity = DefierActionGuard.validatedAutomatedBrowserIdentity(pid: pid, expected: expectedIdentity)
        else {
            quitMessage = L10n.t("diag.quit.blocked")
            return
        }
        let shown = identity.ownerName
        let alert = NSAlert()
        alert.messageText = L10n.t("diag.auto_browser.confirm", shown)
        alert.informativeText = L10n.t("diag.auto_browser.confirm_body", pid)
        alert.addButton(withTitle: L10n.t("diag.act.quit_auto_browser"))
        alert.addButton(withTitle: L10n.t("diag.quit.confirm_cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        isActionInFlight = true
        if AutomatedBrowserExit.terminate(identity) == .requested {
            quitMessage = L10n.t("diag.quit.sent", shown, pid)
        } else {
            quitMessage = L10n.t("diag.quit.fail", shown)
        }
        Task {
            try? await Task.sleep(nanoseconds: 900_000_000)
            await scan.scan(monitor: monitor, useAI: false, force: true)
            isActionInFlight = false
        }
    }

    private func terminateRunawayRenderers(
        targets: [RunawayProcessFinding],
        appName: String?,
        fallbackIdentity: MonitoredProcessIdentity?
    ) {
        guard !isActionInFlight else { return }
        let verified = DefierActionGuard.validatedRunawayRendererIdentities(
            identities: targets.isEmpty ? nil : targets.map(\.identity),
            fallbackIdentity: fallbackIdentity
        )
        guard !verified.isEmpty else {
            quitMessage = L10n.t("diag.quit.blocked")
            return
        }
        let shown = appName ?? targets.first?.appName ?? verified[0].ownerName
        let pidList = verified.map { String($0.pid) }.joined(separator: ", ")
        let alert = NSAlert()
        alert.messageText = L10n.t("monitor.runaway.confirm_renderers_title", shown, verified.count)
        alert.informativeText = L10n.t("monitor.runaway.confirm_renderers_body", pidList)
        alert.addButton(withTitle: L10n.t("diag.act.quit_runaway_renderers_count", verified.count))
        alert.addButton(withTitle: L10n.t("diag.quit.confirm_cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        isActionInFlight = true
        let batch = RunawaySubprocessExit.terminateRenderers(verified)
        if !batch.requested.isEmpty {
            quitMessage = L10n.t("monitor.runaway.sent_renderers", shown, batch.requested.count)
        } else {
            quitMessage = L10n.t("diag.quit.fail", shown)
        }
        Task {
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            _ = await monitor.refreshAfterProcessAction()
            await scan.scan(monitor: monitor, useAI: false, force: true)
            isActionInFlight = false
        }
    }

    private func resetGPUProcess(identity: MonitoredProcessIdentity?, name: String?) {
        guard !isActionInFlight else { return }
        guard let expected = identity,
              let verified = RunawaySubprocessExit.validatedGPUHelperIdentity(pid: expected.pid, expected: expected)
        else {
            quitMessage = L10n.t("diag.quit.blocked")
            return
        }
        let shown = name ?? verified.ownerName
        let alert = NSAlert()
        alert.messageText = L10n.t("monitor.runaway.confirm_gpu_title", shown)
        alert.informativeText = L10n.t("monitor.runaway.confirm_gpu_body", Int(verified.pid))
        alert.addButton(withTitle: L10n.t("monitor.runaway.reset_gpu"))
        alert.addButton(withTitle: L10n.t("diag.quit.confirm_cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        isActionInFlight = true
        if RunawaySubprocessExit.resetGPUProcess(verified) == .requested {
            quitMessage = L10n.t("monitor.runaway.sent_gpu", shown, Int(verified.pid))
        } else {
            quitMessage = L10n.t("diag.quit.fail", shown)
        }
        Task {
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            _ = await monitor.refreshAfterProcessAction()
            await scan.scan(monitor: monitor, useAI: false, force: true)
            isActionInFlight = false
        }
    }

    private func terminateBackgroundProcess(identity: MonitoredProcessIdentity?, name: String?) {
        guard !isActionInFlight else { return }
        guard let expected = identity,
              let verified = RunawaySubprocessExit.validatedBackgroundProcessIdentity(pid: expected.pid, expected: expected)
        else {
            quitMessage = L10n.t("diag.quit.blocked")
            return
        }
        let shown = name ?? verified.ownerName
        let alert = NSAlert()
        alert.messageText = L10n.t("monitor.runaway.confirm_bg_title", shown)
        alert.informativeText = L10n.t("monitor.runaway.confirm_bg_body", Int(verified.pid))
        alert.addButton(withTitle: L10n.t("diag.act.terminate_bg_process"))
        alert.addButton(withTitle: L10n.t("diag.quit.confirm_cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        isActionInFlight = true
        if RunawaySubprocessExit.terminateBackgroundProcess(verified) == .requested {
            quitMessage = L10n.t("monitor.runaway.sent_bg", shown, Int(verified.pid))
        } else {
            quitMessage = L10n.t("diag.quit.fail", shown)
        }
        Task {
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            _ = await monitor.refreshAfterProcessAction()
            await scan.scan(monitor: monitor, useAI: false, force: true)
            isActionInFlight = false
        }
    }

    private func shutdownSimulators() {
        guard !isActionInFlight else { return }
        guard SimulatorControl.isSimulatorEnvironmentInstalled else {
            quitMessage = L10n.t("diag.sim.none")
            return
        }
        let alert = NSAlert()
        alert.messageText = L10n.t("diag.sim.confirm")
        alert.informativeText = L10n.t("diag.sim.confirm_body")
        alert.addButton(withTitle: L10n.t("diag.act.shutdown_sim"))
        alert.addButton(withTitle: L10n.t("diag.quit.confirm_cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        isActionInFlight = true
        Task {
            let outcome = await Task.detached(priority: .userInitiated) {
                SimulatorControl.shutdownBooted()
            }.value
            switch outcome {
            case .shutDown(let count):
                quitMessage = L10n.t("diag.sim.done", count)
            case .noneBooted:
                quitMessage = L10n.t("diag.sim.none")
            case .invalidIdentifier, .failed:
                quitMessage = L10n.t("diag.sim.failed")
            }
            try? await Task.sleep(nanoseconds: 900_000_000)
            await scan.scan(monitor: monitor, useAI: false, force: true)
            isActionInFlight = false
        }
    }

    private func quitProcess(pid: Int?, name: String?, expectedIdentity: MonitoredProcessIdentity?) {
        guard !isActionInFlight else { return }
        guard let pid else {
            quitMessage = L10n.t("diag.quit.no_pid")
            return
        }
        guard let pid32 = pid_t(exactly: pid),
              let identity = DefierActionGuard.validatedQuitIdentity(pid: pid, expected: expectedIdentity, expectedName: name),
              let app = NSRunningApplication(processIdentifier: pid32)
        else {
            if let pid32 = pid_t(exactly: pid), NSRunningApplication(processIdentifier: pid32) == nil {
                quitMessage = L10n.t("diag.quit.gone", name ?? "\(pid)")
            } else {
                quitMessage = L10n.t("diag.quit.blocked")
            }
            return
        }
        let shown = app.localizedName ?? identity.ownerName
        let alert = NSAlert()
        alert.messageText = L10n.t("diag.quit.confirm", shown)
        alert.informativeText = L10n.t("diag.quit.confirm_body")
        alert.addButton(withTitle: L10n.t("diag.quit.confirm_ok"))
        alert.addButton(withTitle: L10n.t("diag.quit.confirm_cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        isActionInFlight = true
        if MonitoredApplicationExit.request(identity) == .requested {
            quitMessage = L10n.t("diag.quit.sent", shown, pid)
        } else {
            quitMessage = L10n.t("diag.quit.fail", shown)
        }
        Task {
            try? await Task.sleep(nanoseconds: 900_000_000)
            await scan.scan(monitor: monitor, useAI: false, force: true)
            isActionInFlight = false
        }
    }

    // MARK: - Metrics / copy

    private func severityDotColor(_ s: FindingSeverity) -> Color {
        switch s {
        case .high: return MDTheme.danger
        case .warn: return MDTheme.warning
        case .info: return MDTheme.tertiary.opacity(0.65)
        }
    }

    private var statusTitle: String {
        L10n.t(scoreBreakdown.statusKey)
    }

    private var liveHints: [String] {
        var lines: [String] = []
        if monitor.snapshot.cpuIsFresh(), let c = monitor.snapshot.cpu, c.totalUsage > 0.7 { lines.append(L10n.t("diag.live.cpu")) }
        if monitor.snapshot.ramIsFresh(), let r = monitor.snapshot.ram {
            switch r.pressure.value {
            case .critical, .warning:
                lines.append(L10n.t("diag.live.ram_pressure"))
            case .normal, .unknown:
                break
            }
            if r.swap.isAvailable, r.swap.used >= HealthThresholds.swapElevatedBytes {
                let swapStr = ByteCountFormatter.string(fromByteCount: Int64(r.swap.used), countStyle: .memory)
                lines.append(L10n.t("diag.live.swap", swapStr))
            }
        }
        for d in monitor.snapshot.disks.physical where d.usage > 0.85 {
            lines.append(L10n.t("diag.live.disk", d.name, d.localizedKindLabel))
        }
        if !monitor.snapshot.hasFreshCoreMetrics() { lines.append(L10n.t("diag.find.metrics_unknown")) }
        if !monitor.snapshot.systemDiskIsFresh() { lines.append(L10n.t("diag.find.storage_unknown")) }
        if scan.report.cleanupIsPartial { lines.append(L10n.t("diag.find.cleanup_partial")) }
        if lines.isEmpty { lines.append(L10n.t("diag.live.calm")) }
        return lines
    }

    /// 方案 A：发现驱动扣分；未扫 = 仅实时部分分
    private var scoreBreakdown: DiagnosticScoreBreakdown {
        DiagnosticScore.evaluateLive(
            snapshot: monitor.snapshot,
            report: scan.report,
            hasFreshScan: scan.hasFreshResult
        )
    }

    private func scoreMeta(for breakdown: DiagnosticScoreBreakdown) -> String {
        if scan.report.cleanupIsPartial { return L10n.t("diag.find.cleanup_partial_detail") }
        if !monitor.snapshot.systemDiskIsFresh() { return L10n.t("diag.find.storage_unknown_detail") }
        if !breakdown.isComplete { return L10n.t("diag.find.metrics_unknown_detail") }
        if breakdown.includesCleanupScan {
            return L10n.t("diag.score.meta_full")
        }
        return L10n.t("diag.score.meta_partial")
    }

    /// Honest living score palette: fresh green for good, calm jade-teal for fair, warm amber only when tight.
    private func overallTint(for breakdown: DiagnosticScoreBreakdown) -> Color {
        guard let s = breakdown.total else { return MDTheme.meterSubtle }
        if s >= 85 { return MDTheme.success }
        if s >= 65 { return MDTheme.meterCalm }
        if s >= 40 { return MDTheme.warning }
        return MDTheme.danger
    }

    private func subScoreTint(_ score: Double?) -> Color {
        guard let score else { return MDTheme.meterSubtle }
        if score >= 80 { return MDTheme.success }
        if score >= 60 { return MDTheme.meterCalm }
        if score >= 40 { return MDTheme.warning }
        return MDTheme.danger
    }

    private func scoreLine(name: String, score: Double?) -> some View {
        HStack(spacing: 8) {
            Text(name)
                .font(.system(size: 12))
                .foregroundStyle(MDTheme.secondary)
                .lineLimit(1)
                .frame(width: 48, alignment: .leading)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(MDTheme.surfaceInset)
                    if let score {
                        Capsule()
                            .fill(subScoreTint(score))
                            .frame(width: max(4, g.size.width * score / 100))
                    }
                }
            }
            .frame(height: 5)
            Text(score.map { String(Int($0)) } ?? "—")
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(MDTheme.label)
                .frame(width: 28, alignment: .trailing)
        }
    }
}
