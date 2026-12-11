import AppKit
import Carbon.HIToolbox
import ClipCapture
import ClipCore
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

// MARK: - ViewModel

@MainActor
final class SettingsViewModel: ObservableObject {
    let settingsStore: SettingsStore
    let storage: any ClipStorageProtocol
    let onDataChanged: () -> Void

    @Published var maxItemCount: Int // 0 = unlimited
    @Published var maxAgeDays: Int   // 0 = forever
    @Published var moveToTopOnPaste: Bool
    @Published var pasteDelayMs: Double
    @Published var hideFromScreenCapture: Bool
    @Published var fetchLinkPreviews: Bool
    @Published var ignoredBundleIDs: [String]
    @Published var newBundleIDInput: String = ""
    @Published var toggleShelfHotKey: HotKeyCombo
    @Published var selectedTab: SettingsTab = .general
    @Published var isRecordingHotKey: Bool = false
    @Published var hotKeyHintText: String? = nil
    private var hotKeyRecordMonitor: Any?

    @Published var launchAtLogin: Bool = false
    @Published var loginItemMessage: String? = nil

    @Published var isAccessibilityTrusted: Bool = false
    @Published var stats: StorageStats? = nil
    @Published var statusMessage: String? = nil

    // Deduplication state
    @Published var dedupStrategy: DeduplicationStrategy
    @Published var dedupScope: DeduplicationScope
    @Published var mergeAcrossTextFormats: Bool
    @Published var ignoreWhitespaceDifferences: Bool
    @Published var normalizeURLsAndColors: Bool
    @Published var deduplicateImagesByPixels: Bool
    @Published var keepRicherFormatOnMerge: Bool
    @Published var dedupStats: DeduplicationStats? = nil
    @Published var duplicateScanReport: DuplicateScanReport? = nil
    @Published var isScanningDuplicates: Bool = false
    @Published var dedupStatusMessage: String? = nil

    init(
        settingsStore: SettingsStore,
        storage: any ClipStorageProtocol,
        onDataChanged: @escaping () -> Void
    ) {
        self.settingsStore = settingsStore
        self.storage = storage
        self.onDataChanged = onDataChanged

        let s = settingsStore.current
        self.maxItemCount = s.retentionPolicy.maxItemCount ?? 0
        self.maxAgeDays = s.retentionPolicy.maxAgeDays ?? 0
        self.moveToTopOnPaste = s.moveToTopOnPaste
        self.pasteDelayMs = Double(s.pasteDelayMilliseconds)
        self.hideFromScreenCapture = s.hideFromScreenCapture
        self.fetchLinkPreviews = s.fetchLinkPreviews
        self.ignoredBundleIDs = s.ignoredBundleIDs.sorted()
        self.toggleShelfHotKey = s.toggleShelfHotKey
        self.dedupStrategy = s.deduplicationPolicy.strategy
        self.dedupScope = s.deduplicationPolicy.scope
        self.mergeAcrossTextFormats = s.deduplicationPolicy.mergeAcrossTextFormats
        self.ignoreWhitespaceDifferences = s.deduplicationPolicy.ignoreWhitespaceDifferences
        self.normalizeURLsAndColors = s.deduplicationPolicy.normalizeURLsAndColors
        self.deduplicateImagesByPixels = s.deduplicationPolicy.deduplicateImagesByPixels
        self.keepRicherFormatOnMerge = s.deduplicationPolicy.keepRicherFormatOnMerge
        self.launchAtLogin = (SMAppService.mainApp.status == .enabled)
        self.isAccessibilityTrusted = PasteExecutor.isAccessibilityTrusted(prompt: false)
        refreshStats()
        refreshDeduplicationState()
    }

    func saveGeneralSettings() {
        let count: Int? = maxItemCount == 0 ? nil : maxItemCount
        let days: Int? = maxAgeDays == 0 ? nil : maxAgeDays
        let moveTop = moveToTopOnPaste
        let delay = Int(pasteDelayMs.rounded())
        settingsStore.update { s in
            s.retentionPolicy = RetentionPolicy(maxItemCount: count, maxAgeDays: days)
            s.moveToTopOnPaste = moveTop
            s.pasteDelayMilliseconds = delay
        }
    }

    func updateToggleHotKey(_ combo: HotKeyCombo) {
        toggleShelfHotKey = combo
        settingsStore.update { s in
            s.toggleShelfHotKey = combo
        }
        statusMessage = "已更新全局呼出快捷键为 \(combo.displayString)"
    }

    func resetToggleHotKey() {
        stopRecordingHotKey()
        updateToggleHotKey(.defaultToggleShelf)
    }

    func toggleHotKeyRecording() {
        if isRecordingHotKey {
            stopRecordingHotKey()
        } else {
            startRecordingHotKey()
        }
    }

