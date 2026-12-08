import SwiftUI
import MonitorKit
import CleanupKit

struct MonitorCenterView: View {
    @EnvironmentObject private var monitor: MonitorService
    @ObservedObject private var nav = AppNavigator.shared
    @Binding var selectedTab: MonitorTab
    @AppStorage(AppLanguage.storageKey) private var appLanguageRaw = AppLanguage.systemPreferred.rawValue
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            MDPageBar {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        tabStrip
                        Spacer(minLength: 8)
                        intervalSegmented
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        tabStrip
                        HStack {
                            Spacer(minLength: 0)
                            intervalSegmented
                        }
                    }
                }
            }
            .onAppear {
                MonitorAIAssist.shared.start(monitor: monitor)
            }

            ScrollView {
                Group {
                    switch selectedTab {
                    case .dashboard:
                        MonitorDashboardPane(
                            onOpenNetwork: { selectedTab = .network },
                            onSelectTab: { selectedTab = $0 }
                        )
                    case .cpu: MonitorCPUPane()
                    case .gpu: MonitorGPUPane()
                    case .ram: MonitorRAMPane()
                    case .disk: MonitorDiskPane()
                    case .sensors: MonitorSensorsPane()
                    case .network: MonitorNetworkPane()
                    case .history: MonitorHistoryPane(history: monitor.history)
                    }
                }
                .padding(.horizontal, MDTheme.pagePadding)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(MDTheme.content)
        .onDisappear { nav.clearMonitorFocus() }
        .onReceive(SoftwareService.shared.$cliTools) { tools in
            let entries = tools.flatMap { tool in tool.programPaths.map { ($0, tool.displayName) } }
            ProcessOwnerRegistry.replaceCLIInventory(Dictionary(entries, uniquingKeysWith: { first, _ in first }))
        }
    }

    private var tabStrip: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal, showsIndicators: false) {
                MonitorTabStrip(selection: $selectedTab)
                    .id("tabs.\(appLanguageRaw)")
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityIdentifier("monitor.detailScope")
            }
            .onChange(of: selectedTab) { _, tab in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                    reader.scrollTo(tab, anchor: .center)
                }
            }
            .onAppear { reader.scrollTo(selectedTab, anchor: .center) }
        }
    }

    private var intervalSegmented: some View {
        HStack(spacing: 2) {
            ForEach([1, 5, 30], id: \.self) { seconds in
                let selected = monitor.refreshInterval == seconds
                Button {
                    monitor.setRefreshInterval(seconds)
                } label: {
                    Text(L10n.t("workbench.refresh_seconds", seconds))
                        .font(.system(size: 11, weight: selected ? .semibold : .regular).monospacedDigit())
                        .foregroundStyle(selected ? MDTheme.label : MDTheme.secondary)
                        .padding(.horizontal, 9)
                        .frame(minHeight: 24)
                        .background {
                            if selected {
                                Capsule()
                                    .fill(MDTheme.surface)
                                    .overlay { Capsule().strokeBorder(MDTheme.subtleBorder, lineWidth: 0.5) }
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
        .padding(3)
        .background(MDTheme.surfaceInset, in: Capsule())
        .overlay { Capsule().strokeBorder(MDTheme.subtleBorder, lineWidth: 0.5) }
        .fixedSize()
        .id("interval.\(appLanguageRaw)")
        .help(L10n.t("workbench.refresh_interval"))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.t("workbench.refresh_interval"))
        .accessibilityIdentifier("monitor.refreshInterval")
    }
}

private struct MonitorTabStrip: View {
    @Binding var selection: MonitorTab
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @FocusState private var focusedTab: MonitorTab?
    @State private var hoveredTab: MonitorTab?

    var body: some View {
        HStack(spacing: 2) {
            ForEach(MonitorTab.allCases) { tab in
                let isSelected = selection == tab
                Button {
                    selection = tab
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tab.systemImage)
                            .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                            .symbolRenderingMode(.hierarchical)
                        Text(tab.title)
                            .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    }
                    .foregroundStyle(isSelected ? MDTheme.label : MDTheme.secondary)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 28)
                    .background {
                        if isSelected {
                            selectionSurface
                        } else if hoveredTab == tab {
                            Capsule().fill(MDTheme.label.opacity(0.06))
                        }
                    }
                    .overlay {
                        if focusedTab == tab {
                            Capsule().strokeBorder(MDTheme.accent, lineWidth: 2)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .focused($focusedTab, equals: tab)
                .onHover { hoveredTab = $0 ? tab : (hoveredTab == tab ? nil : hoveredTab) }
                .id(tab)
                .accessibilityIdentifier("monitor.tab.\(tab.rawValue)")
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
        .padding(3)
        .background(MDTheme.surfaceInset, in: Capsule())
        .overlay { Capsule().strokeBorder(MDTheme.subtleBorder, lineWidth: 0.5) }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hoveredTab)
        .onMoveCommand { direction in
            let tabs = MonitorTab.allCases
            guard let focusedTab, let index = tabs.firstIndex(of: focusedTab) else { return }
            let next: Int
            switch direction {
            case .left: next = max(0, index - 1)
            case .right: next = min(tabs.count - 1, index + 1)
            default: return
            }
            selection = tabs[next]
            self.focusedTab = tabs[next]
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var selectionSurface: some View {
        if #available(macOS 26.0, *), !reduceTransparency, contrast != .increased {
            Capsule().fill(.clear).glassEffect(.regular, in: Capsule())
        } else {
            Capsule().fill(MDTheme.surface)
                .overlay { Capsule().strokeBorder(MDTheme.subtleBorder, lineWidth: 0.5) }
        }
    }
}

// MARK: - Network (wireframe density)

struct MonitorNetworkPane: View {
    @EnvironmentObject private var monitor: MonitorService
    @ObservedObject private var monitorAI = MonitorAIAssist.shared
    /// 0 = 全部；3/5/7 = 近 N 天
    @AppStorage("ip.history.window.days") private var windowDays: Int = 3
    @State private var confirmClear = false

    private var ov: NetworkOverview { monitor.snapshot.networkOverview }
    private var d: NetworkConnectionDetails { ov.details }
    private var primary: NetworkInterfaceUsage? { ov.primary }
    private var windowedHistory: [IPHistoryEntry] {
        windowDays <= 0 ? ov.ipHistory : ov.ipHistory(inLastDays: windowDays)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let tip = monitorAI.ipTip, !tip.isEmpty {
                ipChangeTipBanner(tip)
            }
            MDEqualSplit {
                overviewCard
            } right: {
                trafficCard
            }
            detailsCard
            ipHistoryCard
        }
        .onAppear {
            MonitorAIAssist.shared.start(monitor: monitor)
            monitorAI.refreshIPTip(preferAI: false)
        }
        .alert(L10n.t("monitor.clear_history_title"), isPresented: $confirmClear) {
            Button(L10n.t("monitor.cancel"), role: .cancel) {}
            Button(L10n.t("monitor.clear"), role: .destructive) {
                monitor.clearIPHistory()
            }
        } message: {
            Text(L10n.t("monitor.clear_history_body"))
        }
    }

    private func ipChangeTipBanner(_ tip: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: monitorAI.ipTipUsedAI ? "sparkles" : "network")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(MDTheme.secondary)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(monitorAI.ipTipUsedAI ? L10n.t("monitor.ip.tip_ai") : L10n.t("monitor.ip.tip_change"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MDTheme.secondary)
                MDAIClampedText(tip, maxHeight: 72)
                    .font(.system(size: 12.5))
                    .foregroundStyle(MDTheme.label)
            }
            Spacer(minLength: 0)
            if monitorAI.isIPLoading {
                ProgressView().controlSize(.mini)
            } else if monitorAI.isConfigured {
                Button(L10n.t("monitor.ai.scan")) {
                    monitorAI.refreshIPTip(preferAI: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MDTheme.surfaceInset, in: RoundedRectangle(cornerRadius: MDTheme.resultCardRadius, style: .continuous))
    }

    private var overviewCard: some View {
        MDCard(fillHeight: true) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(L10n.t("monitor.net.overview"))
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Text(d.mediaLabel)
                        .font(.system(size: 12))
                        .foregroundStyle(MDTheme.tertiary)
                }

                HStack(alignment: .center, spacing: 18) {
                    // 无已知链路容量时不画假百分比（有线/未知 rate 不再默认 1G）
                    let hasLinkCap = (d.linkSpeedBps ?? 0) > 0 || (d.transmitRateMbps ?? 0) > 0
                    MDRing(
                        progress: hasLinkCap ? ov.bandwidthUsage : 0,
                        lineWidth: 10,
                        size: 120,
                        tint: Color(hex: 0x5AC8FA),
                        center: hasLinkCap ? String(format: "%.0f%%", ov.bandwidthUsage * 100) : "—",
                        caption: L10n.t("monitor.net.bandwidth")
                    )

                    VStack(alignment: .leading, spacing: 10) {
                        metricBar(
                            title: L10n.t("monitor.net.download"),
                            value: Format.rate(primary?.bytesInPerSec),
                            progress: barProgress(primary?.bytesInPerSec, cap: d.linkSpeedBps),
                            showBar: (d.linkSpeedBps ?? 0) > 0,
                            tint: MDTheme.chart1
                        )
                        metricBar(
                            title: L10n.t("monitor.net.upload"),
                            value: Format.rate(primary?.bytesOutPerSec),
                            progress: barProgress(primary?.bytesOutPerSec, cap: d.linkSpeedBps),
                            showBar: (d.linkSpeedBps ?? 0) > 0,
                            tint: MDTheme.chart4
                        )
                        metricBar(
                            title: L10n.t("monitor.net.signal"),
                            value: d.rssi.map { "\($0) dBm" } ?? "—",
                            progress: rssiProgress(d.rssi),
                            tint: MDTheme.success
                        )
                        metricBar(
                            title: L10n.t("monitor.net.link_speed"),
                            value: linkSpeedText,
                            progress: linkSpeedProgress,
                            tint: Color(hex: 0x5AC8FA)
                        )
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var trafficCard: some View {
        MDCard(fillHeight: true) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.t("monitor.net.traffic"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(MDTheme.secondary)
                            .textCase(.uppercase)
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(Format.rate(ov.totalThroughput).replacingOccurrences(of: "/s", with: ""))
                                .font(.system(size: 22, weight: .semibold).monospacedDigit())
                            Text(L10n.t("monitor.net.last_ns", min(60, max(1, ov.history.count))))
                                .font(.system(size: 12))
                                .foregroundStyle(MDTheme.secondary)
                        }
                    }
                    Spacer()
                    HStack(spacing: 12) {
                        legendDot(MDTheme.chart1, L10n.t("monitor.net.download"))
                        legendDot(MDTheme.chart4, L10n.t("monitor.net.upload"))
                    }
                }

                DualLineChart(
                    down: ov.history.map(\.downBytesPerSec),
                    up: ov.history.map(\.upBytesPerSec),
                    downColor: MDTheme.chart1,
                    upColor: MDTheme.chart4
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .frame(minHeight: 160)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var detailsCard: some View {
        MDCard {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(L10n.t("monitor.net.details"))
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Text(localizedLinkKind(d.linkKind))
                        .font(.system(size: 12))
                        .foregroundStyle(MDTheme.tertiary)
                }
                .padding(.bottom, 8)

                detail("SSID", d.ssid ?? "—")
                detail(L10n.t("monitor.net.security"), d.security ?? "—")
                detail(L10n.t("monitor.net.band"), d.band ?? "—")
                detail(L10n.t("monitor.net.channel"), d.channel ?? "—")
                detail("RSSI", d.rssi.map { "\($0) dBm" } ?? "—")
                detail(L10n.t("monitor.net.noise"), d.noise.map { "\($0) dBm" } ?? "—")
                detail(L10n.t("monitor.net.phy"), d.phyMode ?? "—")
                detail(L10n.t("monitor.net.tx_rate"), d.transmitRateMbps.map { String(format: "%.0f Mbps", $0) } ?? "—")
                detail(L10n.t("monitor.net.local_ip"), d.localIPv4 ?? primary?.ip ?? "—")
                detail(L10n.t("monitor.net.public_ip"), publicIPDetailLine, last: false)
                detail(L10n.t("monitor.net.location"), ov.publicIPPlaceLabel ?? (d.publicIP == nil ? "—" : L10n.t("monitor.net.resolving")))
                detail(L10n.t("monitor.net.mac"), d.mac ?? "—")
                detail(L10n.t("monitor.net.gateway"), d.gateway ?? "—")
                detail("DNS", d.dns.isEmpty ? "—" : d.dns.joined(separator: " / "), last: true)
            }
        }
    }

    private var publicIPDetailLine: String {
        // 三态：关闭 / 查询中 / 已确认 — 关闭时不得显示「探测中」
        let enabled = UserDefaults.standard.object(forKey: NetworkUsageSampler.publicIPLookupDefaultsKey) as? Bool ?? false
        if !enabled {
            return L10n.t("monitor.ip.lookup_off")
        }
        if let ip = d.publicIP, !ip.isEmpty {
            return ip
        }
        return L10n.t("monitor.ip.probing")
    }

    private var ipHistoryCard: some View {
        MDCard {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text(L10n.t("monitor.ip.exit_title"))
                        .font(.system(size: 15, weight: .semibold))
                    Spacer(minLength: 8)
                    windowChips
                    Button {
                        confirmClear = true
                    } label: {
                        Text(L10n.t("monitor.clear_history_btn"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(MDTheme.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(MDTheme.surfaceInset, in: Capsule())
                            .overlay(Capsule().stroke(MDTheme.border, lineWidth: 0.5))
                    }
                    .buttonStyle(.plain)
                    .help(L10n.t("monitor.ip.clear_help"))
                }
                .padding(.bottom, 10)

                // Current stable row
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(L10n.t("monitor.ip.current_short"))
                            .font(.system(size: 12))
                            .foregroundStyle(MDTheme.secondary)
                            .frame(width: 40, alignment: .leading)
                        Text(d.publicIP ?? L10n.t("monitor.ip.wait_confirm"))
                            .font(.system(size: 13, weight: .semibold).monospacedDigit())
                            .foregroundStyle(MDTheme.label)
                            .textSelection(.enabled)
                        Spacer()
                        Text(ov.publicIPPlaceLabel ?? (d.publicIP == nil ? "" : L10n.t("monitor.ip.city_unknown")))
                            .font(.system(size: 12))
                            .foregroundStyle(MDTheme.tertiary)
                    }
                    HStack {
                        Text(L10n.t("monitor.ip.stable_prefix", Format.stableDuration(since: ov.publicIPConfirmedSince)))
                            .font(.system(size: 11))
                            .foregroundStyle(MDTheme.tertiary)
                        Spacer()
                        Text(L10n.t("monitor.ip.self_built"))
                            .font(.system(size: 10))
                            .foregroundStyle(MDTheme.tertiary)
                    }
                }
                .padding(.vertical, 8)

                MDRowSeparator(leading: 0)
                    .padding(.vertical, 4)

                if windowedHistory.isEmpty {
                    HStack(alignment: .top) {
                        Text(emptyHistoryTitle)
                            .font(.system(size: 13))
                            .foregroundStyle(MDTheme.secondary)
                        Spacer()
                        if let ip = d.publicIP {
                            Text(L10n.t("monitor.ip.exit_ip", ip))
                                .font(.system(size: 12).monospacedDigit())
                                .foregroundStyle(MDTheme.tertiary)
                        }
                    }
                    .padding(.vertical, 10)
                } else {
                    ForEach(Array(windowedHistory.enumerated()), id: \.element.id) { idx, e in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(Format.dayTime(e.date))
                                    .font(.system(size: 13))
                                    .foregroundStyle(MDTheme.label)
                                    .frame(minWidth: 88, alignment: .leading)
                                Spacer(minLength: 8)
                                Text(historyText(e))
                                    .font(.system(size: 12).monospacedDigit())
                                    .foregroundStyle(MDTheme.secondary)
                                    .multilineTextAlignment(.trailing)
                                    .textSelection(.enabled)
                            }
                            if let sub = historySubtitle(e) {
                                Text(sub)
                                    .font(.system(size: 11))
                                    .foregroundStyle(MDTheme.tertiary)
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                            }
                        }
                        .padding(.vertical, 8)
                        if idx < windowedHistory.count - 1 {
                            MDRowSeparator(leading: 0)
                        }
                    }
                }
            }
        }
    }

    private var windowChips: some View {
        HStack(spacing: 0) {
            ForEach([(3, L10n.t("monitor.ip.window_3d")), (5, L10n.t("monitor.ip.window_5d")), (7, L10n.t("monitor.ip.window_7d")), (0, L10n.t("monitor.ip.window_all"))], id: \.0) { days, title in
                Button {
                    windowDays = days
                } label: {
                    Text(title)
                        .font(.system(size: 10, weight: windowDays == days ? .semibold : .regular))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(
                            Capsule().fill(windowDays == days ? MDTheme.surface : Color.clear)
                        )
                        .foregroundStyle(windowDays == days ? MDTheme.label : MDTheme.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(Capsule().fill(MDTheme.surfaceInset))
        .overlay(Capsule().stroke(MDTheme.border, lineWidth: 0.5))
    }

    private var emptyHistoryTitle: String {
        if windowDays <= 0 {
            return L10n.t("monitor.ip.empty_all")
        }
        return L10n.t("monitor.ip.empty_window", windowDays)
    }

    private func localizeIPNote(_ note: String) -> String {
        if note == "first_confirm" || note == "首次确认" {
            return L10n.t("monitor.ip.note_first")
        }
        return note
    }

    private func localizedLinkKind(_ raw: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t == "Network" || t == "网络" { return L10n.t("monitor.net.kind") }
        return t
    }

    private func historyText(_ e: IPHistoryEntry) -> String {
        if let note = e.note, e.from == nil, let to = e.to { return "\(to) · \(localizeIPNote(note))" }
        if let note = e.note, e.to == nil { return localizeIPNote(note) }
        if let from = e.from, let to = e.to { return "\(from) → \(to)" }
        if let to = e.to { return to }
        return e.note.map { localizeIPNote($0) } ?? "—"
    }

    private func historySubtitle(_ e: IPHistoryEntry) -> String? {
        var parts: [String] = []
        if let p = e.placeLabel { parts.append(p) }
        if let ssid = e.ssid, !ssid.isEmpty { parts.append(ssid) }
        else if let iface = e.interfaceName, !iface.isEmpty { parts.append(iface) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var linkSpeedText: String {
        if let mbps = d.transmitRateMbps, mbps > 0 {
            if mbps >= 1000 { return String(format: "%.1f Gbps", mbps / 1000) }
            return String(format: "%.0f Mbps", mbps)
        }
        if let bps = d.linkSpeedBps {
            let mbps = bps * 8 / 1_000_000
            if mbps >= 1000 { return String(format: "%.1f Gbps", mbps / 1000) }
            return String(format: "%.0f Mbps", mbps)
        }
        return "—"
    }

    private var linkSpeedProgress: Double {
        // 未知协商速率：进度 0（条上仍显示「—」），不再假 40%
        guard let mbps = d.transmitRateMbps, mbps > 0 else { return 0 }
        return min(1, mbps / 2400)
    }

    private func rssiProgress(_ rssi: Int?) -> Double {
        guard let rssi else { return 0 }
        // -30 excellent … -90 poor
        return max(0, min(1, Double(rssi + 90) / 60))
    }

    /// 链路容量未知时不假设 20/50 MB/s；返回 0 且 UI 可隐藏条。
    private func barProgress(_ rate: Double?, cap: Double?) -> Double {
        guard let rate, let cap, cap > 0 else { return 0 }
        return min(1, rate / cap)
    }

    private func metricBar(
        title: String,
        value: String,
        progress: Double,
        showBar: Bool = true,
        tint: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.system(size: 12))
                    .foregroundStyle(MDTheme.secondary)
                Spacer()
                Text(value)
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(MDTheme.label)
            }
            // 容量未知：只显示字节速率，不画假百分比条
            if showBar {
                MDProgressBar(progress: progress, tint: tint, height: 5)
            }
        }
    }

    private func detail(_ k: String, _ v: String, last: Bool = false) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(k)
                    .font(.system(size: 13))
                    .foregroundStyle(MDTheme.secondary)
                    .frame(width: 88, alignment: .leading)
                Spacer(minLength: 12)
                Text(v)
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(MDTheme.label)
                    .multilineTextAlignment(.trailing)
            }
            .padding(.vertical, 9)
            if !last {
                MDRowSeparator(leading: 0)
            }
        }
    }

    private func legendDot(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.system(size: 11)).foregroundStyle(MDTheme.secondary)
        }
    }
}

// MARK: - Dual line chart

struct DualLineChart: View {
    var down: [Double]
    var up: [Double]
    var downColor: Color
    var upColor: Color

    var body: some View {
        // Fixed-height chart; avoid unconstrained GeometryReader layout thrash.
        Canvas { context, size in
            let w = size.width
            let h = size.height
            guard w > 1, h > 1 else { return }
            let maxV = max(down.max() ?? 0, up.max() ?? 0, 1)

            for i in 1...3 {
                let y = h * CGFloat(i) / 4
                var grid = Path()
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: w, y: y))
                context.stroke(grid, with: .color(MDTheme.separator), lineWidth: 1)
            }

            context.stroke(
                linePath(values: down, maxV: maxV, w: w, h: h),
                with: .color(downColor),
                style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
            )
            context.stroke(
                linePath(values: up, maxV: maxV, w: w, h: h),
                with: .color(upColor),
                style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
            )
        }
        .frame(maxWidth: .infinity)
        .frame(minHeight: 160)
        .layoutPriority(1)
        .clipped()
    }

    private func linePath(values: [Double], maxV: Double, w: CGFloat, h: CGFloat) -> Path {
        Path { path in
            guard values.count > 1 else { return }
            for (i, v) in values.enumerated() {
                let x = w * CGFloat(i) / CGFloat(values.count - 1)
                let y = h - (CGFloat(v / maxV) * (h - 8) + 4)
                if i == 0 { path.move(to: CGPoint(x: x, y: y)) }
                else { path.addLine(to: CGPoint(x: x, y: y)) }
            }
        }
    }
}

/// 三线综合占用（CPU/RAM/GPU）— Dashboard 对齐线框
struct TripleLineChart: View {
    var cpu: [Double]
    var ram: [Double]
    var gpu: [Double]
    var cpuColor: Color = MDTheme.chart1
    var ramColor: Color = MDTheme.chart2
    var gpuColor: Color = MDTheme.chart3

    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            guard w > 1, h > 1 else { return }
            let maxV = max(cpu.max() ?? 0, ram.max() ?? 0, gpu.max() ?? 0, 1)

            for i in 1...3 {
                let y = h * CGFloat(i) / 4
                var grid = Path()
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: w, y: y))
                context.stroke(grid, with: .color(MDTheme.separator), lineWidth: 1)
            }

            context.stroke(path(cpu, maxV, w, h), with: .color(cpuColor), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            context.stroke(path(ram, maxV, w, h), with: .color(ramColor), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            context.stroke(path(gpu, maxV, w, h), with: .color(gpuColor), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        }
        .frame(maxWidth: .infinity)
        .frame(minHeight: 180)
        .layoutPriority(1)
        .clipped()
    }

    private func path(_ values: [Double], _ maxV: Double, _ w: CGFloat, _ h: CGFloat) -> Path {
        Path { path in
            guard values.count > 1 else { return }
            for (i, v) in values.enumerated() {
                let x = w * CGFloat(i) / CGFloat(values.count - 1)
                let y = h - (CGFloat(min(1, v / maxV)) * (h - 10) + 5)
                if i == 0 { path.move(to: CGPoint(x: x, y: y)) }
                else { path.addLine(to: CGPoint(x: x, y: y)) }
            }
        }
    }
}

/// Normalized [0...1] live trend line for CPU, GPU, and RAM detail panes.
struct SingleLineChart: View {
    var values: [Double]
    var color: Color
    var height: CGFloat = 110

    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            guard w > 1, h > 1 else { return }

            for i in 1...3 {
                let y = h * CGFloat(i) / 4
                var grid = Path()
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: w, y: y))
                context.stroke(grid, with: .color(MDTheme.separator), lineWidth: 0.8)
            }

            let pts = Array(values.suffix(60))
            guard pts.count > 1 else { return }

            var line = Path()
            for (i, raw) in pts.enumerated() {
                let clamped = min(1, max(0, raw.isFinite ? raw : 0))
                let x = w * CGFloat(i) / CGFloat(pts.count - 1)
                let y = h - (CGFloat(clamped) * (h - 10) + 5)
                if i == 0 { line.move(to: CGPoint(x: x, y: y)) }
                else { line.addLine(to: CGPoint(x: x, y: y)) }
            }

            var fill = line
            fill.addLine(to: CGPoint(x: w, y: h))
            fill.addLine(to: CGPoint(x: 0, y: h))
            fill.closeSubpath()
            context.fill(
                fill,
                with: .linearGradient(
                    Gradient(colors: [color.opacity(0.22), color.opacity(0.02)]),
                    startPoint: .zero,
                    endPoint: CGPoint(x: 0, y: h)
                )
            )
            context.stroke(
                line,
                with: .color(color),
                style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
            )
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .clipped()
    }
}

// MARK: - Other panes (keep denser chrome)

// MARK: - Shared process action runner & expandable family tree

private enum MonitorFamilyPrimaryMetric {
    case cpu
    case ram
    case gpu
}

private enum MonitorMemberSortMode {
    case load
    case age
}

private struct ExpandableFamilyRowItem: Identifiable {
    let id: String
    let name: String
    let detail: String
    let value: String
    let oldestElapsedSeconds: TimeInterval?
    let rootPID: Int?
    let customAction: DefierAction?
    let totalProcessCount: Int
    let members: [ProcessFamilyMember]
    let highlight: Bool
}

@MainActor
private enum MonitorProcessActionRunner {
    static func roleLabel(for role: ProcessSubprocessRole) -> String {
        switch role {
        case .mainApp: return L10n.t("monitor.proc.role.main_app")
        case .gpuHelper: return L10n.t("monitor.proc.role.gpu_helper")
        case .rendererHelper: return L10n.t("monitor.proc.role.renderer")
        case .extensionOrPlugin: return L10n.t("monitor.proc.role.plugin")
        case .languageServer: return L10n.t("monitor.proc.role.language_server")
        case .networkService: return L10n.t("monitor.proc.role.network")
        case .mediaService: return L10n.t("monitor.proc.role.media")
        case .utilityHelper: return L10n.t("monitor.proc.role.utility")
        case .automatedBrowser: return L10n.t("monitor.proc.role.auto_browser")
        case .backgroundWorker: return L10n.t("monitor.proc.role.background")
        case .systemService: return L10n.t("monitor.proc.role.system")
        }
    }

    static func supportsForceStop(_ action: MonitorDirectProcessAction) -> Bool {
        switch action {
        case .resetGPUProcess, .terminateRenderer, .terminateBackgroundProcess:
            return true
        case .terminateAutomatedBrowser, .quitApplication:
            return false
        }
    }

    static func inlineActionTitle(for action: MonitorDirectProcessAction, inMemberDrawer: Bool = false) -> String {
        switch action {
        case .resetGPUProcess: return L10n.t("monitor.proc.act.reset_gpu")
        case .terminateRenderer: return inMemberDrawer ? L10n.t("monitor.proc.act.end_bg") : L10n.t("monitor.proc.act.end_renderer")
        case .terminateAutomatedBrowser, .terminateBackgroundProcess: return L10n.t("monitor.proc.act.end_bg")
        case .quitApplication: return inMemberDrawer ? L10n.t("monitor.proc.act.quit_app_full") : L10n.t("monitor.proc.act.quit_app")
        }
    }

    static func directActionTint(for action: MonitorDirectProcessAction) -> Color? {
        return nil
    }

    static func contextActionTitle(for action: MonitorDirectProcessAction) -> String {
        switch action {
        case .resetGPUProcess: return L10n.t("diag.act.reset_gpu_process")
        case .terminateRenderer: return L10n.t("monitor.runaway.clean_single")
        case .terminateAutomatedBrowser: return L10n.t("diag.act.quit_auto_browser")
        case .quitApplication: return L10n.t("diag.quit_process")
        case .terminateBackgroundProcess: return L10n.t("diag.act.terminate_bg_process")
        }
    }

    static func contextActionIcon(for action: MonitorDirectProcessAction) -> String {
        switch action {
        case .resetGPUProcess: return "arrow.clockwise.circle"
        default: return "xmark.circle"
        }
    }