    func startRecordingHotKey() {
        stopRecordingHotKey()
        isRecordingHotKey = true
        hotKeyHintText = nil
        hotKeyRecordMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let keyCode = UInt32(event.keyCode)
            if keyCode == UInt32(kVK_Escape) {
                self.stopRecordingHotKey()
                return nil
            }

            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            var carbonMods: UInt32 = 0
            if flags.contains(.command) { carbonMods |= HotKeyCombo.cmdMask }
            if flags.contains(.shift)   { carbonMods |= HotKeyCombo.shiftMask }
            if flags.contains(.option)  { carbonMods |= HotKeyCombo.optionMask }
            if flags.contains(.control) { carbonMods |= HotKeyCombo.controlMask }

            let hasPrimaryModifier = (carbonMods & (HotKeyCombo.cmdMask | HotKeyCombo.optionMask | HotKeyCombo.controlMask)) != 0
            guard hasPrimaryModifier else {
                self.hotKeyHintText = "请至少包含 ⌘ / ⌥ / ⌃ 修饰键"
                NSSound.beep()
                return nil
            }

            let combo = HotKeyCombo(keyCode: keyCode, carbonModifiers: carbonMods)
            self.stopRecordingHotKey()
            self.updateToggleHotKey(combo)
            return nil
        }
    }

    func stopRecordingHotKey() {
        isRecordingHotKey = false
        if let monitor = hotKeyRecordMonitor {
            NSEvent.removeMonitor(monitor)
            hotKeyRecordMonitor = nil
        }
    }

    func savePrivacySettings() {
        let hide = hideFromScreenCapture
        let fetchPreviews = fetchLinkPreviews
        let bundles = Set(ignoredBundleIDs)
        settingsStore.update { s in
            s.hideFromScreenCapture = hide
            s.fetchLinkPreviews = fetchPreviews
            s.ignoredBundleIDs = bundles
        }
    }

    func toggleLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            loginItemMessage = launchAtLogin ? "已启用开机自启" : "已关闭开机自启"
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            loginItemMessage = "设置失败（请确保 Clio.app 位于 /Applications）：\(error.localizedDescription)"
        }
    }

    func refreshAccessibility() {
        isAccessibilityTrusted = PasteExecutor.isAccessibilityTrusted(prompt: false)
    }

    func openAccessibilitySettings() {
        PasteExecutor.openAccessibilitySettings()
    }

    func addBundleID(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !ignoredBundleIDs.contains(trimmed) else { return }
        ignoredBundleIDs.append(trimmed)
        ignoredBundleIDs.sort()
        newBundleIDInput = ""
        savePrivacySettings()
    }

    func pickAppToIgnore() {
        let panel = NSOpenPanel()
        panel.title = "选择要忽略的应用程序"
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK,
           let url = panel.url,
           let bundle = Bundle(url: url),
           let bundleID = bundle.bundleIdentifier {
            addBundleID(bundleID)
        }
    }

    func removeBundleID(_ bundleID: String) {
        ignoredBundleIDs.removeAll { $0 == bundleID }
        savePrivacySettings()
    }

    func resetDefaultBlacklist() {
        settingsStore.resetIgnoredBundleIDs()
        ignoredBundleIDs = settingsStore.current.ignoredBundleIDs.sorted()
    }

    func refreshStats() {
        stats = try? storage.storageStats()
    }

    func runGCNow() {
        let count: Int? = maxItemCount == 0 ? nil : maxItemCount
        let days: Int? = maxAgeDays == 0 ? nil : maxAgeDays
        do {
            let report = try storage.runGarbageCollection(
                policy: RetentionPolicy(maxItemCount: count, maxAgeDays: days),
                now: Date().timeIntervalSince1970
            )
            refreshStats()
            onDataChanged()
            statusMessage = "已清理 \(report.deletedItemCount) 条过期记录、\(report.deletedBlobCount) 个孤立大文件"
        } catch {
            statusMessage = "清理失败：\(error.localizedDescription)"
        }
    }

    func clearUnpinnedHistory() {
        let alert = NSAlert()
        alert.messageText = "清空所有未置顶的剪贴板历史？"
        alert.informativeText = "已加入 Pinboard 的条目受保护不会被删除。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "清空")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        do {
            let report = try storage.clearUnpinnedHistory()
            refreshStats()
            onDataChanged()
            statusMessage = "已清空 \(report.deletedItemCount) 条未置顶历史记录"
        } catch {
            statusMessage = "清空失败：\(error.localizedDescription)"
        }
    }

    func exportBackup() {
        let panel = NSSavePanel()
        panel.title = "导出 Clio 数据备份"
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        panel.nameFieldStringValue = "Clio-Backup-\(df.string(from: Date())).zip"
        panel.allowedContentTypes = [.zip]
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            try storage.exportBackup(to: url)
            statusMessage = "备份已导出至 \(url.lastPathComponent)"
        } catch {
            statusMessage = "导出失败：\(error.localizedDescription)"
        }
    }

    func importBackup() {
        let panel = NSOpenPanel()
        panel.title = "导入 Clio 数据备份 (.zip)"
        panel.allowedContentTypes = [.zip]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let report = try storage.importBackup(from: url)
            refreshStats()
            refreshDeduplicationState()
            onDataChanged()
            statusMessage = "导入完成：新增 \(report.importedItems) 条记录、\(report.importedPinboards) 个看板"
        } catch {
            statusMessage = "导入失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Deduplication Actions

    var currentDeduplicationPolicy: DeduplicationPolicy {
        DeduplicationPolicy(
            strategy: dedupStrategy,
            scope: dedupScope,
            mergeAcrossTextFormats: mergeAcrossTextFormats,
            ignoreWhitespaceDifferences: ignoreWhitespaceDifferences,
            normalizeURLsAndColors: normalizeURLsAndColors,
            deduplicateImagesByPixels: deduplicateImagesByPixels,
            keepRicherFormatOnMerge: keepRicherFormatOnMerge
        )
    }

    func saveDeduplicationSettings() {
        let policy = currentDeduplicationPolicy
        settingsStore.update { s in
            s.deduplicationPolicy = policy
        }
        scanHistoricalDuplicates()
    }

    func resetDefaultDeduplicationPolicy() {
        let def = DeduplicationPolicy.default
        dedupStrategy = def.strategy
        dedupScope = def.scope
        mergeAcrossTextFormats = def.mergeAcrossTextFormats
        ignoreWhitespaceDifferences = def.ignoreWhitespaceDifferences
        normalizeURLsAndColors = def.normalizeURLsAndColors
        deduplicateImagesByPixels = def.deduplicateImagesByPixels
        keepRicherFormatOnMerge = def.keepRicherFormatOnMerge
        saveDeduplicationSettings()
        dedupStatusMessage = "已恢复默认去重策略与匹配规则"
    }

    func refreshDeduplicationState() {
        dedupStats = try? storage.deduplicationStats()
        scanHistoricalDuplicates()
    }

    func scanHistoricalDuplicates() {
        let policy = currentDeduplicationPolicy
        let storageRef = self.storage
        isScanningDuplicates = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let report = try? storageRef.scanDuplicates(policy: policy)
            let stats = try? storageRef.deduplicationStats()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isScanningDuplicates = false
                self.duplicateScanReport = report
                self.dedupStats = stats
            }
        }
    }

    func mergeSingleDuplicateGroup(_ group: DuplicateGroup) {
        do {
            let report = try storage.mergeDuplicateGroups([group], keepRicherFormat: keepRicherFormatOnMerge)
            refreshStats()
            refreshDeduplicationState()
            onDataChanged()
            let bytesStr = ByteCountFormatter.string(fromByteCount: report.reclaimedBytes, countStyle: .file)
            dedupStatusMessage = "已合并 1 组重复内容，清理 \(report.removedItemCount) 条冗余记录（释放约 \(bytesStr)）"
        } catch {
            dedupStatusMessage = "合并失败：\(error.localizedDescription)"
        }
    }

    func mergeAllDuplicates() {
        guard let report = duplicateScanReport, !report.groups.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "合并全部 \(report.groups.count) 组历史重复记录？"
        let bytesStr = ByteCountFormatter.string(fromByteCount: report.totalReclaimableBytes, countStyle: .file)
        alert.informativeText = "将清理 \(report.totalDuplicateItemCount) 条冗余条目（预计释放 \(bytesStr)）。系统会自动保留最新复制时间、合并所有 Pinboard 看板归属、自定义标题与 OCR 文本，不会丢失置顶内容。"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "立即合并")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        do {
            let cleanup = try storage.mergeDuplicateGroups(report.groups, keepRicherFormat: keepRicherFormatOnMerge)
            refreshStats()
            refreshDeduplicationState()
            onDataChanged()
            let reclaimedStr = ByteCountFormatter.string(fromByteCount: cleanup.reclaimedBytes, countStyle: .file)
            dedupStatusMessage = "合并完成：处理 \(cleanup.mergedGroupCount) 组、清理 \(cleanup.removedItemCount) 条冗余记录、保留 \(cleanup.preservedPinboardLinks) 条看板归属（释放约 \(reclaimedStr)）"
        } catch {
            dedupStatusMessage = "合并失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - Settings Tab Enum

enum SettingsTab: String, CaseIterable, Identifiable {
    case general
    case deduplication
    case shortcuts
    case privacy
    case storage

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "通用"
        case .deduplication: return "去重"
        case .shortcuts: return "快捷键"
        case .privacy: return "隐私"
        case .storage: return "存储"
        }
    }

    var icon: String {
        switch self {
        case .general: return "gearshape.fill"
        case .deduplication: return "square.stack.3d.down.right.fill"
        case .shortcuts: return "command"
        case .privacy: return "hand.raised.fill"
        case .storage: return "internaldrive.fill"
        }
    }

    var accent: Color {
        switch self {
        case .general: return Color(red: 0.18, green: 0.42, blue: 0.90)
        case .deduplication: return Color(red: 0.05, green: 0.65, blue: 0.91)
        case .shortcuts: return Color(red: 0.49, green: 0.23, blue: 0.93)
        case .privacy: return Color(red: 0.09, green: 0.64, blue: 0.29)
        case .storage: return Color(red: 0.98, green: 0.45, blue: 0.09)
        }
    }
}