    /// Re-verifies process identity, shows plain-language confirmation dialog, and dispatches signal.
    static func confirmAndSignal(
        _ action: MonitorDirectProcessAction,
        displayName: String,
        forceKill: Bool
    ) -> Bool {
        let id = action.identity
        let pidInt = Int(id.pid)
        let alert = NSAlert()
        switch action {
        case .resetGPUProcess:
            guard RunawaySubprocessExit.validatedGPUHelperIdentity(pid: id.pid, expected: id) != nil else { return false }
            if forceKill {
                alert.messageText = L10n.t("monitor.runaway.confirm_gpu_force_title", displayName)
                alert.informativeText = L10n.t("monitor.runaway.confirm_gpu_force_body", pidInt)
                alert.addButton(withTitle: L10n.t("monitor.runaway.force_stop"))
            } else {
                alert.messageText = L10n.t("monitor.runaway.confirm_gpu_title", displayName)
                alert.informativeText = L10n.t("monitor.runaway.confirm_gpu_body", pidInt)
                alert.addButton(withTitle: L10n.t("monitor.runaway.reset_gpu"))
            }
        case .terminateRenderer:
            guard RunawaySubprocessExit.validatedRendererIdentity(pid: id.pid, expected: id) != nil else { return false }
            if forceKill {
                alert.messageText = L10n.t("monitor.runaway.confirm_force_title", displayName, 1)
                alert.informativeText = L10n.t("monitor.runaway.confirm_force_body", String(pidInt))
                alert.addButton(withTitle: L10n.t("monitor.runaway.force_stop"))
            } else {
                alert.messageText = L10n.t("monitor.runaway.confirm_renderers_title", displayName, 1)
                alert.informativeText = L10n.t("monitor.runaway.confirm_renderers_body", String(pidInt))
                alert.addButton(withTitle: L10n.t("monitor.runaway.clean_single"))
            }
        case .terminateAutomatedBrowser:
            guard DefierActionGuard.validatedAutomatedBrowserIdentity(pid: pidInt, expected: id) != nil else { return false }
            alert.messageText = L10n.t("diag.auto_browser.confirm", displayName)
            alert.informativeText = L10n.t("diag.auto_browser.confirm_body", pidInt)
            alert.addButton(withTitle: L10n.t("diag.act.quit_auto_browser"))
        case .quitApplication:
            guard DefierActionGuard.validatedQuitIdentity(pid: pidInt, expected: id) != nil else { return false }
            alert.messageText = L10n.t("process.quit_title", displayName)
            alert.informativeText = L10n.t("process.quit_body")
            alert.addButton(withTitle: L10n.t("process.quit_action"))
        case .terminateBackgroundProcess:
            guard RunawaySubprocessExit.validatedBackgroundProcessIdentity(pid: id.pid, expected: id) != nil else { return false }
            if forceKill {
                alert.messageText = L10n.t("monitor.runaway.confirm_bg_force_title", displayName)
                alert.informativeText = L10n.t("monitor.runaway.confirm_bg_force_body", pidInt)
                alert.addButton(withTitle: L10n.t("monitor.runaway.force_stop"))
            } else {
                alert.messageText = L10n.t("monitor.runaway.confirm_bg_title", displayName)
                alert.informativeText = L10n.t("monitor.runaway.confirm_bg_body", pidInt)
                alert.addButton(withTitle: L10n.t("diag.act.terminate_bg_process"))
            }
        }
        alert.addButton(withTitle: L10n.t("common.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return false }

        let sig: Int32 = forceKill ? SIGKILL : SIGTERM
        let outcome: MonitoredApplicationExit.Result
        switch action {
        case .resetGPUProcess:
            outcome = RunawaySubprocessExit.resetGPUProcess(id, signal: sig)
        case .terminateRenderer:
            outcome = RunawaySubprocessExit.terminateRenderer(id, signal: sig)
        case .terminateAutomatedBrowser:
            outcome = AutomatedBrowserExit.terminate(id)
        case .quitApplication:
            outcome = MonitoredApplicationExit.request(id)
        case .terminateBackgroundProcess:
            outcome = RunawaySubprocessExit.terminateBackgroundProcess(id, signal: sig)
        }
        return outcome == .requested
    }

    /// Waits for process exit & fresh telemetry, checking honest GPU recovery when restarting a graphics helper.
    static func verifyAfterSignal(
        _ action: MonitorDirectProcessAction,
        displayName: String,
        monitor: MonitorService
    ) async -> (stillAlive: Bool, bannerMessage: String?, isWarning: Bool) {
        let id = action.identity
        let pidInt = Int(id.pid)
        switch action {
        case .resetGPUProcess:
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            _ = await monitor.refreshAfterProcessAction()
            let check = MonitorDirectProcessAction.evaluateGPURestartOutcome(
                originalIdentity: id,
                originalStillAlive: id.isCurrent(),
                appPath: id.appPath,
                topGPU: monitor.snapshot.topGPU,
                gpuFamilies: monitor.snapshot.gpuFamilies
            )
            switch check {
            case .stillRunning(let pid):
                return (true, L10n.t("monitor.runaway.gpu_still_running", Int(pid)), true)
            case .calmedDown:
                return (false, L10n.t("monitor.runaway.verified_gpu_cleared", displayName, pidInt), false)
            case .respawnedStillHot(let newPID, let pct):
                let pctStr = String(format: "%.0f", pct)
                if let newPID {
                    return (false, L10n.t("monitor.runaway.gpu_respawned_hot", pidInt, newPID, pctStr), true)
                }
                return (false, L10n.t("monitor.runaway.gpu_respawned_hot_family", pidInt, pctStr), true)
            }
        case .terminateRenderer, .terminateBackgroundProcess, .terminateAutomatedBrowser, .quitApplication:
            try? await Task.sleep(nanoseconds: 1_300_000_000)
            _ = await monitor.refreshAfterProcessAction()
            return (id.isCurrent(), nil, false)
        }
    }

    static func familyDetailText(for fam: ProcessFamilySummary, now: Date = Date()) -> String {
        let oldestAge = fam.oldestElapsedSeconds(at: now).map { Format.processAge(seconds: $0) }
        switch fam.kind {
        case .automatedBrowser:
            let hint = fam.automationHint ?? "automation"
            if let oldestAge {
                return L10n.t("monitor.family.procs_hint_age", fam.processCount, hint, oldestAge)
            }
            return L10n.t("monitor.family.procs_hint", fam.processCount, hint)
        case .iosSimulator:
            let devs = fam.bootedSimulators.map(\.name).joined(separator: ", ")
            if devs.isEmpty {
                if let oldestAge {
                    return L10n.t("monitor.family.procs_age", fam.processCount, oldestAge)
                }
                return L10n.t("monitor.family.procs", fam.processCount)
            }
            if let oldestAge {
                return L10n.t("monitor.family.procs_hint_age", fam.processCount, devs, oldestAge)
            }
            return L10n.t("monitor.family.procs_hint", fam.processCount, devs)
        default:
            if let oldestAge {
                return L10n.t("monitor.family.procs_age", fam.processCount, oldestAge)
            }
            return L10n.t("monitor.family.procs", fam.processCount)
        }
    }

    static func familyDisplayName(for fam: ProcessFamilySummary) -> String {
        switch fam.kind {
        case .automatedBrowser:
            return L10n.t("monitor.family.auto_browser", fam.name)
        case .iosSimulator:
            return L10n.t("monitor.family.ios_sim")
        default:
            return fam.name
        }
    }

    static func familyCustomAction(for fam: ProcessFamilySummary) -> DefierAction? {
        switch fam.kind {
        case .automatedBrowser:
            guard let rpid = fam.rootPID else { return nil }
            return DefierAction(
                kind: .quitAutomatedBrowser,
                title: L10n.t("diag.act.quit_auto_browser"),
                processPID: rpid,
                processName: fam.name,
                processIdentity: fam.rootIdentity
            )
        case .iosSimulator:
            guard fam.hasActiveSimulatedOS || !fam.bootedSimulators.isEmpty else { return nil }
            return DefierAction(
                kind: .shutdownSimulators,
                title: L10n.t("diag.act.shutdown_sim")
            )
        default:
            return nil
        }
    }
}

private struct MDExpandableFamilyList: View {
    let items: [ExpandableFamilyRowItem]
    let primaryMetric: MonitorFamilyPrimaryMetric

    @State private var expandedIDs: Set<String> = []
    @State private var sortModeByFamily: [String: MonitorMemberSortMode] = [:]
    @State private var resolvedRootActions: [Int: MonitorDirectProcessAction] = [:]
    @State private var stubbornRunIDs: Set<String> = []
    @State private var actingPID: Int?
    @State private var bannerMessage: String?
    @State private var bannerIsWarning = false
    @State private var clearBannerTask: Task<Void, Never>?

    private var rootPIDTaskKey: String {
        items.compactMap { item in
            guard let v = item.rootPID, v > 0 else { return nil }
            return String(v)
        }.joined(separator: ",")
    }

    private var hasAnyRootAction: Bool {
        items.contains { item in
            if item.customAction != nil { return true }
            if let rpid = item.rootPID, rpid > 0, resolvedRootActions[rpid] != nil { return true }
            return false
        }
    }

    var body: some View {
        let showRootActionColumn = hasAnyRootAction
        VStack(alignment: .leading, spacing: 0) {
            if let msg = bannerMessage, !msg.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: bannerIsWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(bannerIsWarning ? MDTheme.warning : MDTheme.success)
                        .padding(.top, 1)
                    Text(msg)
                        .font(.system(size: 11.5))
                        .foregroundStyle(MDTheme.label)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button {
                        clearBannerTask?.cancel()
                        bannerMessage = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(MDTheme.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.t("common.clear"))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    MDTheme.surfaceInset,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(MDTheme.subtleBorder, lineWidth: 0.5)
                )
                .padding(.bottom, 8)
            }

            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                let canExpand = !item.members.isEmpty && (item.totalProcessCount > 1 || item.members.count > 1)
                let isExpanded = canExpand && expandedIDs.contains(item.id)
                let directRoot = (item.customAction == nil) ? item.rootPID.flatMap { resolvedRootActions[$0] } : nil

                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 6) {
                        Group {
                            if canExpand {
                                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(MDTheme.tertiary)
                                    .frame(width: 14, height: 14)
                            } else {
                                Color.clear.frame(width: 14, height: 14)
                            }
                        }

                        MDProcessRow(name: item.name, detail: item.detail, value: item.value)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                guard canExpand else { return }
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    if expandedIDs.contains(item.id) {
                                        expandedIDs.remove(item.id)
                                    } else {
                                        expandedIDs.insert(item.id)
                                    }
                                }
                            }

                        if showRootActionColumn {
                            actionButtonSlot(
                                special: item.customAction,
                                direct: directRoot,
                                displayName: item.name,
                                inMemberDrawer: false
                            )
                            .frame(minWidth: 96, alignment: .trailing)
                        }
                    }
                    .padding(.horizontal, 4)
                    .background(item.highlight ? MDTheme.surfaceSelected : Color.clear,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .mdRowHover(cornerRadius: 6)
                    .contextMenu {
                        if canExpand {
                            Button {
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    if expandedIDs.contains(item.id) {
                                        expandedIDs.remove(item.id)
                                    } else {
                                        expandedIDs.insert(item.id)
                                    }
                                }
                            } label: {
                                Label(
                                    isExpanded ? L10n.t("common.collapse") : L10n.t("common.expand"),
                                    systemImage: isExpanded ? "chevron.up" : "chevron.down"
                                )
                            }
                            Divider()
                        }
                        if let special = item.customAction {
                            Button {
                                AppNavigator.shared.handle(special)
                            } label: {
                                Label(special.buttonLabel, systemImage: "xmark.circle")
                            }
                            Divider()
                        }
                        if let rpid = item.rootPID {
                            if let pid32 = pid_t(exactly: rpid),
                               let app = NSRunningApplication(processIdentifier: pid32),
                               let bundleURL = app.bundleURL {
                                Button {
                                    NSWorkspace.shared.activateFileViewerSelecting([bundleURL])
                                } label: {
                                    Label(L10n.t("diskmap.reveal"), systemImage: "folder")
                                }
                                Button {
                                    AppNavigator.shared.focusSoftware(
                                        path: bundleURL.path,
                                        bundleID: app.bundleIdentifier,
                                        name: app.localizedName ?? item.name
                                    )
                                } label: {
                                    Label(L10n.t("history.software"), systemImage: "square.grid.2x2")
                                }
                            }
                            if let directRoot {
                                Button {
                                    runDirectAction(directRoot, displayName: item.name, forceKill: false)
                                } label: {
                                    Label(
                                        MonitorProcessActionRunner.contextActionTitle(for: directRoot),
                                        systemImage: MonitorProcessActionRunner.contextActionIcon(for: directRoot)
                                    )
                                }
                                if MonitorProcessActionRunner.supportsForceStop(directRoot) {
                                    Button {
                                        runDirectAction(directRoot, displayName: item.name, forceKill: true)
                                    } label: {
                                        Label(L10n.t("monitor.proc.act.force_stop"), systemImage: "bolt.slash")
                                    }
                                }
                            }
                            Divider()
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString("\(item.name) (PID \(rpid))", forType: .string)
                            } label: {
                                Label(L10n.t("context.copy_pid"), systemImage: "doc.on.doc")
                            }
                        }
                    }

                    if isExpanded {
                        expandedDrawer(for: item)
                            .padding(.leading, 18)
                            .padding(.trailing, 4)
                            .padding(.top, 4)
                            .padding(.bottom, 8)
                    }
                }

                if idx < items.count - 1 {
                    MDRowSeparator(leading: 24)
                }
            }
        }
        .task(id: rootPIDTaskKey) {
            var uniquePIDs: [Int] = []
            var seen = Set<Int>()
            for item in items {
                if let v = item.rootPID, v > 1, seen.insert(v).inserted {
                    uniquePIDs.append(v)
                }
            }
            guard !uniquePIDs.isEmpty else {
                resolvedRootActions = [:]
                return
            }
            let resolved = await Task.detached(priority: .utility) { () -> [Int: MonitorDirectProcessAction] in
                var map: [Int: MonitorDirectProcessAction] = [:]
                map.reserveCapacity(uniquePIDs.count)
                for p in uniquePIDs {
                    if Task.isCancelled { break }
                    if let pid32 = Int32(exactly: p),
                       let action = MonitorDirectProcessAction.resolve(pid: pid32) {
                        map[p] = action
                    }
                }
                return map
            }.value
            guard !Task.isCancelled else { return }
            resolvedRootActions = resolved
        }
        .onDisappear {
            clearBannerTask?.cancel()
        }
    }

    private func expandedDrawer(for item: ExpandableFamilyRowItem) -> some View {
        let sortMode = sortModeByFamily[item.id] ?? .load
        let sortedMembers = sortMembers(item.members, mode: sortMode)
        let summaryText = item.totalProcessCount > item.members.count
            ? L10n.t("monitor.family.members_summary", item.members.count, item.totalProcessCount)
            : L10n.t("monitor.family.members_all", item.members.count)

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(summaryText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(MDTheme.tertiary)
                Spacer(minLength: 8)
                HStack(spacing: 2) {
                    sortPill(title: L10n.t("monitor.family.sort_load"), active: sortMode == .load) {
                        sortModeByFamily[item.id] = .load
                    }
                    sortPill(title: L10n.t("monitor.family.sort_age"), active: sortMode == .age) {
                        sortModeByFamily[item.id] = .age
                    }
                }
                .padding(2)
                .background(MDTheme.surface.opacity(0.6), in: Capsule())
                .overlay(Capsule().strokeBorder(MDTheme.subtleBorder, lineWidth: 0.5))
            }
            .padding(.bottom, 2)

            VStack(spacing: 0) {
                ForEach(Array(sortedMembers.enumerated()), id: \.element.id) { mIdx, member in
                    memberRow(member, appName: item.name)
                    if mIdx < sortedMembers.count - 1 {
                        MDRowSeparator(leading: 6)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(MDTheme.surfaceInset, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func sortPill(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? MDTheme.label : MDTheme.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 2.5)
                .background(
                    active ? MDTheme.surface : Color.clear,
                    in: Capsule()
                )
                .overlay {
                    if active {
                        Capsule().strokeBorder(MDTheme.subtleBorder, lineWidth: 0.5)
                    }
                }
        }
        .buttonStyle(.plain)
    }

    private func memberRow(_ member: ProcessFamilyMember, appName: String) -> some View {
        let elapsed = member.elapsedSeconds()
        let ageStr = member.startSeconds > 0 ? Format.processAge(seconds: elapsed) : nil
        let isLongRunning = member.startSeconds > 0 && Format.isLongRunningProcess(seconds: elapsed)
        let roleTagTone: MDTag.Tone = .neutral

        return HStack(spacing: 8) {
            MDTag(text: MonitorProcessActionRunner.roleLabel(for: member.role), tone: roleTagTone)

            Text("PID \(member.pid)")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(MDTheme.label)
                .lineLimit(1)

            if let ageStr {
                Text(L10n.t("monitor.proc.age", ageStr))
                    .font(.system(size: 11, weight: isLongRunning ? .medium : .regular).monospacedDigit())
                    .foregroundStyle(isLongRunning ? MDTheme.secondary : MDTheme.tertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Text(memberMetricsText(member))
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(member.gpuUsage >= 50 || member.cpuUsage >= 80 ? MDTheme.warning : MDTheme.secondary)
                .lineLimit(1)

            actionButtonSlot(
                special: nil,
                direct: member.directAction,
                displayName: appName,
                inMemberDrawer: true
            )
            .frame(minWidth: 74, alignment: .trailing)
        }
        .padding(.vertical, 4)
        .contextMenu {
            if let direct = member.directAction {
                Button {
                    runDirectAction(direct, displayName: appName, forceKill: false)
                } label: {
                    Label(
                        MonitorProcessActionRunner.contextActionTitle(for: direct),
                        systemImage: MonitorProcessActionRunner.contextActionIcon(for: direct)
                    )
                }
                if MonitorProcessActionRunner.supportsForceStop(direct) {
                    Button {
                        runDirectAction(direct, displayName: appName, forceKill: true)
                    } label: {
                        Label(L10n.t("monitor.proc.act.force_stop"), systemImage: "bolt.slash")
                    }
                }
                Divider()
            }
            if let revealPath = member.identity?.appPath ?? member.identity?.executable {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: revealPath)])
                } label: {
                    Label(L10n.t("diskmap.reveal"), systemImage: "folder")
                }
            }
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("\(appName) · \(MonitorProcessActionRunner.roleLabel(for: member.role)) (PID \(member.pid))", forType: .string)
            } label: {
                Label(L10n.t("context.copy_pid"), systemImage: "doc.on.doc")
            }
        }
    }

    private func memberMetricsText(_ m: ProcessFamilyMember) -> String {
        var parts: [String] = []
        if m.gpuUsage >= 0.5 {
            parts.append(String(format: "%.0f%% GPU", m.gpuUsage))
        }
        if m.cpuUsage >= 0.5 || (parts.isEmpty && primaryMetric == .cpu) {
            parts.append(String(format: "%.1f%% CPU", m.cpuUsage))
        }
        if m.footprintBytes > 0 {
            parts.append(Format.memoryBytes(m.footprintBytes))
        }
        return parts.joined(separator: " · ")
    }

    private func sortMembers(_ members: [ProcessFamilyMember], mode: MonitorMemberSortMode) -> [ProcessFamilyMember] {
        switch mode {
        case .age:
            return members.sorted { a, b in
                let sa = a.startSeconds > 0 ? a.startSeconds : UInt64.max
                let sb = b.startSeconds > 0 ? b.startSeconds : UInt64.max
                if sa != sb { return sa < sb }
                let loadA = a.gpuUsage * 2 + a.cpuUsage
                let loadB = b.gpuUsage * 2 + b.cpuUsage
                if loadA != loadB { return loadA > loadB }
                return a.footprintBytes > b.footprintBytes
            }
        case .load:
            return members.sorted { a, b in
                switch primaryMetric {
                case .gpu:
                    if a.gpuUsage != b.gpuUsage { return a.gpuUsage > b.gpuUsage }
                    if a.cpuUsage != b.cpuUsage { return a.cpuUsage > b.cpuUsage }
                    if a.footprintBytes != b.footprintBytes { return a.footprintBytes > b.footprintBytes }
                case .cpu:
                    if a.cpuUsage != b.cpuUsage { return a.cpuUsage > b.cpuUsage }
                    if a.gpuUsage != b.gpuUsage { return a.gpuUsage > b.gpuUsage }
                    if a.footprintBytes != b.footprintBytes { return a.footprintBytes > b.footprintBytes }
                case .ram:
                    if a.footprintBytes != b.footprintBytes { return a.footprintBytes > b.footprintBytes }
                    if a.cpuUsage != b.cpuUsage { return a.cpuUsage > b.cpuUsage }
                }
                return a.pid < b.pid
            }
        }
    }

    @ViewBuilder
    private func actionButtonSlot(
        special: DefierAction?,
        direct: MonitorDirectProcessAction?,
        displayName: String,
        inMemberDrawer: Bool
    ) -> some View {
        if let special {
            Button(special.buttonLabel) {
                AppNavigator.shared.handle(special)
            }
            .buttonStyle(.bordered)
            .tint(nil)
            .controlSize(.mini)
            .fixedSize()
        } else if let direct {
            let pidInt = Int(direct.identity.pid)
            let isStubborn = MonitorProcessActionRunner.supportsForceStop(direct) && stubbornRunIDs.contains(direct.identity.id)
            let isBusy = actingPID == pidInt
            if isStubborn {
                Button(L10n.t("monitor.proc.act.force_stop")) {
                    runDirectAction(direct, displayName: displayName, forceKill: true)
                }
                .buttonStyle(.borderedProminent)
                .tint(MDTheme.danger)
                .controlSize(.mini)
                .fixedSize()
                .disabled(isBusy)
            } else {
                Button(MonitorProcessActionRunner.inlineActionTitle(for: direct, inMemberDrawer: inMemberDrawer)) {
                    runDirectAction(direct, displayName: displayName, forceKill: false)
                }
                .buttonStyle(.bordered)
                .tint(nil)
                .controlSize(.mini)
                .fixedSize()
                .disabled(isBusy)
            }
        } else {
            Color.clear.frame(width: 1, height: 1)
        }
    }

    private func runDirectAction(_ action: MonitorDirectProcessAction, displayName: String, forceKill: Bool) {
        guard actingPID == nil else { return }
        guard MonitorProcessActionRunner.confirmAndSignal(action, displayName: displayName, forceKill: forceKill) else {
            return
        }
        let id = action.identity
        let pidInt = Int(id.pid)
        actingPID = pidInt
        clearBannerTask?.cancel()
        if case .resetGPUProcess = action {
            bannerIsWarning = false
            bannerMessage = L10n.t("monitor.runaway.sent_gpu", displayName, pidInt)
        }
        Task { @MainActor in
            let result = await MonitorProcessActionRunner.verifyAfterSignal(
                action,
                displayName: displayName,
                monitor: MonitorService.shared
            )
            if result.stillAlive {
                if MonitorProcessActionRunner.supportsForceStop(action) {
                    stubbornRunIDs.insert(id.id)
                }
            } else {
                stubbornRunIDs.remove(id.id)
                resolvedRootActions.removeValue(forKey: pidInt)
            }
            if let msg = result.bannerMessage {
                bannerIsWarning = result.isWarning
                bannerMessage = msg
                if !result.isWarning {
                    clearBannerTask?.cancel()
                    clearBannerTask = Task {
                        try? await Task.sleep(nanoseconds: 10_000_000_000)
                        guard !Task.isCancelled else { return }
                        if !bannerIsWarning { bannerMessage = nil }
                    }
                }
            }
            actingPID = nil
        }
    }
}

// MARK: - Shared process list with native hairlines

private struct MDTopProcessList<P: Identifiable>: View {
    let processes: [P]
    let name: (P) -> String
    let detail: (P) -> String
    let value: (P) -> String
    var pid: ((P) -> Int?)? = nil
    var ageSeconds: ((P) -> TimeInterval?)? = nil
    var customAction: ((P) -> DefierAction?)? = nil
    var highlight: (P) -> Bool = { _ in false }

    @State private var resolvedActions: [Int: MonitorDirectProcessAction] = [:]
    @State private var stubbornRunIDs: Set<String> = []
    @State private var actingPID: Int?
    @State private var bannerMessage: String?
    @State private var bannerIsWarning = false
    @State private var clearBannerTask: Task<Void, Never>?

    private var pidTaskKey: String {
        guard let pid else { return "" }
        return processes.compactMap { p in
            guard let v = pid(p), v > 0 else { return nil }
            return String(v)
        }.joined(separator: ",")
    }

    private var hasAnyInlineAction: Bool {
        processes.contains { p in
            if customAction?(p) != nil { return true }
            if let procPID = pid?(p), procPID > 0, resolvedActions[procPID] != nil { return true }
            return false
        }
    }

    var body: some View {
        let showActionColumn = hasAnyInlineAction
        VStack(alignment: .leading, spacing: 0) {
            if let msg = bannerMessage, !msg.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: bannerIsWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(bannerIsWarning ? MDTheme.warning : MDTheme.success)
                        .padding(.top, 1)
                    Text(msg)
                        .font(.system(size: 11.5))
                        .foregroundStyle(MDTheme.label)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button {
                        clearBannerTask?.cancel()
                        bannerMessage = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(MDTheme.tertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.t("common.clear"))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    MDTheme.surfaceInset,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(MDTheme.subtleBorder, lineWidth: 0.5)
                )
                .padding(.bottom, 8)
            }

            ForEach(Array(processes.enumerated()), id: \.element.id) { idx, p in
                let procName = name(p)
                let procPID = pid?(p).flatMap { $0 > 0 ? $0 : nil }
                let special = customAction?(p)
                let direct = (special == nil) ? procPID.flatMap { resolvedActions[$0] } : nil
                let elapsed = ageSeconds?(p)
                let isLongRunning = elapsed.map { Format.isLongRunningProcess(seconds: $0) } ?? false

                HStack(spacing: 10) {
                    HStack(spacing: 8) {
                        Text(procName)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(MDTheme.label)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        HStack(spacing: 4) {
                            let det = detail(p)
                            if !det.isEmpty {
                                Text(det)
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(MDTheme.tertiary)
                                    .lineLimit(1)
                            }
                            if let elapsed {
                                if !det.isEmpty {
                                    Text("·")
                                        .font(.system(size: 11))
                                        .foregroundStyle(MDTheme.tertiary)
                                }
                                Text(L10n.t("monitor.proc.age", Format.processAge(seconds: elapsed)))
                                    .font(.system(size: 11, weight: isLongRunning ? .medium : .regular).monospacedDigit())
                                    .foregroundStyle(isLongRunning ? MDTheme.secondary : MDTheme.tertiary)
                                    .lineLimit(1)
                            }
                        }

                        Text(value(p))
                            .font(.system(size: 12.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(MDTheme.label)
                            .lineLimit(1)
                            .frame(minWidth: 64, alignment: .trailing)
                    }
                    .padding(.vertical, 5)

                    if showActionColumn {
                        inlineActionSlot(special: special, direct: direct, procName: procName, procPID: procPID)
                            .frame(minWidth: 96, alignment: .trailing)
                    }
                }
                .padding(.horizontal, 4)
                .background(highlight(p) ? MDTheme.surfaceSelected : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .mdRowHover(cornerRadius: 6)
                .contextMenu {
                    if let special {
                        Button {
                            AppNavigator.shared.handle(special)
                        } label: {
                            Label(special.buttonLabel, systemImage: "xmark.circle")
                        }
                        Divider()
                    }
                    if let procPID {
                        if let pid32 = pid_t(exactly: procPID),
                           let app = NSRunningApplication(processIdentifier: pid32),
                           let bundleURL = app.bundleURL {
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([bundleURL])
                            } label: {
                                Label(L10n.t("diskmap.reveal"), systemImage: "folder")
                            }
                            Button {
                                AppNavigator.shared.focusSoftware(
                                    path: bundleURL.path,
                                    bundleID: app.bundleIdentifier,
                                    name: app.localizedName ?? procName
                                )
                            } label: {
                                Label(L10n.t("history.software"), systemImage: "square.grid.2x2")
                            }
                        } else if let revealPath = direct?.identity.appPath ?? direct?.identity.executable {
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: revealPath)])
                            } label: {
                                Label(L10n.t("diskmap.reveal"), systemImage: "folder")
                            }
                        }
                        if let direct {
                            Button {
                                performDirectAction(direct, displayName: procName, forceKill: false)
                            } label: {
                                Label(
                                    MonitorProcessActionRunner.contextActionTitle(for: direct),
                                    systemImage: MonitorProcessActionRunner.contextActionIcon(for: direct)
                                )
                            }
                            if MonitorProcessActionRunner.supportsForceStop(direct) {
                                Button {
                                    performDirectAction(direct, displayName: procName, forceKill: true)
                                } label: {
                                    Label(L10n.t("monitor.proc.act.force_stop"), systemImage: "bolt.slash")
                                }
                            }
                        }
                        Divider()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("\(procName) (PID \(procPID))", forType: .string)
                        } label: {
                            Label(L10n.t("context.copy_pid"), systemImage: "doc.on.doc")
                        }
                    } else {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(procName, forType: .string)
                        } label: {
                            Label(L10n.t("chat.copy"), systemImage: "doc.on.doc")
                        }
                    }
                }
                if idx < processes.count - 1 {
                    MDRowSeparator(leading: 4)
                }
            }
        }
        .task(id: pidTaskKey) {
            guard let pid else {
                resolvedActions = [:]
                return
            }
            var uniquePIDs: [Int] = []
            var seen = Set<Int>()
            for p in processes {
                if let v = pid(p), v > 1, seen.insert(v).inserted {
                    uniquePIDs.append(v)
                }
            }
            guard !uniquePIDs.isEmpty else {
                resolvedActions = [:]
                return
            }
            let resolved = await Task.detached(priority: .utility) { () -> [Int: MonitorDirectProcessAction] in
                var map: [Int: MonitorDirectProcessAction] = [:]
                map.reserveCapacity(uniquePIDs.count)
                for p in uniquePIDs {
                    if Task.isCancelled { break }
                    if let pid32 = Int32(exactly: p),
                       let action = MonitorDirectProcessAction.resolve(pid: pid32) {
                        map[p] = action
                    }
                }
                return map
            }.value
            guard !Task.isCancelled else { return }
            resolvedActions = resolved
            let activeIDs = Set(resolved.values.map { $0.identity.id })
            stubbornRunIDs = stubbornRunIDs.intersection(activeIDs)
        }
        .onDisappear {
            clearBannerTask?.cancel()
        }
    }

    @ViewBuilder
    private func inlineActionSlot(
        special: DefierAction?,
        direct: MonitorDirectProcessAction?,
        procName: String,
        procPID: Int?
    ) -> some View {
        if let special {
            Button(special.buttonLabel) {
                AppNavigator.shared.handle(special)
            }
            .buttonStyle(.bordered)
            .tint(nil)
            .controlSize(.mini)
            .fixedSize()
        } else if let direct, let procPID {
            let isStubborn = MonitorProcessActionRunner.supportsForceStop(direct) && stubbornRunIDs.contains(direct.identity.id)
            let isBusy = actingPID == procPID
            if isStubborn {
                Button(L10n.t("monitor.proc.act.force_stop")) {
                    performDirectAction(direct, displayName: procName, forceKill: true)
                }
                .buttonStyle(.borderedProminent)
                .tint(MDTheme.danger)
                .controlSize(.mini)
                .fixedSize()
                .disabled(isBusy)
            } else {
                Button(MonitorProcessActionRunner.inlineActionTitle(for: direct)) {
                    performDirectAction(direct, displayName: procName, forceKill: false)
                }
                .buttonStyle(.bordered)
                .tint(nil)
                .controlSize(.mini)
                .fixedSize()
                .disabled(isBusy)
            }
        } else {
            Color.clear.frame(width: 1, height: 1)
        }
    }

    private func performDirectAction(
        _ action: MonitorDirectProcessAction,
        displayName: String,
        forceKill: Bool
    ) {
        guard actingPID == nil else { return }
        guard MonitorProcessActionRunner.confirmAndSignal(action, displayName: displayName, forceKill: forceKill) else {
            return
        }
        let id = action.identity
        let pidInt = Int(id.pid)
        actingPID = pidInt
        clearBannerTask?.cancel()
        if case .resetGPUProcess = action {
            bannerIsWarning = false
            bannerMessage = L10n.t("monitor.runaway.sent_gpu", displayName, pidInt)
        }
        Task { @MainActor in
            let result = await MonitorProcessActionRunner.verifyAfterSignal(
                action,
                displayName: displayName,
                monitor: MonitorService.shared
            )
            if result.stillAlive {
                if MonitorProcessActionRunner.supportsForceStop(action) {
                    stubbornRunIDs.insert(id.id)
                }
            } else {
                stubbornRunIDs.remove(id.id)
                resolvedActions.removeValue(forKey: pidInt)
            }
            if let msg = result.bannerMessage {
                bannerIsWarning = result.isWarning
                bannerMessage = msg
                if !result.isWarning {
                    clearBannerTask?.cancel()
                    clearBannerTask = Task {
                        try? await Task.sleep(nanoseconds: 10_000_000_000)
                        guard !Task.isCancelled else { return }
                        if !bannerIsWarning { bannerMessage = nil }
                    }
                }
            }
            actingPID = nil
        }
    }
}