// MARK: - Visual Effect Backdrop

private struct SettingsGlassBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

// MARK: - Reusable Clio Setting Card & Keycap Components

private struct SettingsCard<Content: View>: View {
    let title: String?
    let icon: String?
    let iconColor: Color
    @ViewBuilder let content: Content

    @Environment(\.colorScheme) private var colorScheme

    init(
        title: String? = nil,
        icon: String? = nil,
        iconColor: Color = Color(red: 0.18, green: 0.42, blue: 0.90),
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.icon = icon
        self.iconColor = iconColor
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                HStack(spacing: 8) {
                    if let icon {
                        ZStack {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(iconColor.gradient)
                                .frame(width: 22, height: 22)
                            Image(systemName: icon)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                    }
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                }
            }
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(colorScheme == .dark ? Color.white.opacity(0.065) : Color.white.opacity(0.82))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.07), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.20 : 0.04), radius: 6, y: 2)
    }
}

private struct KeyCapBadge: View {
    let tokens: [String]
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(tokens.enumerated()), id: \.offset) { _, token in
                Text(token)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, token.count > 1 ? 7 : 6)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(colorScheme == .dark ? Color.white.opacity(0.12) : Color.white)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(colorScheme == .dark ? Color.white.opacity(0.18) : Color.black.opacity(0.14), lineWidth: 1)
                    )
                    .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.06), radius: 1, y: 1)
            }
        }
    }
}