struct MonitorDashboardPane: View {
    @EnvironmentObject private var monitor: MonitorService
    @ObservedObject private var monitorAI = MonitorAIAssist.shared
    var onOpenNetwork: () -> Void = {}
    var onSelectTab: (MonitorTab) -> Void = { _ in }
    @AppStorage("ip.history.window.days") private var windowDays: Int = 3
    @State private var hoveredKPI: MonitorTab?

    private var s: MonitorSnapshot { monitor.snapshot }
    private var cpu: CPULoad? { s.cpuIsFresh() ? s.cpu : nil }
    private var ram: RAMUsage? { s.ramIsFresh() ? s.ram : nil }
    private var systemDisk: DiskVolume? {
        s.systemDiskIsFresh() ? s.disks.first(where: DiagnosticScore.isSystemVolume) : nil
    }
    private var ov: NetworkOverview { s.networkOverview }
    private var windowed: [IPHistoryEntry] {
        windowDays <= 0 ? ov.ipHistory : ov.ipHistory(inLastDays: windowDays)
    }

    private var compositeUsage: Double? {
        guard let c = cpu?.totalUsage, let r = ram?.usage else { return nil }
        // GPU 利用率未接时不要当 0 参与均值（会把综合占用假压低）
        if let g = s.gpus.first?.utilization {
            return min(1, (c + r + g) / 3)
        }
        return min(1, (c + r) / 2)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 0) 状态一句：规则秒出；配 AI 可润色（AI 盘点）
            dashStatusStrip

            // 0.5) 疑似失控空转进程（仅在检测到久烧高 CPU 且几乎无磁盘产出时显示）
            MonitorRunawayProcessesCard()

            // 1) KPI 四卡 — 点击直达对应监控详情页（健康态自然绿，仅高负载转暖琥珀/红）
            HStack(alignment: .top, spacing: 12) {
                dashKPI(
                    "CPU",
                    Format.percent(cpu?.totalUsage),
                    cpu?.totalUsage,
                    kpiMeterTint(cpu?.totalUsage),
                    footer: cpuFooter,
                    tab: .cpu
                )
                dashKPI(
                    "GPU",
                    s.gpus.first?.utilization.map { Format.percent($0) } ?? "—",
                    s.gpus.first?.utilization,
                    kpiMeterTint(s.gpus.first?.utilization),
                    footer: gpuFooter,
                    tab: .gpu
                )
                dashKPI(
                    L10n.t("diag.kpi.memory"),
                    ramValueLabel,
                    ram?.usage,
                    kpiMeterTint(ram?.usage),
                    footer: ramFooter,
                    tab: .ram
                )
                dashKPI(
                    L10n.t("monitor.kpi.disk_used"),
                    diskValueLabel,
                    systemDisk?.usage,
                    kpiMeterTint(systemDisk?.usage, warnAt: 0.85, highAt: 0.93),
                    footer: diskFooter,
                    tab: .disk
                )
            }
            .fixedSize(horizontal: false, vertical: true)

            // 2) 综合占用 | 本机硬件摘要
            MDEqualSplit {
                compositeChartCard
            } right: {
                hostSummaryCard
            }

            // 3) 公网出口 · 抖动
            ipExitSummaryCard

            // 4) Top 进程
            MDCard {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        MDSectionTitle(title: L10n.t("monitor.top_cpu"), meta: L10n.t("monitor.top_by_cpu"))
                        Button(L10n.t("monitor.tab.cpu")) { onSelectTab(.cpu) }
                            .buttonStyle(.bordered)
                            .tint(nil)
                            .controlSize(.mini)
                    }
                    MDTopProcessList(
                        processes: Array(s.topCPU.prefix(8)),
                        name: { $0.name },
                        detail: { "PID \($0.pid)" },
                        value: { String(format: "%.1f%%", $0.usage) },
                        pid: { $0.pid },
                        ageSeconds: { $0.identity.flatMap { $0.startSeconds > 0 ? $0.elapsedSeconds() : nil } }
                    )
                }
            }
        }
        .onAppear {
            MonitorAIAssist.shared.start(monitor: monitor)
            monitorAI.refreshDashboard(preferAI: monitorAI.isConfigured, force: false)
        }
    }

    // MARK: Dashboard 状态一句

    private var dashStatusStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: monitorAI.dashUsedAI ? "sparkles" : "gauge.with.dots.needle.67percent")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MDTheme.secondary)
                Text(monitorAI.dashUsedAI ? L10n.t("monitor.ai_review") : L10n.t("monitor.live"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MDTheme.secondary)
                if monitorAI.isDashLoading {
                    ProgressView().controlSize(.mini)
                }
                Spacer(minLength: 4)
                if monitorAI.isConfigured {
                    Button {
                        monitorAI.refreshDashboard(preferAI: true, force: true)
                    } label: {
                        Text(L10n.t("monitor.ai.scan"))
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(monitorAI.isDashLoading)
                }
            }

            TimelineView(.periodic(from: .now, by: 5)) { timeline in
                let line = monitorAI.dashLine.isEmpty || !s.hasFreshDiagnosticMetrics(at: timeline.date)
                    ? MonitorAIAssist.ruleDashLine(snapshot: s)
                    : monitorAI.dashLine
                MDAIClampedText(line)
                    .font(.system(size: 12.5))
                    .foregroundStyle(MDTheme.label)
            }

            if let note = monitorAI.dashStaleNote, !note.isEmpty {
                Text(note)
                    .font(.system(size: 10))
                    .foregroundStyle(MDTheme.tertiary)
            }

        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MDTheme.surfaceInset, in: RoundedRectangle(cornerRadius: MDTheme.resultCardRadius, style: .continuous))
    }

    // MARK: KPI helpers

    private var cpuFooter: String {
        let cores = s.host.cpuCoreLabel
        let n = s.topCPU.filter { $0.usage >= 1 }.count
        return L10n.t("monitor.kpi.active", cores, n)
    }

    private var gpuFooter: String {
        if let g = s.gpus.first, !g.model.isEmpty {
            let label: String
            if let cores = g.cores, cores > 0 {
                label = "\(g.model) · \(L10n.t("monitor.gpu.cores_value", cores))"
            } else {
                label = g.model
            }
            if let u = g.utilization {
                return u < 0.05 ? L10n.t("monitor.kpi.idle", label) : label
            }
            return L10n.t("monitor.kpi.util_na", label)
        }
        return s.host.gpuCoreLabel == "—" ? L10n.t("monitor.kpi.gpu_enum") : s.host.gpuCoreLabel
    }

    private var ramValueLabel: String {
        guard let r = ram else { return "—" }
        let usedGB = r.used / 1_073_741_824
        let totalGB = r.total / 1_073_741_824
        if totalGB >= 1 {
            return String(format: "%.1f / %.0f GB", usedGB, totalGB)
        }
        return Format.percent(r.usage)
    }

    private var ramFooter: String {
        guard let r = ram else { return "—" }
        return L10n.t("monitor.kpi.used_pct", r.usage * 100)
    }

    private var diskValueLabel: String {
        guard let d = systemDisk else { return "—" }
        let usedGB = d.used / 1_000_000_000
        if usedGB >= 1000 { return String(format: "%.1f TB", usedGB / 1000) }
        return String(format: "%.0f GB", usedGB)
    }

    private var diskFooter: String {
        guard let d = systemDisk else { return "—" }
        let totalGB = d.total / 1_000_000_000
        let totalStr: String
        if totalGB >= 1000 { totalStr = L10n.t("monitor.kpi.total_tb", totalGB / 1000) }
        else { totalStr = L10n.t("monitor.kpi.total_gb", totalGB) }
        let extra = max(0, s.disks.count - 1)
        if extra > 0 { return L10n.t("monitor.disk.extra_vols", d.localizedKindLabel, totalStr, extra) }
        return "\(d.localizedKindLabel) · \(totalStr)"
    }

    // MARK: 综合占用

    private var compositeChartCard: some View {
        MDCard(fillHeight: true) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.t("monitor.composite"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(MDTheme.secondary)
                            .textCase(.uppercase)
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(compositeUsage.map { String(format: "%.0f", $0 * 100) } ?? "—")
                                .font(.system(size: 22, weight: .semibold).monospacedDigit())
                            Text(L10n.t("monitor.composite.unit"))
                                .font(.system(size: 12))
                                .foregroundStyle(MDTheme.secondary)
                        }
                    }
                    Spacer()
                    HStack(spacing: 10) {
                        legendDot(MDTheme.chart1, "CPU")
                        legendDot(MDTheme.chart2, L10n.t("diag.kpi.memory"))
                        legendDot(MDTheme.chart3, "GPU")
                    }
                }

                TripleLineChart(
                    cpu: s.dashCPUSeries,
                    ram: s.dashRAMSeries,
                    gpu: s.dashGPUSeries
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .frame(minHeight: 180)

                HStack {
                    Text("-60s").font(.system(size: 10)).foregroundStyle(MDTheme.tertiary)
                    Spacer()
                    Text(L10n.t("monitor.chart.now")).font(.system(size: 10)).foregroundStyle(MDTheme.tertiary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: 本机硬件

    private var hostSummaryCard: some View {
        MDCard(fillHeight: true) {
            VStack(alignment: .leading, spacing: 0) {
                Text(L10n.t("monitor.host.title"))
                    .font(.system(size: 15, weight: .semibold))
                    .padding(.bottom, 8)

                // 只显示：MacBook Pro · 14 英寸 / M1 Pro（不显示 MacBookPro18,1）
                hostRow(L10n.t("monitor.host.model"), s.host.modelName)
                hostRow(L10n.t("monitor.host.chip"), s.host.chip)
                hostRow(L10n.t("monitor.host.cpu_cores"), s.host.cpuCoreLabel)
                hostRow(L10n.t("monitor.host.gpu"), s.host.gpuCoreLabel)
                hostRow(L10n.t("monitor.host.memory"), s.host.memoryLabel)
                hostRow(L10n.t("monitor.host.storage"), s.host.storageLabel)
                hostRow(L10n.t("monitor.host.macos"), s.host.macos)
                hostRow(L10n.t("monitor.host.uptime"), Format.uptime(seconds: s.host.uptimeSeconds), last: true)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func hostRow(_ k: String, _ v: String, last: Bool = false) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(k)
                    .font(.system(size: 13))
                    .foregroundStyle(MDTheme.secondary)
                    .frame(width: 72, alignment: .leading)
                Spacer(minLength: 8)
                Text(v)
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(MDTheme.label)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(2)
            }
            .padding(.vertical, 7)
            if !last {
                MDRowSeparator(leading: 0)
            }
        }
    }

    private func legendDot(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.system(size: 11)).foregroundStyle(MDTheme.secondary)
        }
    }

    // MARK: IP 摘要

    private var ipExitSummaryCard: some View {
        MDCard {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(L10n.t("monitor.ip.title"))
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Text(windowDays <= 0 ? L10n.t("monitor.ip.all_self") : L10n.t("monitor.ip.window_self", windowDays))
                        .font(.system(size: 12))
                        .foregroundStyle(MDTheme.tertiary)
                }
                .padding(.bottom, 8)

                TimelineView(.periodic(from: .now, by: 30)) { timeline in
                    summaryRow(L10n.t("monitor.ip.current"), currentIPLine(at: timeline.date))
                }
                MDRowSeparator(leading: 0)
                summaryRow(
                    windowDays <= 0 ? L10n.t("monitor.ip.retained") : L10n.t("monitor.ip.window", windowDays),
                    jitterCountLine
                )
                MDRowSeparator(leading: 0)
                summaryRow(L10n.t("monitor.ip.last"), lastChangeLine)

                HStack {
                    Spacer(minLength: 8)
                    Button(L10n.t("monitor.ip.open_network")) {
                        onOpenNetwork()
                    }
                    .buttonStyle(.bordered)
                    .tint(nil)
                    .controlSize(.small)
                }
                .padding(.top, 12)
            }
        }
    }

    private func currentIPLine(at now: Date) -> String {
        guard let ip = ov.details.publicIP else { return L10n.t("monitor.ip.probing") }
        let stable = Format.stableDuration(since: ov.publicIPConfirmedSince, now: now)
        if let place = ov.publicIPPlaceLabel {
            return L10n.t("monitor.ip.stable_line", ip, place, stable)
        }
        return L10n.t("monitor.ip.stable_line_no_place", ip, stable)
    }

    private var jitterCountLine: String {
        let n = windowed.filter { $0.from != nil }.count
        if n == 0 {
            return windowDays <= 0 ? L10n.t("monitor.ip.no_jitter") : L10n.t("monitor.ip.no_jitter_window")
        }
        if let last = windowed.first {
            return L10n.t("monitor.ip.jitter_n_last", n, Format.dayTime(last.date))
        }
        return L10n.t("monitor.ip.jitter_n", n)
    }

    private var lastChangeLine: String {
        guard let e = windowed.first(where: { $0.from != nil }) ?? windowed.first else {
            return windowDays <= 0 ? "—" : L10n.t("monitor.ip.no_change_window")
        }
        if let from = e.from, let to = e.to {
            var s = "\(from) → \(to)"
            if let p = e.placeLabel { s += " · \(p)" }
            return s
        }
        if let to = e.to {
            var s = to
            if let note = e.note { s += " · \(note)" }
            if let p = e.placeLabel { s += " · \(p)" }
            return s
        }
        return e.note ?? "—"
    }

    private func summaryRow(_ k: String, _ v: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(k)
                .font(.system(size: 13))
                .foregroundStyle(MDTheme.secondary)
                .frame(width: 72, alignment: .leading)
            Text(v)
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(MDTheme.label)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .multilineTextAlignment(.trailing)
                .lineLimit(3)
                .textSelection(.enabled)
        }
        .padding(.vertical, 8)
    }

    private func kpiMeterTint(_ usage: Double?, warnAt: Double = 0.78, highAt: Double = 0.92) -> Color {
        guard let usage, usage.isFinite else { return MDTheme.meterSubtle }
        if usage >= highAt { return MDTheme.danger }
        if usage >= warnAt { return MDTheme.warning }
        return MDTheme.success
    }

    private func dashKPI(_ title: String, _ value: String, _ progress: Double?, _ tint: Color, footer: String, tab: MonitorTab) -> some View {
        let isHovered = hoveredKPI == tab
        return Button {
            onSelectTab(tab)
        } label: {
            MDCard(padding: 14, fillHeight: true) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(title)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(MDTheme.secondary)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(isHovered ? MDTheme.label : MDTheme.tertiary)
                    }
                    Text(value)
                        .font(.system(size: 18, weight: .semibold).monospacedDigit())
                        .foregroundStyle(MDTheme.label)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    if let progress {
                        MDProgressBar(progress: progress, tint: tint)
                    } else {
                        MDProgressBar(progress: 0, tint: MDTheme.tertiary)
                            .opacity(0.35)
                    }
                    Text(footer)
                        .font(.system(size: 10))
                        .foregroundStyle(MDTheme.tertiary)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .overlay {
                if isHovered {
                    RoundedRectangle(cornerRadius: MDTheme.radiusCard, style: .continuous)
                        .strokeBorder(MDTheme.border, lineWidth: 1)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: MDTheme.radiusCard, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredKPI = hovering ? tab : (hoveredKPI == tab ? nil : hoveredKPI)
        }
        .help(L10n.t("menupanel.open_detail", title))
        .accessibilityElement(children: .combine)
        .accessibilityHint(L10n.t("menupanel.open_detail", title))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct MonitorCPUPane: View {
    @EnvironmentObject private var monitor: MonitorService
    @ObservedObject private var nav = AppNavigator.shared
    @State private var coreGridColumns = 4
    private var cpu: CPULoad? { monitor.snapshot.cpuIsFresh() ? monitor.snapshot.cpu : nil }

    private var cpuFamilies: [ProcessFamilySummary] {
        guard monitor.snapshot.processFamiliesAreFresh() else { return [] }
        return monitor.snapshot.processFamilies
            .filter { $0.cpuUsage >= 0.5 }
            .sorted {
                if $0.cpuUsage != $1.cpuUsage { return $0.cpuUsage > $1.cpuUsage }
                return $0.footprintBytes > $1.footprintBytes
            }
            .prefix(10)
            .map { $0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            MonitorRunawayProcessesCard()

            MDEqualSplit {
                MDCard(fillHeight: true) {
                    VStack(alignment: .leading, spacing: 12) {
                        MDSectionTitle(title: L10n.t("monitor.cpu.overall"))
                        HStack(spacing: 14) {
                            MDRing(progress: cpu?.totalUsage ?? 0, size: 104, tint: MDTheme.chart1, center: Format.percent(cpu?.totalUsage), caption: L10n.t("monitor.cpu.usage"))
                            VStack(alignment: .leading, spacing: 8) {
                                row(L10n.t("monitor.cpu.system"), Format.percent(cpu?.systemLoad))
                                row(L10n.t("monitor.cpu.user"), Format.percent(cpu?.userLoad))
                                row(L10n.t("monitor.cpu.idle"), Format.percent(cpu?.idleLoad))
                            }
                        }
                        if monitor.snapshot.dashCPUSeries.count > 1 {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(L10n.t("monitor.cpu.trend"))
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(MDTheme.secondary)
                                SingleLineChart(values: monitor.snapshot.dashCPUSeries, color: MDTheme.chart1, height: 68)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            } right: {
                MDCard(fillHeight: true) {
                    VStack(alignment: .leading, spacing: 8) {
                        MDSectionTitle(title: L10n.t("monitor.cpu.per_core"))
                        if let cores = cpu?.usagePerCore, !cores.isEmpty {
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: coreGridColumns), spacing: 8) {
                                ForEach(Array(cores.enumerated()), id: \.offset) { idx, v in
                                    VStack(spacing: 4) {
                                        Text("C\(idx)").font(.system(size: 10)).foregroundStyle(MDTheme.tertiary)
                                        Text(String(format: "%.0f%%", v * 100)).font(.system(size: 12, weight: .semibold).monospacedDigit())
                                        MDProgressBar(progress: v, tint: MDTheme.chart1, height: 3)
                                    }
                                    .padding(8)
                                    .background(MDTheme.surfaceInset, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                            }
                            .background {
                                GeometryReader { geometry in
                                    Color.clear
                                        .onAppear { updateCoreGrid(width: geometry.size.width) }
                                        .onChange(of: geometry.size.width) { _, width in
                                            updateCoreGrid(width: width)
                                        }
                                }
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            if !cpuFamilies.isEmpty {
                MDCard {
                    VStack(alignment: .leading, spacing: 8) {
                        MDSectionTitle(title: L10n.t("monitor.cpu.families"), meta: L10n.t("monitor.cpu.families_meta"))
                        MDExpandableFamilyList(
                            items: cpuFamilies.map { fam in
                                ExpandableFamilyRowItem(
                                    id: fam.id,
                                    name: MonitorProcessActionRunner.familyDisplayName(for: fam),
                                    detail: MonitorProcessActionRunner.familyDetailText(for: fam),
                                    value: String(format: "%.1f%%", fam.cpuUsage),
                                    oldestElapsedSeconds: fam.oldestElapsedSeconds(),
                                    rootPID: fam.rootPID,
                                    customAction: MonitorProcessActionRunner.familyCustomAction(for: fam),
                                    totalProcessCount: fam.processCount,
                                    members: fam.members,
                                    highlight: (fam.rootPID != nil && nav.monitorFocusPID == fam.rootPID) || nav.monitorFocusName == fam.name
                                )
                            },
                            primaryMetric: .cpu
                        )
                    }
                }
            }
            MDCard {
                VStack(alignment: .leading, spacing: 8) {
                    MDSectionTitle(title: L10n.t("monitor.top_cpu"), meta: L10n.t("monitor.cpu.top_scope"))
                    MDTopProcessList(
                        processes: Array(monitor.snapshot.topCPU.prefix(10)),
                        name: { $0.name },
                        detail: { "PID \($0.pid)" },
                        value: { String(format: "%.1f%%", $0.usage) },
                        pid: { $0.pid },
                        ageSeconds: { $0.identity.flatMap { $0.startSeconds > 0 ? $0.elapsedSeconds() : nil } },
                        highlight: { nav.monitorFocusPID == $0.pid }
                    )
                }
            }
        }
    }

    private func updateCoreGrid(width: CGFloat) {
        // Four 50-point cells plus three 8-point gaps need at least 224 points.
        let columns = width >= 224 ? 4 : 2
        if coreGridColumns != columns { coreGridColumns = columns }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).font(.system(size: 12)).foregroundStyle(MDTheme.secondary)
            Spacer()
            Text(v).font(.system(size: 12, weight: .semibold).monospacedDigit())
        }
    }
}

struct MonitorRAMPane: View {
    @EnvironmentObject private var monitor: MonitorService
    @ObservedObject private var nav = AppNavigator.shared
    private var ram: RAMUsage? { monitor.snapshot.ramIsFresh() ? monitor.snapshot.ram : nil }

    private var pressureTone: Color {
        guard monitor.snapshot.ramIsFresh(), let p = ram?.pressure.value else { return MDTheme.secondary }
        switch p {
        case .normal: return MDTheme.success
        case .warning: return MDTheme.warning
        case .critical: return MDTheme.danger
        case .unknown: return MDTheme.secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            MDEqualSplit {
                MDCard(fillHeight: true) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            MDSectionTitle(title: L10n.t("monitor.ram.title"))
                            let pressureValue = monitor.snapshot.ramIsFresh() ? (ram?.pressure.value ?? .unknown) : .unknown
                            HStack(spacing: 5) {
                                MDStatusDot(color: pressureTone, size: 6)
                                Text(L10n.t("memory.pressure.\(pressureValue.rawValue)"))
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(
                                        pressureValue == .warning || pressureValue == .critical
                                            ? pressureTone
                                            : MDTheme.secondary
                                    )
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(MDTheme.surfaceInset, in: Capsule())
                        }
                        HStack(spacing: 14) {
                            MDRing(progress: ram?.usage ?? 0, size: 108, tint: MDTheme.chart2, center: Format.percent(ram?.usage), caption: L10n.t("monitor.ram.used"))
                            VStack(alignment: .leading, spacing: 7) {
                                row(L10n.t("monitor.ram.used"), Format.memoryBytes(ram?.used))
                                row(L10n.t("monitor.ram.total"), Format.memoryBytes(ram?.total))
                                row(L10n.t("workbench.memory_app"), Format.memoryBytes(ram?.app))
                                row(L10n.t("workbench.memory_wired"), Format.memoryBytes(ram?.wired))
                                row(L10n.t("workbench.memory_compressed"), Format.memoryBytes(ram?.compressed))
                                row(L10n.t("workbench.memory_swap"), monitor.snapshot.ramIsFresh() && ram?.swap.isAvailable == true
                                    ? Format.memoryBytes(ram?.swap.used) : "—")
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            } right: {
                MDCard(fillHeight: true) {
                    VStack(alignment: .leading, spacing: 10) {
                        MDSectionTitle(title: L10n.t("monitor.ram.trend"))
                        if monitor.snapshot.dashRAMSeries.count > 1 {
                            SingleLineChart(values: monitor.snapshot.dashRAMSeries, color: MDTheme.chart2, height: 126)
                        } else {
                            SingleLineChart(values: [], color: MDTheme.chart2, height: 126)
                        }
                        HStack {
                            Text("-60s").font(.system(size: 10)).foregroundStyle(MDTheme.tertiary)
                            Spacer()
                            Text(L10n.t("monitor.chart.now")).font(.system(size: 10)).foregroundStyle(MDTheme.tertiary)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            if monitor.snapshot.processFamiliesAreFresh() {
                MDCard {
                    VStack(alignment: .leading, spacing: 8) {
                        MDSectionTitle(title: L10n.t("monitor.ram.families"))
                        MDExpandableFamilyList(
                            items: Array(monitor.snapshot.processFamilies.prefix(10)).map { fam in
                                ExpandableFamilyRowItem(
                                    id: fam.id,
                                    name: MonitorProcessActionRunner.familyDisplayName(for: fam),
                                    detail: MonitorProcessActionRunner.familyDetailText(for: fam),
                                    value: Format.memoryBytes(fam.footprintBytes),
                                    oldestElapsedSeconds: fam.oldestElapsedSeconds(),
                                    rootPID: fam.rootPID,
                                    customAction: MonitorProcessActionRunner.familyCustomAction(for: fam),
                                    totalProcessCount: fam.processCount,
                                    members: fam.members,
                                    highlight: (fam.rootPID != nil && nav.monitorFocusPID == fam.rootPID) || nav.monitorFocusName == fam.name
                                )
                            },
                            primaryMetric: .ram
                        )
                    }
                }
            }
            MDCard {
                VStack(alignment: .leading, spacing: 8) {
                    MDSectionTitle(title: L10n.t("monitor.ram.top"))
                    MDTopProcessList(
                        processes: Array(monitor.snapshot.topRAM.prefix(10)),
                        name: { $0.name },
                        detail: { "PID \($0.pid)" },
                        value: { Format.memoryBytes($0.usage) },
                        pid: { $0.pid },
                        ageSeconds: { $0.identity.flatMap { $0.startSeconds > 0 ? $0.elapsedSeconds() : nil } },
                        highlight: { nav.monitorFocusPID == $0.pid }
                    )
                }
            }
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).font(.system(size: 12)).foregroundStyle(MDTheme.secondary)
            Spacer()
            Text(v).font(.system(size: 12, weight: .semibold).monospacedDigit())
        }
    }
}

struct MonitorDiskPane: View {
    @EnvironmentObject private var monitor: MonitorService

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            MonitorDiskActivityCard()
            if !monitor.snapshot.disks.isEmpty {
                Text(L10n.t("monitor.disk.note_dmg"))
                    .font(.system(size: 11))
                    .foregroundStyle(MDTheme.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(monitor.snapshot.disks) { d in
                MDCard {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Image(systemName: d.kind.isVirtual ? "opticaldisc" : "internaldrive")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(d.kind.isVirtual ? MDTheme.tertiary : MDTheme.secondary)
                            Text(d.name).font(.system(size: 15, weight: .semibold))
                            MDTag(text: d.localizedKindLabel, tone: .neutral)
                            if d.removable {
                                Text(L10n.t("monitor.disk.ejectable"))
                                    .font(.system(size: 10))
                                    .foregroundStyle(MDTheme.tertiary)
                            }
                            Spacer()
                            Text(Format.percent(d.usage))
                                .font(.system(size: 15, weight: .semibold).monospacedDigit())
                                .foregroundStyle(d.usage > 0.85 && !d.kind.isVirtual ? MDTheme.warning : MDTheme.label)
                        }
                        MDProgressBar(
                            progress: d.usage,
                            tint: d.kind.isVirtual
                                ? MDTheme.meterSubtle
                                : (d.usage > 0.92 ? MDTheme.danger : (d.usage > 0.85 ? MDTheme.warning : MDTheme.success))
                        )
                        row(L10n.t("monitor.disk.type"), diskTypeLine(d))
                        row(L10n.t("monitor.disk.path"), d.path)
                        row(L10n.t("monitor.disk.used_total"), "\(Format.bytes(d.used)) / \(Format.bytes(d.total))")
                        row(L10n.t("monitor.disk.free"), Format.bytes(d.free))
                        if !d.bsdName.isEmpty {
                            row(L10n.t("monitor.disk.device"), d.bsdName)
                        }
                    }
                }
                .contextMenu {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: d.path)])
                    } label: {
                        Label(L10n.t("diskmap.reveal"), systemImage: "folder")
                    }
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(d.path, forType: .string)
                    } label: {
                        Label(L10n.t("common.copy_path"), systemImage: "doc.on.doc")
                    }
                }
            }
            if monitor.snapshot.disks.isEmpty {
                MDCard { Text(L10n.t("monitor.disk.empty")).foregroundStyle(MDTheme.secondary).padding(.vertical, 20) }
            }
        }
    }

    private func diskTypeLine(_ d: DiskVolume) -> String {
        var parts = [d.localizedKindLabel]
        if !d.protocolName.isEmpty { parts.append(d.protocolName) }
        if d.path == "/" { parts.append(L10n.t("monitor.disk.boot")) }
        return parts.joined(separator: " · ")
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).font(.system(size: 12)).foregroundStyle(MDTheme.secondary)
            Spacer()
            Text(v).font(.system(size: 12).monospacedDigit())
                .lineLimit(2)
                .multilineTextAlignment(.trailing)
        }
    }
}

struct MonitorGPUPane: View {
    @EnvironmentObject private var monitor: MonitorService
    @ObservedObject private var nav = AppNavigator.shared

    private var primaryGPU: GPUInfo? {
        monitor.snapshot.gpusAreFresh() ? monitor.snapshot.gpus.first : nil
    }

    private var gpuTemperatureCelsius: Double? {
        guard monitor.snapshot.sensorsAreFresh() else { return nil }
        return monitor.snapshot.sensors
            .filter { $0.group == "GPU" && ($0.unit.contains("°") || $0.unit == "C") && $0.value.isFinite }
            .map(\.value)
            .max()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            MonitorRunawayProcessesCard()

            if monitor.snapshot.gpus.isEmpty {
                MDCard { Text(L10n.t("monitor.gpu.empty")).foregroundStyle(MDTheme.secondary).padding(.vertical, 20) }
            } else {
                MDEqualSplit {
                    MDCard(fillHeight: true) {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                MDSectionTitle(title: primaryGPU?.model ?? monitor.snapshot.gpus.first?.model ?? "GPU")
                                if let temp = gpuTemperatureCelsius {
                                    let tone: Color = temp >= 90 ? MDTheme.danger : (temp >= 75 ? MDTheme.warning : MDTheme.secondary)
                                    Text(String(format: "%.0f°C", temp))
                                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                        .foregroundStyle(tone)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(tone.opacity(0.12), in: Capsule())
                                }
                            }
                            HStack(spacing: 16) {
                                MDRing(
                                    progress: primaryGPU?.utilization ?? 0,
                                    size: 108,
                                    tint: MDTheme.chart3,
                                    center: primaryGPU?.utilization.map { Format.percent($0) } ?? "—",
                                    caption: L10n.t("monitor.gpu.util")
                                )
                                VStack(alignment: .leading, spacing: 7) {
                                    row(L10n.t("monitor.gpu.vendor"), primaryGPU?.vendor ?? "—")
                                    if let cores = primaryGPU?.cores, cores > 0 {
                                        row(L10n.t("monitor.gpu.cores"), L10n.t("monitor.gpu.cores_value", cores))
                                    }
                                    if let renderer = primaryGPU?.rendererUtilization {
                                        row(L10n.t("monitor.gpu.renderer"), Format.percent(renderer))
                                    }
                                    if let tiler = primaryGPU?.tilerUtilization {
                                        row(L10n.t("monitor.gpu.tiler"), Format.percent(tiler))
                                    }
                                    if let inUse = primaryGPU?.memoryInUseBytes {
                                        row(L10n.t("monitor.gpu.mem_in_use"), Format.memoryBytes(inUse))
                                    }
                                    if let alloc = primaryGPU?.memoryAllocatedBytes {
                                        row(L10n.t("monitor.gpu.mem_allocated"), Format.memoryBytes(alloc))
                                    }
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                } right: {
                    MDCard(fillHeight: true) {
                        VStack(alignment: .leading, spacing: 10) {
                            MDSectionTitle(title: L10n.t("monitor.gpu.trend"))
                            SingleLineChart(values: monitor.snapshot.dashGPUSeries, color: MDTheme.chart3, height: 126)
                            HStack {
                                Text("-60s").font(.system(size: 10)).foregroundStyle(MDTheme.tertiary)
                                Spacer()
                                Text(L10n.t("monitor.chart.now")).font(.system(size: 10)).foregroundStyle(MDTheme.tertiary)
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }

                if monitor.snapshot.gpus.count > 1 {
                    ForEach(monitor.snapshot.gpus.dropFirst()) { g in
                        MDCard {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(g.model).font(.system(size: 15, weight: .semibold))
                                row(L10n.t("monitor.gpu.vendor"), g.vendor ?? "—")
                                row(L10n.t("monitor.gpu.util"), g.utilization.map { Format.percent($0) } ?? "—")
                                if let cores = g.cores, cores > 0 {
                                    row(L10n.t("monitor.gpu.cores"), L10n.t("monitor.gpu.cores_value", cores))
                                }
                                if let inUse = g.memoryInUseBytes {
                                    row(L10n.t("monitor.gpu.mem_in_use"), Format.memoryBytes(inUse))
                                }
                            }
                        }
                    }
                }

                if monitor.snapshot.topGPUIsFresh(), !monitor.snapshot.gpuFamilies.isEmpty {
                    MDCard {
                        VStack(alignment: .leading, spacing: 8) {
                            MDSectionTitle(title: L10n.t("monitor.gpu.families"))
                            MDExpandableFamilyList(
                                items: gpuExpandableFamilyItems,
                                primaryMetric: .gpu
                            )
                        }
                    }
                }

                MDCard {
                    VStack(alignment: .leading, spacing: 8) {
                        MDSectionTitle(title: L10n.t("monitor.gpu.top_processes"), meta: L10n.t("monitor.gpu.top_meta"))
                        if !monitor.snapshot.topGPUIsFresh() {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text(L10n.t("monitor.gpu.sampling_processes"))
                                    .font(.system(size: 12))
                                    .foregroundStyle(MDTheme.secondary)
                            }
                            .padding(.vertical, 8)
                        } else if monitor.snapshot.topGPU.isEmpty {
                            Text(L10n.t("monitor.gpu.no_processes"))
                                .font(.system(size: 12))
                                .foregroundStyle(MDTheme.secondary)
                                .padding(.vertical, 8)
                        } else {
                            MDTopProcessList(
                                processes: Array(monitor.snapshot.topGPU.prefix(10)),
                                name: { $0.name },
                                detail: { L10n.t("monitor.gpu.proc_detail", $0.pid, Format.gpuDuration($0.accumulatedSeconds)) },
                                value: { String(format: "%.1f%%", $0.usage) },
                                pid: { $0.pid },
                                ageSeconds: { $0.identity.flatMap { $0.startSeconds > 0 ? $0.elapsedSeconds() : nil } },
                                highlight: { nav.monitorFocusPID == $0.pid }
                            )
                        }
                    }
                }
            }
        }
    }

    private var gpuExpandableFamilyItems: [ExpandableFamilyRowItem] {
        let families = monitor.snapshot.processFamiliesAreFresh() ? monitor.snapshot.processFamilies : []
        return Array(monitor.snapshot.gpuFamilies.prefix(10)).map { gpuFam in
            let matched = families.first { fam in
                if let ap = gpuFam.appPath, !ap.isEmpty, fam.appPath == ap { return true }
                if fam.id == gpuFam.id { return true }
                if let rpid = gpuFam.rootPID, fam.rootPID == rpid { return true }
                return false
            }
            let totalCount = max(gpuFam.processCount, matched?.processCount ?? gpuFam.processCount)
            let oldestElapsed = matched?.oldestElapsedSeconds() ?? gpuFam.oldestElapsedSeconds()
            let detail: String
            if let oldestElapsed {
                detail = L10n.t(
                    "monitor.gpu.family_detail_age",
                    totalCount,
                    Format.processAge(seconds: oldestElapsed),
                    Format.gpuDuration(gpuFam.accumulatedSeconds)
                )
            } else {
                detail = L10n.t("monitor.gpu.family_detail", totalCount, Format.gpuDuration(gpuFam.accumulatedSeconds))
            }
            let fallbackMembers: [ProcessFamilyMember] = {
                guard matched == nil else { return [] }
                return monitor.snapshot.topGPU
                    .filter { proc in
                        if let ap = gpuFam.appPath, !ap.isEmpty, proc.appPath == ap { return true }
                        return proc.ownerName == gpuFam.name
                    }
                    .map { proc in
                        let role: ProcessSubprocessRole = proc.isSystemService ? .systemService : .gpuHelper
                        return ProcessFamilyMember(
                            pid: proc.pid,
                            name: proc.name,
                            role: role,
                            gpuUsage: proc.usage,
                            cumulativeGPUSeconds: proc.accumulatedSeconds,
                            startSeconds: proc.identity?.startSeconds ?? 0,
                            startMicroseconds: proc.identity?.startMicroseconds ?? 0,
                            isMainProcess: proc.pid == gpuFam.rootPID,
                            identity: proc.identity,
                            directAction: nil
                        )
                    }
            }()
            let resolvedMembers = matched?.members ?? fallbackMembers
            return ExpandableFamilyRowItem(
                id: gpuFam.id,
                name: gpuFam.name,
                detail: detail,
                value: String(format: "%.1f%%", gpuFam.usage),
                oldestElapsedSeconds: oldestElapsed,
                rootPID: gpuFam.rootPID,
                customAction: matched.flatMap { MonitorProcessActionRunner.familyCustomAction(for: $0) },
                totalProcessCount: totalCount,
                members: resolvedMembers,
                highlight: (gpuFam.rootPID != nil && nav.monitorFocusPID == gpuFam.rootPID) || nav.monitorFocusName == gpuFam.name
            )
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).font(.system(size: 12)).foregroundStyle(MDTheme.secondary)
            Spacer()
            Text(v).font(.system(size: 12, weight: .semibold).monospacedDigit())
        }
    }
}

struct MonitorSensorsPane: View {
    @EnvironmentObject private var monitor: MonitorService

    private var tempSensors: [SensorReading] {
        monitor.snapshot.sensors.filter { $0.unit.contains("°") || $0.unit == "C" }
    }

    private var fanSensors: [SensorReading] {
        monitor.snapshot.sensors.filter { $0.unit.lowercased() == "rpm" }
    }

    private var otherSensors: [SensorReading] {
        monitor.snapshot.sensors.filter { s in
            !s.unit.contains("°") && s.unit != "C" && s.unit.lowercased() != "rpm"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if monitor.snapshot.sensors.isEmpty {
                MDCard {
                    VStack(alignment: .leading, spacing: 8) {
                        Image(systemName: "thermometer.medium").font(.system(size: 28)).foregroundStyle(MDTheme.secondary)
                        if monitor.snapshot.sensorsAvailable {
                            Text(L10n.t("monitor.sensors.empty_title")).font(.system(size: 15, weight: .semibold))
                            Text(L10n.t("monitor.sensors.empty_body"))
                                .font(.system(size: 13)).foregroundStyle(MDTheme.secondary)
                        } else {
                            Text(L10n.t("monitor.sensors.no_smc_title")).font(.system(size: 15, weight: .semibold))
                            Text(L10n.t("monitor.sensors.no_smc_body"))
                                .font(.system(size: 13)).foregroundStyle(MDTheme.secondary)
                        }
                    }
                    .padding(.vertical, 12)
                }
            } else {
                if !fanSensors.isEmpty {
                    sensorGroupCard(title: L10n.t("monitor.sensors.fan_title"), sensors: fanSensors, isTemperature: false)
                }
                if !tempSensors.isEmpty {
                    sensorGroupCard(title: L10n.t("monitor.sensors.temp_group"), sensors: tempSensors, isTemperature: true)
                }
                if !otherSensors.isEmpty {
                    sensorGroupCard(title: L10n.t("monitor.sensors.other_title"), sensors: otherSensors, isTemperature: false)
                }
            }
        }
    }

    private func sensorGroupCard(title: String, sensors: [SensorReading], isTemperature: Bool) -> some View {
        MDCard {
            VStack(alignment: .leading, spacing: 8) {
                MDSectionTitle(title: title, meta: L10n.t("monitor.sensors.count", sensors.count))
                ForEach(sensors) { s in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(s.name).font(.system(size: 13, weight: .medium))
                            Text("\(s.group) · \(s.key)")
                                .font(.system(size: 11))
                                .foregroundStyle(MDTheme.tertiary)
                        }
                        Spacer()
                        Text(String(format: isTemperature ? "%.1f %@" : "%.0f %@", s.value, s.unit))
                            .font(.system(size: 13, weight: .semibold).monospacedDigit())
                            .foregroundStyle(isTemperature ? temperatureTint(s.value) : MDTheme.label)
                    }
                    .padding(.vertical, 3)
                    .padding(.horizontal, 4)
                    .mdRowHover(cornerRadius: 6)
                    if s.id != sensors.last?.id {
                        MDRowSeparator(leading: 0)
                    }
                }
            }
        }
    }

    private func temperatureTint(_ celsius: Double) -> Color {
        if celsius >= 90 { return MDTheme.danger }
        if celsius >= 75 { return MDTheme.warning }
        return MDTheme.label
    }
}

// MARK: - Runaway idle-burn / GPU-pinned process card (Dashboard, CPU & GPU panes)

private struct RunawayRendererGroup: Identifiable {
    let id: String
    let appName: String
    let items: [RunawayProcessFinding]
    var totalCPU: Double { items.reduce(0) { $0 + $1.cpuUsage } }
}

private struct MonitorRunawayProcessesCard: View {
    @EnvironmentObject private var monitor: MonitorService
    @State private var statusMessage: String?
    @State private var statusIsWarning = false
    @State private var isActing = false
    @State private var stubbornProcessIDs: Set<String> = []
    @State private var clearBannerTask: Task<Void, Never>?

    private var runaways: [RunawayProcessFinding] {
        guard monitor.snapshot.runawayProcessesAreFresh() else { return [] }
        return monitor.snapshot.runawayProcesses
    }

    private var subtitleKey: String {
        let hasGPU = runaways.contains { $0.role == .gpuHelper && $0.gpuUsage >= 50 }
        let hasCPU = runaways.contains { !($0.role == .gpuHelper && $0.gpuUsage >= 50) }
        if hasGPU && hasCPU { return "monitor.runaway.subtitle_mixed" }
        if hasGPU { return "monitor.runaway.subtitle_gpu" }
        return "monitor.runaway.subtitle"
    }

    private var rendererGroups: [RunawayRendererGroup] {
        let renderers = runaways.filter { $0.remediation == .terminateRendererSubprocess }
        let grouped = Dictionary(grouping: renderers) { $0.identity.appPath ?? $0.appName }
        return grouped.keys.sorted().compactMap { key in
            guard let items = grouped[key], !items.isEmpty else { return nil }
            let sorted = items.sorted {
                if $0.cumulativeCPUSeconds != $1.cumulativeCPUSeconds { return $0.cumulativeCPUSeconds > $1.cumulativeCPUSeconds }
                return $0.identity.pid < $1.identity.pid
            }
            return RunawayRendererGroup(id: key, appName: sorted[0].appName, items: sorted)
        }
        .sorted { $0.totalCPU > $1.totalCPU }
    }

    private var otherRunaways: [RunawayProcessFinding] {
        runaways.filter { $0.remediation != .terminateRendererSubprocess }
    }

    var body: some View {
        if !runaways.isEmpty || statusMessage != nil {
            MDCard {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center, spacing: 8) {
                        let isAllClear = runaways.isEmpty && !statusIsWarning
                        Image(systemName: isAllClear ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(isAllClear ? MDTheme.success : MDTheme.warning)
                        Text(L10n.t("monitor.runaway.title"))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(MDTheme.label)
                        if !runaways.isEmpty {
                            MDTag(text: L10n.t(subtitleKey), tone: .neutral)
                        }
                        Spacer(minLength: 8)
                        if isActing {
                            ProgressView().controlSize(.small)
                        } else if statusMessage != nil {
                            Button {
                                clearBannerTask?.cancel()
                                statusMessage = nil
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(MDTheme.tertiary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(L10n.t("common.clear"))
                        }
                    }

                    if let msg = statusMessage, !msg.isEmpty {
                        Text(msg)
                            .font(.system(size: 12))
                            .foregroundStyle(statusIsWarning ? MDTheme.warning : MDTheme.success)
                    }

                    if !rendererGroups.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(rendererGroups) { group in
                                rendererGroupView(group)
                            }
                        }
                    }

                    if !otherRunaways.isEmpty {
                        if !rendererGroups.isEmpty {
                            MDRowSeparator(leading: 0)
                        }
                        VStack(spacing: 0) {
                            ForEach(Array(otherRunaways.enumerated()), id: \.element.id) { idx, item in
                                singleRunawayRow(item)
                                if idx < otherRunaways.count - 1 {
                                    MDRowSeparator(leading: 0)
                                }
                            }
                        }
                    }
                }
            }
            .accessibilityIdentifier("monitor.runawayCard")
            .onDisappear {
                clearBannerTask?.cancel()
            }
        }
    }

    private func rendererGroupView(_ group: RunawayRendererGroup) -> some View {
        let allStubborn = !group.items.isEmpty && group.items.allSatisfy { stubbornProcessIDs.contains($0.id) }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(group.appName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(MDTheme.label)
                MDTag(text: L10n.t("monitor.runaway.renderer_group_count", group.items.count), tone: .neutral)
                Text(String(format: "%.0f%% CPU", group.totalCPU))
                    .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(MDTheme.label)
                Spacer(minLength: 8)
                if allStubborn {
                    Button(L10n.t("monitor.runaway.force_group", group.items.count)) {
                        terminateRenderers(group.items, appName: group.appName, forceKill: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MDTheme.danger)
                    .controlSize(.small)
                    .disabled(isActing)
                } else {
                    Button(L10n.t("monitor.runaway.clean_group", group.items.count)) {
                        terminateRenderers(group.items, appName: group.appName, forceKill: false)
                    }
                    .buttonStyle(.bordered)
                    .tint(nil)
                    .controlSize(.small)
                    .disabled(isActing)
                }
            }

            VStack(spacing: 0) {
                ForEach(Array(group.items.enumerated()), id: \.element.id) { idx, item in
                    rendererSubRow(item)
                    if idx < group.items.count - 1 {
                        MDRowSeparator(leading: 8)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(MDTheme.surfaceInset, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    private func rendererSubRow(_ item: RunawayProcessFinding) -> some View {
        let isStubborn = stubbornProcessIDs.contains(item.id)
        return HStack(spacing: 8) {
            MDTag(text: roleLabel(item.role), tone: .neutral)
            VStack(alignment: .leading, spacing: 1) {
                Text("PID \(item.identity.pid)")
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(MDTheme.label)
                Text(evidenceText(item))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(MDTheme.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            Text(String(format: "%.0f%%", item.cpuUsage))
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(MDTheme.warning)
            Button(isStubborn ? L10n.t("monitor.runaway.force_stop") : L10n.t("monitor.runaway.clean_single")) {
                terminateRenderers([item], appName: item.appName, forceKill: isStubborn)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(isActing)
        }
        .padding(.vertical, 5)
        .contextMenu {
            Button {
                terminateRenderers([item], appName: item.appName, forceKill: false)
            } label: {
                Label(L10n.t("monitor.runaway.clean_single"), systemImage: "xmark.circle")
            }
            Button {
                terminateRenderers([item], appName: item.appName, forceKill: true)
            } label: {
                Label(L10n.t("monitor.runaway.force_stop"), systemImage: "bolt.slash")
            }
            Divider()
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("\(item.appName) (PID \(item.identity.pid))", forType: .string)
            } label: {
                Label(L10n.t("context.copy_pid"), systemImage: "doc.on.doc")
            }
        }
    }

    private func singleRunawayRow(_ item: RunawayProcessFinding) -> some View {
        let isGPUDominant = item.role == .gpuHelper && item.gpuUsage >= 50
        let isStubborn = stubbornProcessIDs.contains(item.id)
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.appName)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(MDTheme.label)
                    MDTag(text: roleLabel(item.role), tone: .neutral)
                    Text("PID \(item.identity.pid)")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(MDTheme.tertiary)
                }
                Text(evidenceText(item))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(MDTheme.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if isGPUDominant {
                Text(String(format: "%.0f%% GPU", item.gpuUsage))
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(item.gpuUsage >= 85 ? MDTheme.danger : MDTheme.warning)
            } else {
                Text(String(format: "%.0f%%", item.cpuUsage))
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(MDTheme.warning)
            }
            switch item.remediation {
            case .resetGPUProcess:
                if isStubborn {
                    Button(L10n.t("monitor.runaway.force_stop")) {
                        resetGPUProcess(item, forceKill: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MDTheme.danger)
                    .controlSize(.small)
                    .disabled(isActing)
                } else {
                    Button(L10n.t("monitor.runaway.reset_gpu")) {
                        resetGPUProcess(item, forceKill: false)
                    }
                    .buttonStyle(.bordered)
                    .tint(nil)
                    .controlSize(.small)
                    .disabled(isActing)
                }
            case .terminateBackgroundProcess:
                if isStubborn {
                    Button(L10n.t("monitor.runaway.force_stop")) {
                        terminateBackgroundProcess(item, forceKill: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MDTheme.danger)
                    .controlSize(.small)
                    .disabled(isActing)
                } else {
                    Button(L10n.t("diag.act.terminate_bg_process")) {
                        terminateBackgroundProcess(item, forceKill: false)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isActing)
                }
            case .terminateAutomatedBrowser:
                Button(L10n.t("diag.act.quit_auto_browser")) {
                    AppNavigator.shared.handle(DefierAction(
                        kind: .quitAutomatedBrowser,
                        title: L10n.t("diag.act.quit_auto_browser"),
                        processPID: Int(item.identity.pid),
                        processName: item.appName,
                        processIdentity: item.identity
                    ))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isActing)
            case .quitApplication:
                Button(L10n.t("diag.act.quit_proc")) {
                    AppNavigator.shared.handle(DefierAction(
                        kind: .quitProcess,
                        title: L10n.t("diag.act.quit_proc"),
                        processPID: Int(item.identity.pid),
                        processName: item.appName,
                        processIdentity: item.identity
                    ))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isActing)
            case .inspectOnly, .terminateRendererSubprocess:
                MDTag(text: L10n.t("monitor.runaway.readonly"), tone: .neutral)
            }
        }
        .padding(.vertical, 6)
        .contextMenu {
            if item.remediation == .resetGPUProcess {
                Button {
                    resetGPUProcess(item, forceKill: false)
                } label: {
                    Label(L10n.t("monitor.runaway.reset_gpu"), systemImage: "arrow.clockwise.circle")
                }
                Button {
                    resetGPUProcess(item, forceKill: true)
                } label: {
                    Label(L10n.t("monitor.runaway.force_stop"), systemImage: "bolt.slash")
                }
                Divider()
            } else if item.remediation == .terminateBackgroundProcess {
                Button {
                    terminateBackgroundProcess(item, forceKill: false)
                } label: {
                    Label(L10n.t("diag.act.terminate_bg_process"), systemImage: "xmark.circle")
                }
                Button {
                    terminateBackgroundProcess(item, forceKill: true)
                } label: {
                    Label(L10n.t("monitor.runaway.force_stop"), systemImage: "bolt.slash")
                }
                Divider()
            }
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("\(item.appName) (PID \(item.identity.pid))", forType: .string)
            } label: {
                Label(L10n.t("context.copy_pid"), systemImage: "doc.on.doc")
            }
        }
    }

    private func roleLabel(_ role: RunawayProcessRole) -> String {
        switch role {
        case .rendererHelper: return L10n.t("monitor.runaway.role.renderer")
        case .gpuHelper: return L10n.t("monitor.runaway.role.gpu")
        case .automatedBrowser: return L10n.t("monitor.runaway.role.auto_browser")
        case .userApp: return L10n.t("monitor.runaway.role.app")
        case .cliOrHelper: return L10n.t("monitor.runaway.role.helper")
        }
    }

    private func evidenceText(_ item: RunawayProcessFinding) -> String {
        let age = Format.processAge(seconds: item.elapsedSeconds)
        if item.role == .gpuHelper && item.gpuUsage >= 50 {
            return L10n.t(
                "monitor.runaway.gpu_evidence_age",
                age,
                Format.gpuDuration(item.cumulativeGPUSeconds),
                String(format: "%.0f", item.cpuUsage),
                Format.memoryBytes(item.footprintBytes)
            )
        }
        return L10n.t(
            "monitor.runaway.evidence_age",
            age,
            Format.cpuBurnDuration(item.cumulativeCPUSeconds),
            Format.rate(item.diskTotalBytesPerSec),
            Format.memoryBytes(item.footprintBytes)
        )
    }

    private func scheduleBannerAutoClear() {
        clearBannerTask?.cancel()
        clearBannerTask = Task {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled else { return }
            if runaways.isEmpty, !statusIsWarning {
                statusMessage = nil
            }
        }
    }

    private func resetGPUProcess(_ item: RunawayProcessFinding, forceKill: Bool) {
        guard !isActing else { return }
        guard let verified = RunawaySubprocessExit.validatedGPUHelperIdentity(pid: item.identity.pid, expected: item.identity) else {
            statusIsWarning = true
            statusMessage = L10n.t("diag.quit.blocked")
            return
        }
        let pidInt = Int(verified.pid)
        guard MonitorProcessActionRunner.confirmAndSignal(.resetGPUProcess(verified), displayName: item.appName, forceKill: forceKill) else {
            return
        }

        isActing = true
        clearBannerTask?.cancel()
        statusIsWarning = false
        statusMessage = L10n.t("monitor.runaway.sent_gpu", item.appName, pidInt)

        Task {
            let check = await MonitorProcessActionRunner.verifyAfterSignal(
                .resetGPUProcess(verified),
                displayName: item.appName,
                monitor: monitor
            )
            if check.stillAlive {
                stubbornProcessIDs.insert(verified.id)
            } else {
                stubbornProcessIDs.remove(verified.id)
            }
            statusIsWarning = check.isWarning
            statusMessage = check.bannerMessage
            if !check.isWarning {
                scheduleBannerAutoClear()
            }
            isActing = false
        }
    }

    private func terminateBackgroundProcess(_ item: RunawayProcessFinding, forceKill: Bool) {
        guard !isActing else { return }
        guard let verified = RunawaySubprocessExit.validatedBackgroundProcessIdentity(pid: item.identity.pid, expected: item.identity) else {
            statusIsWarning = true
            statusMessage = L10n.t("diag.quit.blocked")
            return
        }
        let pidInt = Int(verified.pid)
        let alert = NSAlert()
        if forceKill {
            alert.messageText = L10n.t("monitor.runaway.confirm_bg_force_title", item.appName)
            alert.informativeText = L10n.t("monitor.runaway.confirm_bg_force_body", pidInt)
            alert.addButton(withTitle: L10n.t("monitor.runaway.force_stop"))
        } else {
            alert.messageText = L10n.t("monitor.runaway.confirm_bg_title", item.appName)
            alert.informativeText = L10n.t("monitor.runaway.confirm_bg_body", pidInt)
            alert.addButton(withTitle: L10n.t("diag.act.terminate_bg_process"))
        }
        alert.addButton(withTitle: L10n.t("common.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        isActing = true
        clearBannerTask?.cancel()
        let sig: Int32 = forceKill ? SIGKILL : SIGTERM
        guard RunawaySubprocessExit.terminateBackgroundProcess(verified, signal: sig) == .requested else {
            statusIsWarning = true
            statusMessage = L10n.t("diag.quit.fail", item.appName)
            isActing = false
            return
        }
        statusIsWarning = false
        statusMessage = L10n.t("monitor.runaway.sent_bg", item.appName, pidInt)

        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            _ = await monitor.refreshAfterProcessAction()
            if verified.isCurrent() {
                stubbornProcessIDs.insert(verified.id)
                statusIsWarning = true
                statusMessage = L10n.t("monitor.runaway.bg_still_running", pidInt)
            } else {
                stubbornProcessIDs.remove(verified.id)
                statusIsWarning = false
                statusMessage = L10n.t("monitor.runaway.verified_bg_cleared", item.appName, pidInt)
                scheduleBannerAutoClear()
            }
            isActing = false
        }
    }

    private func terminateRenderers(_ targets: [RunawayProcessFinding], appName: String, forceKill: Bool) {
        guard !isActing else { return }
        let verified = DefierActionGuard.validatedRunawayRendererIdentities(
            identities: targets.map(\.identity)
        )
        guard !verified.isEmpty else {
            statusIsWarning = true
            statusMessage = L10n.t("diag.quit.blocked")
            return
        }
        let pidList = verified.map { String($0.pid) }.joined(separator: ", ")
        let alert = NSAlert()
        if forceKill {
            alert.messageText = L10n.t("monitor.runaway.confirm_force_title", appName, verified.count)
            alert.informativeText = L10n.t("monitor.runaway.confirm_force_body", pidList)
            alert.addButton(withTitle: L10n.t("monitor.runaway.force_stop"))
        } else {
            alert.messageText = L10n.t("monitor.runaway.confirm_renderers_title", appName, verified.count)
            alert.informativeText = L10n.t("monitor.runaway.confirm_renderers_body", pidList)
            alert.addButton(withTitle: L10n.t("diag.act.quit_runaway_renderers_count", verified.count))
        }
        alert.addButton(withTitle: L10n.t("common.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        isActing = true
        clearBannerTask?.cancel()
        let sig: Int32 = forceKill ? SIGKILL : SIGTERM
        let batch = RunawaySubprocessExit.terminateRenderers(verified, signal: sig)
        if batch.requested.isEmpty {
            statusIsWarning = true
            statusMessage = L10n.t("diag.quit.fail", appName)
            isActing = false
            return
        }
        statusIsWarning = false
        statusMessage = L10n.t("monitor.runaway.sent_renderers", appName, batch.requested.count)

        let expectedIDs = Set(verified.map(\.id))
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            _ = await monitor.refreshAfterProcessAction()
            let stillAlive = verified.filter { $0.isCurrent() }
            if stillAlive.isEmpty {
                stubbornProcessIDs.subtract(expectedIDs)
                statusIsWarning = false
                statusMessage = L10n.t("monitor.runaway.verified_cleared", appName, batch.requested.count)
                scheduleBannerAutoClear()
            } else {
                stubbornProcessIDs.formUnion(stillAlive.map(\.id))
                statusIsWarning = true
                statusMessage = L10n.t("monitor.runaway.still_running", stillAlive.count)
            }
            isActing = false
        }
    }
}