// MARK: - Interactive Global HotKey Recorder (CLT-safe, zero @State macros)

private struct HotKeyRecorderButton: View {
    @ObservedObject var viewModel: SettingsViewModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Button(action: { viewModel.toggleHotKeyRecording() }) {
                HStack(spacing: 8) {
                    if viewModel.isRecordingHotKey {
                        Circle()
                            .fill(Color(red: 0.18, green: 0.42, blue: 0.90))
                            .frame(width: 7, height: 7)
                        Text("按下新的组合键… (Esc 取消)")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color(red: 0.18, green: 0.42, blue: 0.90))
                    } else {
                        KeyCapBadge(tokens: viewModel.toggleShelfHotKey.keyCapTokens)
                        Text("修改")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(viewModel.isRecordingHotKey
                              ? Color(red: 0.18, green: 0.42, blue: 0.90).opacity(colorScheme == .dark ? 0.22 : 0.10)
                              : (colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.045)))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            viewModel.isRecordingHotKey
                                ? Color(red: 0.18, green: 0.42, blue: 0.90)
                                : (colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.10)),
                            lineWidth: viewModel.isRecordingHotKey ? 1.5 : 1
                        )
                )
            }
            .buttonStyle(.plain)

            if let hintText = viewModel.hotKeyHintText {
                Text(hintText)
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
            }
        }
        .onDisappear { viewModel.stopRecordingHotKey() }
    }
}

// MARK: - Main Settings View

struct SettingsView: View {
    @ObservedObject var viewModel: SettingsViewModel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            SettingsGlassBackdrop()
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // Unified Clio Header Bar (Brand Logo + Frosted Pill Tabs)
                headerBar
                    .padding(.top, 28)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 14)

                Divider()
                    .opacity(0.45)

                // Tab Content
                ScrollView {
                    VStack(spacing: 14) {
                        switch viewModel.selectedTab {
                        case .general:
                            generalTab
                        case .deduplication:
                            deduplicationTab
                        case .shortcuts:
                            shortcutsTab
                        case .privacy:
                            privacyTab
                        case .storage:
                            storageTab
                        }
                    }
                    .padding(20)
                }
                .animation(.easeOut(duration: 0.16), value: viewModel.selectedTab)
            }
        }
        .frame(width: 680, height: 540)
        .onChange(of: viewModel.selectedTab) { _, newTab in
            if newTab == .deduplication {
                viewModel.refreshDeduplicationState()
            } else if newTab == .storage {
                viewModel.refreshStats()
            }
        }
    }

    // MARK: Header Bar

    private var headerBar: some View {
        HStack(spacing: 14) {
            HStack(spacing: 10) {
                if let appIcon = NSApp.applicationIconImage {
                    Image(nsImage: appIcon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 34, height: 34)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("Clio")
                        .font(.system(size: 15, weight: .bold))
                    Text("剪贴板偏好设置")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            // Frosted pill navigation matching the Clio shelf tab bar
            HStack(spacing: 3) {
                ForEach(SettingsTab.allCases) { tab in
                    let isSelected = (viewModel.selectedTab == tab)
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) {
                            viewModel.selectedTab = tab
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(isSelected ? tab.accent : .secondary)
                            Text(tab.title)
                                .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? .primary : .secondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(colorScheme == .dark ? Color.white.opacity(0.18) : Color.white.opacity(0.95))
                                    .overlay(
                                        Capsule()
                                            .strokeBorder(tab.accent.opacity(0.35), lineWidth: 1)
                                    )
                                    .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.08), radius: 4, y: 1)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(
                Capsule()
                    .fill(colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.05))
            )
        }
    }

    // MARK: 1. General Tab

    private var generalTab: some View {
        VStack(spacing: 14) {
            SettingsCard(title: "启动与系统集成", icon: "power", iconColor: Color(red: 0.18, green: 0.42, blue: 0.90)) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("登录 macOS 时自动启动 Clio")
                            .font(.system(size: 13, weight: .medium))
                        Text("常驻顶部菜单栏，随时按 \(viewModel.toggleShelfHotKey.displayString) 呼出")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { viewModel.launchAtLogin },
                        set: { viewModel.toggleLaunchAtLogin($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }

                if let msg = viewModel.loginItemMessage {
                    Text(msg)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
            }

            SettingsCard(title: "历史保留策略", icon: "clock.arrow.circlepath", iconColor: Color(red: 0.49, green: 0.23, blue: 0.93)) {
                HStack {
                    Text("保留最大条数")
                        .font(.system(size: 13))
                    Spacer()
                    Picker("", selection: $viewModel.maxItemCount) {
                        Text("500 条").tag(500)
                        Text("1,000 条").tag(1000)
                        Text("5,000 条").tag(5000)
                        Text("无上限").tag(0)
                    }
                    .labelsHidden()
                    .frame(width: 130)
                    .onChange(of: viewModel.maxItemCount) { _, _ in viewModel.saveGeneralSettings() }
                }

                Divider().opacity(0.4)

                HStack {
                    Text("自动清理过期天数")
                        .font(.system(size: 13))
                    Spacer()
                    Picker("", selection: $viewModel.maxAgeDays) {
                        Text("7 天").tag(7)
                        Text("30 天").tag(30)
                        Text("90 天").tag(90)
                        Text("永久保留").tag(0)
                    }
                    .labelsHidden()
                    .frame(width: 130)
                    .onChange(of: viewModel.maxAgeDays) { _, _ in viewModel.saveGeneralSettings() }
                }

                Text("已归档到 Pinboard 看板的条目永久受保护，不会随历史自动清理。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }

            SettingsCard(title: "粘贴行为", icon: "doc.on.clipboard.fill", iconColor: Color(red: 0.09, green: 0.64, blue: 0.29)) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("粘贴历史条目后移至最前")
                            .font(.system(size: 13, weight: .medium))
                        Text("高频使用的条目会自动浮到列表开头")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: $viewModel.moveToTopOnPaste)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .onChange(of: viewModel.moveToTopOnPaste) { _, _ in viewModel.saveGeneralSettings() }
                }

                Divider().opacity(0.4)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("跨应用模拟粘贴延迟")
                            .font(.system(size: 13))
                        Spacer()
                        Text("\(Int(viewModel.pasteDelayMs)) ms")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $viewModel.pasteDelayMs, in: 30...200, step: 10)
                        .onChange(of: viewModel.pasteDelayMs) { _, _ in viewModel.saveGeneralSettings() }
                    Text("如果浏览器 / Electron 应用偶发漏粘，可适当调大至 80–120 ms。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: 1.5 Deduplication Tab

    private var deduplicationTab: some View {
        let isEnabled = viewModel.dedupStrategy != .disabled
        let groupCount = viewModel.duplicateScanReport?.groups.count ?? 0
        let dupItemCount = viewModel.duplicateScanReport?.totalDuplicateItemCount ?? 0
        let reclaimBytes = viewModel.duplicateScanReport?.totalReclaimableBytes ?? 0

        return VStack(spacing: 14) {
            // Top 3 deduplication metric tiles
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                statTile(
                    title: "累计拦截重复",
                    value: "\(viewModel.dedupStats?.totalDeduplicatedHits ?? 0) 次",
                    icon: "checkmark.shield.fill",
                    color: Color(red: 0.09, green: 0.64, blue: 0.29)
                )
                statTile(
                    title: "历史重复组",
                    value: viewModel.isScanningDuplicates ? "扫描中…" : "\(groupCount) 组",
                    icon: "square.stack.3d.down.right.fill",
                    color: Color(red: 0.05, green: 0.65, blue: 0.91)
                )
                statTile(
                    title: "可清理冗余",
                    value: dupItemCount > 0 ? "\(dupItemCount) 条 · \(formatBytes(reclaimBytes))" : "0 条",
                    icon: "sparkles",
                    color: Color(red: 0.98, green: 0.45, blue: 0.09)
                )
            }

            SettingsCard(title: "实时去重策略", icon: "slider.horizontal.3", iconColor: Color(red: 0.05, green: 0.65, blue: 0.91)) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("发现重复内容时")
                            .font(.system(size: 13, weight: .medium))
                        Text(viewModel.dedupStrategy.summary)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("", selection: $viewModel.dedupStrategy) {
                        ForEach(DeduplicationStrategy.allCases, id: \.self) { strategy in
                            Text(strategy.displayName).tag(strategy)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 170)
                    .onChange(of: viewModel.dedupStrategy) { _, _ in viewModel.saveDeduplicationSettings() }
                }

                Divider().opacity(0.4)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("去重比对范围")
                            .font(.system(size: 13, weight: .medium))
                        Text(viewModel.dedupScope.summary)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("", selection: $viewModel.dedupScope) {
                        ForEach(DeduplicationScope.allCases, id: \.self) { scope in
                            Text(scope.displayName).tag(scope)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 170)
                    .disabled(!isEnabled)
                    .onChange(of: viewModel.dedupScope) { _, _ in viewModel.saveDeduplicationSettings() }
                }
                .opacity(isEnabled ? 1.0 : 0.5)
            }

            SettingsCard(title: "智能匹配规则", icon: "wand.and.stars", iconColor: Color(red: 0.49, green: 0.23, blue: 0.93)) {
                dedupRuleToggle(
                    title: "跨格式文本去重",
                    subtitle: "同一段文字的纯文本、RTF、HTML、代码视为同一条目",
                    isOn: $viewModel.mergeAcrossTextFormats
                )
                Divider().opacity(0.35)
                dedupRuleToggle(
                    title: "跨格式合并时保留更丰富格式",
                    subtitle: "纯文本与富文本合并时自动保留带样式的 RTF / HTML 版本",
                    isOn: $viewModel.keepRicherFormatOnMerge
                )
                .disabled(!viewModel.mergeAcrossTextFormats)
                .opacity(viewModel.mergeAcrossTextFormats ? 1.0 : 0.5)
                Divider().opacity(0.35)
                dedupRuleToggle(
                    title: "忽略首尾空白与换行符差异",
                    subtitle: "自动归一化 \\r\\n 与首尾多余空格、空行",
                    isOn: $viewModel.ignoreWhitespaceDifferences
                )
                Divider().opacity(0.35)
                dedupRuleToggle(
                    title: "URL 与色值语义归一化",
                    subtitle: "如 #fff 与 #FFFFFF / rgb(255,255,255)、链接末尾斜杠视为相同",
                    isOn: $viewModel.normalizeURLsAndColors
                )
                Divider().opacity(0.35)
                dedupRuleToggle(
                    title: "图片按像素内容去重",
                    subtitle: "识别同一张图在 PNG / TIFF / JPEG 不同编码下的重复复制",
                    isOn: $viewModel.deduplicateImagesByPixels
                )

                HStack {
                    Spacer()
                    Button("恢复默认规则") {
                        viewModel.resetDefaultDeduplicationPolicy()
                    }
                    .font(.system(size: 11.5))
                    .buttonStyle(.link)
                }
            }
            .disabled(!isEnabled)
            .opacity(isEnabled ? 1.0 : 0.55)

            SettingsCard(title: "历史重复管理", icon: "tray.2.fill", iconColor: Color(red: 0.98, green: 0.45, blue: 0.09)) {
                HStack(spacing: 10) {
                    Text("按当前匹配规则扫描历史库中的重复条目，合并时自动保留 Pinboard 归属与 OCR/标题。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("重新扫描") {
                        viewModel.scanHistoricalDuplicates()
                    }
                    .controlSize(.small)
                    .disabled(viewModel.isScanningDuplicates)

                    Button("一键合并全部") {
                        viewModel.mergeAllDuplicates()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(groupCount == 0 || viewModel.isScanningDuplicates)
                }

                if viewModel.isScanningDuplicates {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在扫描历史记录…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 8)
                } else if let groups = viewModel.duplicateScanReport?.groups, !groups.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(groups.prefix(30).enumerated()), id: \.element.id) { idx, group in
                            duplicateGroupRow(group)
                            if idx < min(groups.count, 30) - 1 {
                                Divider().opacity(0.35)
                            }
                        }
                        if groups.count > 30 {
                            Text("还有 \(groups.count - 30) 组重复记录，点击「一键合并全部」可一次处理。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 8)
                        }
                    }
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(colorScheme == .dark ? Color.black.opacity(0.20) : Color.black.opacity(0.03))
                    )
                } else {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text("当前历史库非常整洁，未发现符合当前规则的重复记录。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                }
            }

            if let msg = viewModel.dedupStatusMessage {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(msg)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 6)
            }
        }
    }

    private func dedupRuleToggle(title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .onChange(of: isOn.wrappedValue) { _, _ in viewModel.saveDeduplicationSettings() }
        }
    }

    private func duplicateGroupRow(_ group: DuplicateGroup) -> some View {
        let primary = group.primaryItem
        let allTypes = Array(Set(([primary] + group.duplicateItems).map(\.contentType.displayName))).sorted()
        let subtitle = "\(allTypes.joined(separator: " / ")) · 冗余 \(group.duplicateItems.count) 条 · 约 \(formatBytes(group.reclaimableBytes))"

        return HStack(spacing: 10) {
            Image(systemName: iconForContentType(primary.contentType))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(red: 0.05, green: 0.65, blue: 0.91))
                .frame(width: 22, height: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(primary.title)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Text("共 \(group.totalCount) 条")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(
                    Capsule()
                        .fill(colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.05))
                )

            Button("合并") {
                viewModel.mergeSingleDuplicateGroup(group)
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private func iconForContentType(_ type: ContentType) -> String {
        switch type {
        case .text: return "doc.text.fill"
        case .rtf, .html: return "doc.richtext.fill"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .image: return "photo.fill"
        case .link: return "link"
        case .file: return "doc.fill"
        case .color: return "paintpalette.fill"
        }
    }

    // MARK: 2. Shortcuts Tab

    private var shortcutsTab: some View {
        VStack(spacing: 14) {
            SettingsCard(title: "全局唤起快捷键", icon: "keyboard.fill", iconColor: Color(red: 0.49, green: 0.23, blue: 0.93)) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("呼出 / 收起 Clio 悬浮条")
                            .font(.system(size: 13.5, weight: .semibold))
                        Text("在任意应用中按下此组合键即可唤起剪贴板，修改后立即生效")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 12)
                    HotKeyRecorderButton(viewModel: viewModel)
                }

                if viewModel.toggleShelfHotKey != .defaultToggleShelf {
                    HStack {
                        Spacer()
                        Button("恢复默认 (⇧⌘V)") {
                            viewModel.resetToggleHotKey()
                        }
                        .font(.system(size: 11.5))
                        .buttonStyle(.link)
                    }
                }
            }

            SettingsCard(title: "面板内操作快捷键", icon: "command", iconColor: Color(red: 0.18, green: 0.42, blue: 0.90)) {
                VStack(spacing: 9) {
                    shortcutRow(["←", "→"], "左右切换选中卡片")
                    shortcutRow(["⌃", "A"], "跳转到第 1 张卡片（也支持 ⌘← / Home）")
                    shortcutRow(["⌃", "E"], "跳转到最后 1 张卡片（也支持 ⌘→ / End）")
                    Divider().opacity(0.35)
                    shortcutRow(["↩"], "直接以原始格式粘贴到原输入框")
                    shortcutRow(["⇧", "↩"], "自动剥离样式，以纯文本粘贴")
                    shortcutRow(["⌘", "1~9"], "按住 ⌘ 显示角标，一步直贴前 9 张（加 ⇧ 纯文本）")
                    shortcutRow(["⌘", "C"], "仅写回系统剪贴板，不自动粘贴")
                    Divider().opacity(0.35)
                    shortcutRow(["Space"], "开关原生 Quick Look 预览当前卡片")
                    shortcutRow(["⌘", "F"], "展开并聚焦搜索框（支持中文与 OCR 搜图）")
                    shortcutRow(["⌃", "⇥"], "在剪贴板历史与各 Pinboard 间切换（也支持 ⌘[ / ⌘]）")
                    shortcutRow(["⌘", "⌫"], "删除当前条目（在看板中为移出看板）")
                    shortcutRow(["Esc"], "逐级退回：关预览 → 清空搜索 → 收起面板")
                }
            }
        }
    }

    private func shortcutRow(_ tokens: [String], _ desc: String) -> some View {
        HStack {
            Text(desc)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
            Spacer()
            KeyCapBadge(tokens: tokens)
        }
    }

    // MARK: 3. Privacy Tab

    private var privacyTab: some View {
        VStack(spacing: 14) {
            SettingsCard(title: "辅助功能权限（直贴必需）", icon: "accessibility", iconColor: viewModel.isAccessibilityTrusted ? Color(red: 0.09, green: 0.64, blue: 0.29) : .orange) {
                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(viewModel.isAccessibilityTrusted ? Color.green : Color.orange)
                            .frame(width: 9, height: 9)
                        Text(viewModel.isAccessibilityTrusted ? "已授权，可直接回车模拟粘贴" : "未授权（当前仅写回剪贴板）")
                            .font(.system(size: 13, weight: .medium))
                    }
                    Spacer()
                    Button("刷新") { viewModel.refreshAccessibility() }
                        .controlSize(.small)
                    Button("打开系统设置") { viewModel.openAccessibilitySettings() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }

            SettingsCard(title: "屏幕共享与录屏隐私", icon: "eye.slash.fill", iconColor: Color(red: 0.49, green: 0.23, blue: 0.93)) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("在支持的录屏方式中隐藏悬浮条")
                            .font(.system(size: 13, weight: .medium))
                        Text("部分录屏工具仍能捕获窗口。共享前可从菜单栏开启「屏幕共享模式」，关闭并锁定历史面板。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: $viewModel.hideFromScreenCapture)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .onChange(of: viewModel.hideFromScreenCapture) { _, _ in viewModel.savePrivacySettings() }
                }
            }

            SettingsCard(title: "网页链接预览", icon: "link", iconColor: .blue) {
                Toggle(isOn: $viewModel.fetchLinkPreviews) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("自动联网获取新链接的标题和图片")
                            .font(.system(size: 13, weight: .medium))
                        Text("开启后，复制链接会访问完整网址（含查询参数），也可能访问图片所在网站。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: viewModel.fetchLinkPreviews) { _, _ in viewModel.savePrivacySettings() }
            }

            SettingsCard(title: "忽略应用黑名单", icon: "shield.lefthalf.filled", iconColor: Color(red: 0.94, green: 0.27, blue: 0.27)) {
                Text("来自以下应用以及密码管理器（Concealed / Transient 标记）的复制内容会被自动忽略：")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)

                VStack(spacing: 0) {
                    ForEach(Array(viewModel.ignoredBundleIDs.enumerated()), id: \.element) { idx, bid in
                        HStack(spacing: 8) {
                            if let icon = AppIconColorExtractor.shared.icon(forBundleID: bid) {
                                Image(nsImage: icon)
                                    .resizable()
                                    .frame(width: 18, height: 18)
                            } else {
                                Image(systemName: "app.dashed")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 18, height: 18)
                            }
                            Text(bid)
                                .font(.system(size: 12, design: .monospaced))
                                .lineLimit(1)
                            Spacer()
                            Button {
                                viewModel.removeBundleID(bid)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        if idx < viewModel.ignoredBundleIDs.count - 1 {
                            Divider().opacity(0.35)
                        }
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(colorScheme == .dark ? Color.black.opacity(0.20) : Color.black.opacity(0.03))
                )

                HStack(spacing: 8) {
                    TextField("输入 Bundle ID（如 com.example.app）", text: $viewModel.newBundleIDInput)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { viewModel.addBundleID(viewModel.newBundleIDInput) }
                    Button("添加") { viewModel.addBundleID(viewModel.newBundleIDInput) }
                        .disabled(viewModel.newBundleIDInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("选择 .app…") { viewModel.pickAppToIgnore() }
                    Button("恢复默认") { viewModel.resetDefaultBlacklist() }
                }
            }
        }
    }

    // MARK: 4. Storage Tab

    private var storageTab: some View {
        VStack(spacing: 14) {
            // 4-tile storage metrics grid
            if let s = viewModel.stats {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    statTile(title: "总记录", value: "\(s.itemCount)", icon: "doc.on.doc.fill", color: Color(red: 0.18, green: 0.42, blue: 0.90))
                    statTile(title: "看板数", value: "\(s.pinboardCount)", icon: "pin.fill", color: Color(red: 0.49, green: 0.23, blue: 0.93))
                    statTile(title: "数据库", value: formatBytes(s.databaseBytes), icon: "cylinder.fill", color: Color(red: 0.09, green: 0.64, blue: 0.29))
                    statTile(title: "媒体缓存", value: formatBytes(s.blobsBytes + s.thumbnailsBytes), icon: "photo.stack.fill", color: Color(red: 0.98, green: 0.45, blue: 0.09))
                }
            }

            SettingsCard(title: "数据维护", icon: "sparkles", iconColor: Color(red: 0.98, green: 0.45, blue: 0.09)) {
                HStack(spacing: 10) {
                    Button("刷新统计") { viewModel.refreshStats() }
                    Button("立即清理过期数据") { viewModel.runGCNow() }
                    Spacer()
                    Button("清空未置顶历史", role: .destructive) { viewModel.clearUnpinnedHistory() }
                }
            }

            SettingsCard(title: "本地备份与迁移", icon: "externaldrive.badge.timemachine", iconColor: Color(red: 0.18, green: 0.42, blue: 0.90)) {
                Text("导出完整 SQLite 数据库、大文件 Blobs 与缩略图为 `.zip` 归档；导入时采用非破坏性合并，不会覆盖现有数据。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button("导出备份 (.zip)…") { viewModel.exportBackup() }
                        .buttonStyle(.borderedProminent)
                    Button("导入合并备份…") { viewModel.importBackup() }
                }
            }

            if let msg = viewModel.statusMessage {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(msg)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 6)
            }
        }
    }

    private func statTile(title: String, value: String, icon: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(color)
                Spacer()
            }
            Text(value)
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(colorScheme == .dark ? Color.white.opacity(0.065) : Color.white.opacity(0.82))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.07), lineWidth: 1)
        )
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
